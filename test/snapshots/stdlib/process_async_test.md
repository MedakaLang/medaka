# META
source_lines=1294
stages=DESUGAR,MARK
# SOURCE
import async.{
  Async, run, sleep, liftIO, yield, concurrent, await, until, timeout,
  waitEvent, newEvent, setEventInPlace, awaitAny, finally, bracket, race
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
  start, wait, read, write, writeAll, drain, terminateUntil, StopResult(..),
  exitWaits, abandonLaunch, DrainResult(..)
}
import bytes.{Bytes, encodeUtf8, decodeUtf8}
import bytes as B
import string.{repeat, startsWith, trim}
import fs.{listDir, withTempDir}
import time.instant.{Instant}
import time.duration.{micros, millis, toMillis}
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

-- The bound, in milliseconds, that every start and every cleanup wait ends at.
boundMs : Int
boundMs = 5000

-- `operation` run for at most `boundMs`: `None` when it had not finished.
bounded : Async <Clock | e> a -> <Clock | e> Option a
bounded operation = run (timeout (millis boundMs) operation)

-- `program` started within the bound, or why it did not start.
launch : (program : String) ->
  SpawnOptions ->
  <Clock, Exec program> Result String (Process program)
launch program opts = match bounded (start program opts)
  Some (Ok p) => Ok p
  Some (Err e) => Err (display e)
  None => Err "the start passed its bound"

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

test "how a drain and a stop ended can be compared and printed" =
  expectEqual
    (True, ["Stopped (Exited 3)", "Killed (Signalled 9 False)", "KillTimedOut"])
    (
      Drained (encodeUtf8 "a") == Drained (encodeUtf8 "a")
        && Drained (encodeUtf8 "a") /= DrainLimited (encodeUtf8 "a")
        && Stopped (Exited 0) /= KillTimedOut,
      [
        debug (Stopped (Exited 3)),
        debug (Killed (Signalled 9 False)),
        debug KillTimedOut,
      ],
    )

test "cancel tokens retain cancellation" =
  let token = run (CancelToken.new ())
  let before = CancelToken.isCancelledNow token
  run (CancelToken.cancel token)
  expectEqual (False, True) (before, CancelToken.isCancelledNow token)

test "deadline wait remains absolute after delayed scheduling" =
  let deadline = run (Deadline.after (millis 5))
  run (sleep (millis 20))
  expectTrue (Deadline.expiredNow deadline)

-- A shell that writes `marker` after 300 ms, for as long as it is let run.
markerOptions : String -> SpawnOptions
markerOptions marker =
  { options | arguments = ["-c", "sleep 0.3; : > \"$1\"", "sh", marker] }

-- Starts that shell under `bound`; whether the start was cut, and whether the
-- child ran on to write its marker.
startUnder : (Async <Clock, Exec "/bin/sh" | e> (Result (StartError (LaunchTicket "/bin/sh")) (Process "/bin/sh")) -> Async <Clock, Exec "/bin/sh" | e> Bool) ->
  String ->
  <Clock, Exec "/bin/sh", FileRead | e> (Bool, Bool)
startUnder bound marker =
  let cut = run (bound (start "/bin/sh" (markerOptions marker)))
  run (sleep (millis 700))
  (cut, fileExists marker)

test "a start cut by an expired time limit leaves no child running" =
  expectEqual
    (Ok (True, False))
    (withTempDir "medaka-process-async-expired" (dir =>
      startUnder (op => deferMap isNone (timeout (millis 0) op)) "\{dir}/ran"))

test "a start under a cancelled token and a passed deadline answers for the outer limit and leaves no child" =
  let deadline = run (Deadline.after (millis -1))
  let token = run (CancelToken.new ())
  run (CancelToken.cancel token)
  expectEqual
    (Ok (True, False))
    (withTempDir "medaka-process-async-both" (dir =>
      startUnder
        (op =>
          deferMap
            isNone
            (until
              (CancelToken.wait token)
              (until (Deadline.wait deadline) op)))
        "\{dir}/ran"))

test "launch transfers an owner and observes direct child exit" =
  let result = match launch "/bin/true" options
    Ok p =>
      let exited = bounded (wait p)
      let disposed = dispose p
      match (exited, disposed)
        (Some (Ok (Exited 0)), Ok _) => True
        _ => False
    _ => False
  expectTrue result

-- Starts `/bin/true` and waits for it: whether it ran and exited with 0.
startAndWait : Deadline -> Async <Clock, Exec "/bin/true" | e> Bool
startAndWait deadline =
  deferMap
    (== Some True)
    (until
      (Deadline.wait deadline)
      (deferThen (start "/bin/true" options) (outcome => match outcome
        Ok p => deferThen (wait p) (exited => liftIO (_ => match (
          exited,
          dispose p,
        )
          (Ok (Exited 0), Ok _) => True
          _ => False))
        _ => deferPure False)))

test "more tasks than the launch queue holds all start their program" =
  let deadline = run (Deadline.after (millis 20000))
  let ran = run (concurrent (replicate 24 (startAndWait deadline)))
  expectEqual 24 (count identity ran)

test "a wait watches the child's exit while it runs, and nothing of a collected child" =
  let result = match launch "/bin/sh" (pipedOptions ["-c", "read line"])
    Ok p =>
      let running = length (exitWaits p)
      let closed = closeStdin p
      let exited = bounded (wait p)
      let collected = length (exitWaits p)
      let disposed = dispose p
      match (running, closed, exited, collected, disposed)
        (1, Ok _, Some (Ok (Exited _)), 0, Ok _) => True
        _ => False
    _ => False
  expectTrue result

test "a cut wait leaves the child running" = match launch "/bin/sleep" sleeper
  Ok p =>
    let cut = run (timeout (millis 50) (wait p))
    let watched = length (exitWaits p)
    match stopAndDispose p 0 (deadlineIn boundMs)
      (stopped, _, disposed) =>
        expectEqual
          (None, 1, "Ok (Killed (Signalled 9 False))", "Ok ()")
          (map debug cut, watched, debug stopped, debug disposed)
  Err why => fail why

test "writes and reads child pipes with exact bytes" =
  let result = match launch "/bin/cat" (pipedOptions [])
    Ok p =>
      let empty = bounded (writeAll p (encodeUtf8 ""))
      let written = bounded (writeAll p (encodeUtf8 "hello"))
      let closed = closeStdin p
      let got = bounded (read p ChildStdout 100)
      let ended = bounded (read p ChildStdout 100)
      let exited = bounded (wait p)
      let disposed = dispose p
      match (empty, written, closed, got, ended, exited, disposed)
        (Some (Ok _), Some (Ok _), Ok _, Some (Ok bytes), Some (Ok end), Some (Ok (Exited 0)), Ok _) =>
          decodeUtf8 bytes == Some "hello" && B.length end == 0
        _ => False
    _ => False
  expectTrue result

test "one write answers the count of the one chunk it wrote" =
  match launch "/bin/sh" (pipedOptions ["-c", "sleep 0.3; wc -c"])
    Ok p =>
      let small = bounded (write p (encodeUtf8 "hello"))
      let large = bounded (write p (encodeUtf8 (repeat 1000000 "x")))
      let closed = closeStdin p
      let counted = bounded (drain p ChildStdout None)
      let exited = bounded (wait p)
      let disposed = dispose p
      match (small, large, closed, counted, exited, disposed)
        (Some (Ok 5), Some (Ok n), Ok _, Some (Ok (Drained b)), Some (Ok (Exited 0)), Ok _) =>
          expectEqual
            (True, Some (intToString (5 + n)))
            (n > 0 && n < 1000000, map trim (decodeUtf8 b))
        _ => fail "the writes did not answer their counts"
    Err why => fail why

-- Writes `bytes` a chunk at a time, each chunk under `region`, until one does
-- not go; `sent` counts what has gone out.
-- A local loop cannot carry a signature, and without one its effect row does
-- not unify with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
writeCounting : Process p ->
  (Async <Clock, Exec p | e> (Result ProcessError Int) -> Async <Clock, Exec p | e> (Option (Result ProcessError Int))) ->
  Ref Int ->
  Bytes ->
  Async <Clock, Exec p | e> Unit
writeCounting p region sent bytes =
  if !sent >= B.length bytes then
    deferPure ()
  else
    deferThen
      (region (write p (B.take 65536 (B.drop !sent bytes))))
      (wrote => match wrote
        Some (Ok n) => deferThen (liftIO (_ => sent := !sent + n)) (_ =>
          writeCounting p region sent bytes)
        _ => deferPure ())

test "writeAll cut by a time limit answers nothing, and the child holds part of the message" =
  match launch "/bin/sh" (pipedOptions ["-c", "sleep 0.3; wc -c"])
    Ok p =>
      let bytes = encodeUtf8 (repeat 1000000 "x")
      let written = run (timeout (millis 100) (writeAll p bytes))
      let closed = closeStdin p
      let observed = bounded (read p ChildStdout 100)
      let exited = bounded (wait p)
      let disposed = dispose p
      match (closed, observed, exited, disposed)
        (Ok _, Some (Ok count), Some (Ok (Exited 0)), Ok _) =>
          let arrived =
            optionOr -1 (andThen (decodeUtf8 count) (s => Int.parse (trim s)))
          expectEqual
            (None, True)
            (map debug written, arrived > 0 && arrived < 1000000)
        _ => fail "the child was not heard from"
    Err why => fail why

test "a write loop with a time limit per chunk keeps the count of what the child got" =
  match launch "/bin/sh" (pipedOptions ["-c", "sleep 0.3; wc -c"])
    Ok p =>
      let sent = Ref 0
      let bytes = encodeUtf8 (repeat 1000000 "x")
      run (writeCounting p (timeout (millis 100)) sent bytes)
      let closed = closeStdin p
      let observed = bounded (read p ChildStdout 100)
      let exited = bounded (wait p)
      let disposed = dispose p
      match (closed, observed, exited, disposed)
        (Ok _, Some (Ok count), Some (Ok (Exited 0)), Ok _) =>
          expectEqual
            (True, Some (intToString !sent))
            (!sent > 0 && !sent < 1000000, map trim (decodeUtf8 count))
        _ => fail "the child was not heard from"
    Err why => fail why

test "cancellation wakes a parked read" =
  let result = match launch "/bin/cat" (pipedOptions [])
    Ok p =>
      let token = run (CancelToken.new ())
      let reading = scope
        (owner => deferThen
          (Scope.spawn
            owner
            (deferThen (sleep (millis 20)) (_ => CancelToken.cancel token)))
          (_ => until (CancelToken.wait token) (read p ChildStdout 100)))
      let got = bounded reading
      let closed = closeStdin p
      let exited = bounded (wait p)
      let disposed = dispose p
      match (got, closed, exited, disposed)
        (Some None, Ok _, Some (Ok (Exited 0)), Ok _) => True
        _ => False
    _ => False
  expectTrue result

test "a read cut while it waits has consumed nothing" =
  match launch "/bin/sh" (pipedOptions ["-c", "sleep 0.3; printf late"])
    Ok p =>
      let cut = run (timeout (millis 50) (read p ChildStdout 100))
      let kept = bounded (read p ChildStdout 100)
      let exited = bounded (wait p)
      bestEffort "the child is already collected" (dispose p)
      expectEqual
        (None, Some "Ok late", "Some (Ok (Exited 0))")
        (map debug cut, map readText kept, debug exited)
    Err why => fail why

test "a read under a reached limit still answers the bytes that are there" =
  match launch "/bin/sh" (pipedOptions ["-c", "printf waiting"])
    Ok p =>
      -- once the child has exited, what it wrote is in the pipe
      let exited = bounded (wait p)
      let token = run (CancelToken.new ())
      run (CancelToken.cancel token)
      let timed = run (timeout (millis 0) (read p ChildStdout 4))
      let cancelled =
        run (until (CancelToken.wait token) (read p ChildStdout 100))
      bestEffort "the child is already collected" (dispose p)
      expectEqual
        ("Some (Ok (Exited 0))", Some "Ok wait", Some "Ok ing")
        (debug exited, map readText timed, map readText cancelled)
    Err why => fail why

readText : Result ProcessError Bytes -> String
readText (Ok b) = "Ok \{option "?" identity (decodeUtf8 b)}"
readText (Err e) = "Err \{debug e}"

test "writeAll cut by a token answers nothing, and the child holds part of the message" =
  match launch "/bin/sh" (pipedOptions ["-c", "sleep 0.3; wc -c"])
    Ok p =>
      let token = run (CancelToken.new ())
      let bytes = encodeUtf8 (repeat 1000000 "x")
      let writing = scope
        (owner => deferThen
          (Scope.spawn
            owner
            (deferThen (sleep (millis 100)) (_ => CancelToken.cancel token)))
          (_ => until (CancelToken.wait token) (writeAll p bytes)))
      let written = run writing
      let closed = closeStdin p
      let observed = bounded (read p ChildStdout 100)
      let exited = bounded (wait p)
      let disposed = dispose p
      match (closed, observed, exited, disposed)
        (Ok _, Some (Ok count), Some (Ok (Exited 0)), Ok _) =>
          let arrived =
            optionOr -1 (andThen (decodeUtf8 count) (s => Int.parse (trim s)))
          expectEqual
            (None, True)
            (map debug written, arrived > 0 && arrived < 1000000)
        _ => fail "the child was not heard from"
    Err why => fail why

yieldSteps : Int -> Async e Unit
yieldSteps n =
  if n <= 0 then deferPure () else deferThen yield (_ => yieldSteps (n - 1))

-- The child reads as fast as it is written to, so the write seldom parks:
-- the turns between its chunks are what let the task that cancels the token
-- run.  That task cancels only when the write had begun by the end of its
-- own turns, so a scheduler that runs it to its end first, giving the writer
-- no turn between, leaves the token alone and the write goes out whole.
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
  match launch "/bin/sh" opts
    Ok p =>
      let token = run (CancelToken.new ())
      let bytes = encodeUtf8 (repeat 10000000 "x")
      let begun = Ref False
      let cancelTask = deferThen (yieldSteps 30) (_ =>
        if !begun then CancelToken.cancel token else deferPure ())
      let writing = scope
        (owner => deferThen (Scope.spawn owner cancelTask) (_ =>
          until
            (CancelToken.wait token)
            (deferThen (liftIO (_ => begun := True)) (_ => writeAll p bytes))))
      let written = run writing
      let closed = closeStdin p
      let exited = bounded (wait p)
      let disposed = dispose p
      expectEqual
        (None, "Ok ()", "Some (Ok (Exited 0))", "Ok ()")
        (map debug written, debug closed, debug exited, debug disposed)
    Err why => fail why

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

cleanupStart : Result (StartError (LaunchTicket p)) (Process p) ->
  <Clock, Exec p | e> Bool
cleanupStart (Ok p) =
  let closed = closeStdin p
  let exited = bounded (wait p)
  let disposed = dispose p
  match (closed, exited, disposed)
    (Ok _, Some (Ok _), Ok _) => True
    _ => False
cleanupStart (Err (StartCleanupPending _ ticket)) = drainLaunch ticket 400
cleanupStart (Err (StartRejected _)) = True

test "partial launch outcomes release their owners" =
  let cleanedStarted = match bounded (start "/bin/true" options)
    Some outcome => cleanupStart outcome
    None => False
  let rejected = match submit "/bin/true" options
    Ok ticket => cleanupStart (Err (StartCleanupPending ProcessBusy ticket))
    Err _ => False
  let refused = cleanupStart (Err (StartRejected ProcessBusy))
  -- what a cut `start` runs on the launch it had asked for
  let abandoned = match submit "/bin/true" options
    Ok ticket =>
      let ended = bounded (abandonLaunch 0 ticket)
      (map debug ended, debug (abortStart ticket))
    Err e => (None, debug e)
  expectEqual
    ([True, True, True], (Some "()", "Ok LaunchAborted"))
    ([cleanedStarted, rejected, refused], abandoned)

test "a backpressured worker does not prevent another worker or status progress" =
  let stalled = pipedOptions ["-c", "sleep 0.3; wc -c"]
  let echo = pipedOptions []
  let first = launch "/bin/sh" stalled
  let second = launch "/bin/cat" echo
  let result = match (first, second)
    (Ok a, Ok b) =>
      let token = run (CancelToken.new ())
      let progress = Ref False
      let status = Ref False
      let offset = Ref 0
      let writing =
        writeCounting
          a
          (until (CancelToken.wait token))
          offset
          (encodeUtf8 (repeat 1000000 "x"))
      let both = scope
        (owner => deferThen
          (Scope.spawn owner writing)
          (_ => deferThen
            (Scope.spawn
              owner
              (deferThen (sleep (millis 20)) (_ => liftIO (_ =>
                status := True))))
            (_ => deferThen
              (writeAll b (encodeUtf8 "ready"))
              (sent => deferThen
                (read b ChildStdout 100)
                (received => deferThen
                  (sleep (millis 100))
                  (_ => deferThen
                    (liftIO (_ =>
                      progress :=
                        !status
                          && (match (sent, received)
                            (Ok _, Ok bytes) => decodeUtf8 bytes == Some "ready"
                            _ => False)))
                    (_ => CancelToken.cancel token)))))))
      let finished = bounded both
      let closedA = closeStdin a
      let closedB = closeStdin b
      let observed = bounded (read a ChildStdout 100)
      let exitedA = bounded (wait a)
      let exitedB = bounded (wait b)
      let disposedA = dispose a
      let disposedB = dispose b
      match (
        finished,
        observed,
        exitedA,
        exitedB,
        disposedA,
        disposedB,
        closedA,
        closedB,
      )
        (Some _, Some (Ok count), Some (Ok (Exited 0)), Some (Ok (Exited 0)), Ok _, Ok _, Ok _, Ok _) =>
          !progress
            && !status
            && !offset > 0
            && !offset < 1000000
            && map trim (decodeUtf8 count) == Some (intToString !offset)
        _ => False
    _ =>
      let _ = map (p => cleanupStart (Ok p)) first
      let _ = map (p => cleanupStart (Ok p)) second
      False
  expectTrue result

sleeper : SpawnOptions
sleeper = { options | arguments = ["30"] }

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
    (optionOr (Err ProcessBusy) (bounded (wait p)))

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
stopSleeper graceMs = match launch "/bin/sleep" sleeper
  Ok p => match stopAndDispose p graceMs (deadlineIn boundMs)
    (Ok result, _, Ok _) => Some result
    _ => None
  _ => None

test "terminate on a disposed handle is ProcessClosed" =
  match launch "/bin/true" options
    Ok p =>
      let exited = bounded (wait p)
      let disposed = dispose p
      let stopped = run (terminateUntil p (millis 100) (deadlineIn boundMs))
      expectTrue (match (exited, disposed, stopped)
        (Some (Ok _), Ok _, Err ProcessClosed) => True
        _ => False)
    Err why => fail why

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

-- Reads the line `stubborn` writes once its TERM trap is installed: whether it
-- arrived within the bound.
heardReady : Process p -> <Clock, Exec p> Bool
heardReady p = match bounded (read p ChildStdout 100)
  Some (Ok bytes) => B.length bytes > 0
  _ => False

-- The child reports readiness once its TERM trap is installed, so a Terminate
-- sent after the read cannot land before the trap. A child that never reports
-- within `boundMs` is killed, and gives an `Err`. A stop that ends in
-- `KillTimedOut` is still an `Ok`, so the row can name it.
stopStubborn : (Int, Int) ->
  <Clock, Exec "/bin/sh"> Result String (StopResult, Int)
stopStubborn (deadlineMs, graceMs) = match launch "/bin/sh" stubborn
  Ok p =>
    if heardReady p then match stopAndDispose p graceMs (deadlineIn deadlineMs)
      (Ok KillTimedOut, ms, _) => Ok (KillTimedOut, ms)
      (Ok result, ms, Ok _) => Ok (result, ms)
      (Ok result, ms, Err _) =>
        Err
          "\{showResult result} after \{intToString ms} ms, then dispose failed"
      (Err _, _, _) => Err "the stop answered an error"
    else
      match stopAndDispose p 0 (deadlineIn boundMs)
        (_, _, disposed) => bestEffort "the child is being abandoned" disposed
      Err "the child never reported ready within \{intToString boundMs} ms"
  Err why => Err "the child did not start: \{why}"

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

-- What `drain` answers for the standard output of `sh -c script`, read with
-- `limit` under a time limit of `ms` and a token, while `prepare` runs beside
-- it; the child is then killed.
drainShell : String ->
  Option Int ->
  Int ->
  (CancelToken -> Async <Clock, Exec "/bin/sh"> Unit) ->
  <Clock, Exec "/bin/sh"> Result String DrainResult
drainShell script limit ms prepare =
  let opts = { options | arguments = ["-c", script], stdout = Piped }
  match launch "/bin/sh" opts
    Ok p =>
      let drained =
        run
          (scope
            (owner => deferThen
              (CancelToken.new ())
              (token => deferThen (Scope.spawn owner (prepare token)) (_ =>
                until
                  (CancelToken.wait token)
                  (timeout (millis ms) (drain p ChildStdout limit))))))
      let later = run (Deadline.after (millis 2000))
      bestEffort
        "the child is killed only to clean up"
        (run (terminateUntil p (millis 0) later))
      bestEffort "the child is already collected" (dispose p)
      match drained
        None => Err "cancelled"
        Some None => Err "timed out"
        Some (Some answer) => mapErr debug answer
    Err why => Err "the child did not start: \{why}"

-- Launches a shell that writes a file of its own after 300 ms, in a region
-- that is cancelled after `turns` turns of the scheduler.  The cancellation
-- finds the launch not yet asked for, in flight, or over with the child
-- started, as `turns` and the speed of the launch have it.  A child that
-- started is its owner's to stop, and is stopped here.
cancelledLaunch : String -> Int -> <Clock, Exec> Result String String
cancelledLaunch dir turns =
  let stop = newEvent ()
  let deadline = run (Deadline.after (millis 5000))
  let opts = markerOptions (markerOf dir turns)
  let outcome =
    run
      (scope
        (owner => deferThen
          (Scope.spawn
            owner
            (deferThen (yieldSteps turns) (_ => liftIO (_ =>
              setEventInPlace stop))))
          (_ => until (waitEvent stop) (start "/bin/sh" opts))))
  match outcome
    None => Ok "cancelled"
    Some (Ok p) => match (
      run (terminateUntil p (millis 0) deadline),
      dispose p,
    )
      (Ok (Killed _), Ok _) => Ok "started, and stopped by its owner"
      (stopped, disposed) =>
        Err "started, then \{debug stopped} and \{debug disposed}"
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
stopWhileCancelled _ = match launch "/bin/sh" stubborn
  Ok p =>
    let ready = heardReady p
    let stopped =
      run
        (timeout
          (millis 50)
          (terminateUntil p (millis 300) (deadlineIn boundMs)))
    reapAfterStop p (optionOr (Ok KillTimedOut) stopped)
    bestEffort "the child is already collected" (dispose p)
    match (ready, stopped)
      (True, Some (Ok (Killed _))) => Ok "killed"
      (True, None) => Err "the stop was cancelled, and the child left running"
      (True, Some other) => Err "the stop answered \{debug other}"
      _ => Err "the child never reported ready"
  Err why => Err "the child did not start: \{why}"

test "a stop goes on to the kill though the task that asked for it is cancelled meanwhile" =
  expectEqual (Ok "killed") (stopWhileCancelled ())

-- The directory is removed after `workDirAt` accepts it, so the launch is what
-- finds it missing.
test "a launch into a missing directory names it" =
  match withTempDir "medaka-process-async-gone" (dir => workDirAt dir)
    Ok (Ok gone) =>
      let opts = { options | workDir = gone }
      expectEqual
        "could not start the program: entering its working directory failed: \{workDirPath gone}: no such file or directory"
        (match bounded (start "/bin/true" opts)
          Some (Err e) => display e
          _ => "the launch did not fail")
    other => fail "no removed directory: \{debug other}"

test "a launch carries many arguments, many variables and a long argument" =
  let script = "[ $# -eq 301 ] && [ ${#1} -eq 100000 ] && [ \"$V299\" = y ]"
  let opts = { options |
    arguments = ["-c", script, "sh", repeat 100000 "x"] ++ replicate 300 "a",
    environment = map (i => ("V\{intToString i}", "y")) [0..300],
  }
  let result = match launch "/bin/sh" opts
    Ok p =>
      let exited = bounded (wait p)
      match dispose p
        Ok _ => debug exited
        Err e => "dispose failed: \{debug e}"
    Err why => why
  expectEqual "Some (Ok (Exited 0))" result

drainedText : Result String DrainResult -> Result String String
drainedText r = match r
  Ok (Drained b) => Ok "Drained \{text b}"
  Ok (DrainLimited b) => Ok "DrainLimited \{text b}"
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

test "a drain cut by its time limit or its token answers nothing" =
  expectEqual
    [Err "timed out", Err "cancelled"]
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

test "bounding the wait and stopping the child lets a drain answer what it wrote" =
  let opts = { options |
    arguments = ["-c", "printf ab; exec sleep 5"],
    stdout = Piped,
  }
  match launch "/bin/sh" opts
    Ok p =>
      let both = scope (owner => defer
        out <- Scope.spawnTask owner (drain p ChildStdout None)
        ended <- timeout (millis 300) (wait p)
        limit <- Deadline.after (millis boundMs)
        stopped <- terminateUntil p (millis 0) limit
        got <- await out
        deferPure (ended, stopped, got))
      let answer = bounded both
      bestEffort "the child is already collected" (dispose p)
      match answer
        Some (ended, stopped, got) =>
          expectEqual
            (None, "Ok (Killed (Signalled 9 False))", Ok "Drained ab")
            (map debug ended, debug stopped, drainedText (mapErr debug got))
        None => fail "the drain did not answer"
    Err why => fail why

-- The pattern `drain`'s documentation gives: each stream drained in a task of
-- its own while the child is waited for.  The child writes more than a pipe
-- holds to both, so it finishes only if both are read at once.
test "draining both streams in tasks of their own collects a child that fills both" =
  let opts = { options |
    arguments =
      ["-c", "head -c 200000 /dev/zero; head -c 150000 /dev/zero >&2"],
    stdout = Piped,
    stderr = Piped,
  }
  let collected = match launch "/bin/sh" opts
    Ok p =>
      let both = scope
        (owner => deferThen
          (Scope.spawnTask owner (drain p ChildStdout None))
          (outTask => deferThen
            (Scope.spawnTask owner (drain p ChildStderr None))
            (errTask => deferThen
              (wait p)
              (ended => deferThen
                (await outTask)
                (out => deferThen (await errTask) (err => deferPure (
                  ended,
                  out,
                  err,
                )))))))
      let answer = Async.run (timeout (millis 10000) both)
      bestEffort "the child is already collected" (dispose p)
      match answer
        Some (Ok (Exited 0), Ok (Drained out), Ok (Drained err)) =>
          Ok (B.length out, B.length err)
        other => Err (debug other)
    _ => Err "the child did not start"
  expectEqual (Ok (200000, 150000)) collected

test "a read begun by a cancelled task takes nothing of the output already waiting" =
  match launch "/bin/sh" (pipedOptions ["-c", "printf waiting"])
    Ok p =>
      -- once the child has exited, what it wrote is in the pipe
      let exited = bounded (wait p)
      let cut = run (cancelledBefore (read p ChildStdout 100))
      let kept = bounded (read p ChildStdout 100)
      bestEffort "the child is already collected" (dispose p)
      expectEqual
        ("Some (Ok (Exited 0))", None, Some "Ok waiting")
        (debug exited, map debug cut, map readText kept)
    Err why => fail why

test "a write begun by a cancelled task sends nothing though the pipe has room" =
  match launch "/bin/cat" (pipedOptions [])
    Ok p =>
      let cut = run (cancelledBefore (write p (encodeUtf8 "lost")))
      let cutAll = run (cancelledBefore (writeAll p (encodeUtf8 "lost")))
      let cutEmpty = run (cancelledBefore (write p (encodeUtf8 "")))
      let nothing = run (cancelledBefore (writeAll p (encodeUtf8 "")))
      let sent = bounded (writeAll p (encodeUtf8 "kept"))
      let closed = closeStdin p
      let echoed = bounded (drain p ChildStdout None)
      let exited = bounded (wait p)
      bestEffort "the child is already collected" (dispose p)
      expectEqual
        (
          (None, None, None, None),
          "Some (Ok ())",
          "Ok ()",
          Some (Ok "Drained kept"),
          "Some (Ok (Exited 0))",
        )
        (
          (
            map debug cut,
            map debug cutAll,
            map debug cutEmpty,
            map debug nothing,
          ),
          debug sent,
          debug closed,
          map (r => drainedText (mapErr debug r)) echoed,
          debug exited,
        )
    Err why => fail why

-- The pipe is filled first, so the write of the mark finds no room and is cut
-- while it waits.  The mark is two pages, which a full pipe cannot take any
-- part of.
test "a write cut while it waits has written nothing" =
  match launch "/bin/sh" (pipedOptions ["-c", "sleep 0.6; cat"])
    Ok p =>
      let sent = Ref 0
      let filler = encodeUtf8 (repeat 1000000 "x")
      run (writeCounting p (timeout (millis 50)) sent filler)
      let mark =
        run (timeout (millis 50) (write p (encodeUtf8 (repeat 8192 "M"))))
      let closed = closeStdin p
      let echoed = bounded (drain p ChildStdout None)
      let exited = bounded (wait p)
      bestEffort "the child is already collected" (dispose p)
      match echoed
        Some (Ok (Drained b)) =>
          expectEqual
            (
              None,
              True,
              Some (repeat !sent "x"),
              "Ok ()",
              "Some (Ok (Exited 0))",
            )
            (
              map debug mark,
              !sent > 0 && !sent < 1000000,
              decodeUtf8 b,
              debug closed,
              debug exited,
            )
        _ => fail "the child's echo did not end"
    Err why => fail why

-- A write of its own tag to the child, begun `begin` steps into a region that
-- is cut after `cut` steps: the tag when the region answered that the write
-- finished.
cutWrite : Scope ->
  Process p ->
  (Int, Int) ->
  Async <Clock, Exec p | e> (Option String)
cutWrite owner p (cut, begin) = defer
  let tag = "[\{debug cut}.\{debug begin}]"
  stop <- liftIO (_ => newEvent ())
  Scope.spawn
    owner
    (deferThen (idle cut) (_ => liftIO (_ => setEventInPlace stop)))
  answer <- until
    (waitEvent stop)
    (deferThen (idle begin) (_ => writeAll p (encodeUtf8 tag)))
  deferPure (match answer
    Some (Ok _) => Some tag
    _ => None)

-- The answers of `cutWrite` at each of `turns`, the last first.
cutWrites : Scope ->
  Process p ->
  List (Int, Int) ->
  Async <Clock, Exec p | e> (List (Option String))
cutWrites owner p turns = go turns []
  where
    go [] seen = deferPure seen
    go (at :: rest) seen =
      deferThen (cutWrite owner p at) (tag => go rest (tag :: seen))

-- Every cut and start up to 12 steps.  Each tag fits the pipe at once, so a
-- write has put its whole tag in the pipe or nothing.  What the child echoes
-- is compared with the tags of the writes that answered: a write that was
-- cut and still wrote, or one that wrote and was then cut, is a difference.
test "a pipe write cut at any turn has reached the child exactly when it answered that it finished" =
  match launch "/bin/cat" (pipedOptions [])
    Ok p =>
      let turns = flatMap (cut => map (begin => (cut, begin)) [0..=12]) [0..=12]
      let seen = run (scope (owner => cutWrites owner p turns))
      let closed = closeStdin p
      let echoed = bounded (drain p ChildStdout None)
      let exited = bounded (wait p)
      bestEffort "the child is already collected" (dispose p)
      expectEqual
        (
          Some
            (Ok
              ("Drained " ++ fold (acc tag => optionOr "" tag ++ acc) "" seen)),
          True,
          True,
          "Ok ()",
          "Some (Ok (Exited 0))",
        )
        (
          map (r => drainedText (mapErr debug r)) echoed,
          any isSome seen,
          any isNone seen,
          debug closed,
          debug exited,
        )
    Err why => fail why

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
-- steps, the write begins `begin` steps in, and the task whose finalizer
-- cancels the token starts `launched` steps in: over the three, the finalizer
-- falls in every turn there is between two looks of the write.  The answer
-- the writing task got, when it got one.
tokenWrite : Scope ->
  Process p ->
  String ->
  (Int, Int, Int) ->
  Async <Clock, Exec p | e> (Option String)
tokenWrite owner p message (cut, begin, launched) = defer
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
        (deferThen (idle launched) (_ =>
          finally (spinning 400) (CancelToken.cancel token)))
      idle begin
      answer <- until (CancelToken.wait token) (writeAll p (encodeUtf8 message))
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
test "a pipe write cancelled with the task that cancels its token does not answer that it was cut" =
  match launch "/bin/cat" (pipedOptions [])
    Ok p =>
      let turns =
        flatMap
          (cut =>
            flatMap
              (begin => map (launched => (cut, begin, launched)) [0..=5])
              [0..=10])
          [0..=20]
      let seen = run (scope (owner => tokenWrites owner p True turns))
      let empty = run (scope (owner => tokenWrites owner p False turns))
      let closed = closeStdin p
      let echoed = bounded (drain p ChildStdout None)
      let exited = bounded (wait p)
      bestEffort "the child is already collected" (dispose p)
      let answers = filterMap snd (seen ++ empty)
      let sent = filter ((_, answer) => isSome answer) seen
      expectEqual
        (
          [],
          Some
            (Ok
              ("Drained "
                ++ fold (acc (message, _) => message ++ acc) "" sent)),
          (True, True, True),
          "Ok ()",
          "Some (Ok (Exited 0))",
        )
        (
          take 3 (filter (a => not (startsWith "Some (Ok " a)) answers),
          map (r => drainedText (mapErr debug r)) echoed,
          (
            not (isEmpty sent),
            length sent < length seen,
            any ((_, answer) => isSome answer) empty,
          ),
          debug closed,
          debug exited,
        )
    Err why => fail why

-- A megabyte written to the end, which a child that was not yet reading
-- would not allow, and then a write of 4 MiB, 64 chunks, in a region that is
-- cut a few steps in: whether that write answered.
pacedWriteCut : Process p -> Async <Clock, Exec p | e> Bool
pacedWriteCut p = scope (owner => defer
  _ <- writeAll p (encodeUtf8 (repeat 1048576 "x"))
  done <- liftIO (_ => Ref False)
  stop <- liftIO (_ => newEvent ())
  Scope.spawn owner (pacer done)
  Scope.spawn
    owner
    (deferThen (idle 4) (_ => liftIO (_ => setEventInPlace stop)))
  answer <- until
    (waitEvent stop)
    (writeAll p (encodeUtf8 (repeat 4194304 "x")))
  liftIO (_ => done := True)
  deferPure (isSome answer))

-- The child counts what it is sent.  With the pacer it has emptied the pipe
-- by each look of the writer, so the writer never parks and only the test of
-- each look can end it.  The region is cut within sixteen looks, and a look
-- writes at most 64 KiB, so more than the first megabyte and one more at the
-- child is chunks written by a cancelled task.
test "a pipe write sends no further chunk once its task is cancelled, though the pipe takes every chunk at once" =
  match launch "/bin/sh" (pipedOptions ["-c", "wc -c"])
    Ok p =>
      let answered = bounded (pacedWriteCut p)
      let closed = closeStdin p
      let counted = bounded (drain p ChildStdout None)
      let exited = bounded (wait p)
      bestEffort "the child is already collected" (dispose p)
      let arrived = match counted
        Some (Ok (Drained b)) =>
          optionOr (0 - 1) (andThen (decodeUtf8 b) (s => Int.parse (trim s)))
        _ => 0 - 1
      expectEqual
        (Some False, [], "Ok ()", "Some (Ok (Exited 0))")
        (
          answered,
          filter (n => n < 1048576 || n > 2097152) [arrived],
          debug closed,
          debug exited,
        )
    Err why => fail why

test "a wait begun by a cancelled task does not collect a child that has exited" =
  let opts = { options | arguments = ["-c", "exit 3"] }
  match launch "/bin/sh" opts
    Ok p =>
      let watched = length (exitWaits p)
      run (awaitAny (exitWaits p))
      let cut = run (cancelledBefore (wait p))
      -- a collected child has no exit left to watch
      let uncollected = length (exitWaits p)
      let exited = bounded (wait p)
      bestEffort "the child is already collected" (dispose p)
      expectEqual
        (1, None, 1, "Some (Ok (Exited 3))")
        (watched, map debug cut, uncollected, debug exited)
    Err why => fail why

-- Starts a shell that creates `marker`, in a task that is already cancelled;
-- whether the start answered, and whether the child ran.
startCancelled : String ->
  (Async <Clock, Exec "/bin/sh"> (Result (StartError (LaunchTicket "/bin/sh")) (Process "/bin/sh")) -> Async <Clock, Exec "/bin/sh"> Bool) ->
  <Clock, Exec "/bin/sh", FileRead> (Bool, Bool)
startCancelled marker bound =
  let opts = { options | arguments = ["-c", ": > \"$1\"", "sh", marker] }
  let answered = run (bound (start "/bin/sh" opts))
  run (sleep (millis 300))
  (answered, fileExists marker)

-- The second start sits under a limit already reached, where an operation gets
-- one try; a task cancelled before it gets there gets none.
test "a start begun by a cancelled task answers nothing and starts no child" =
  expectEqual
    (Ok [(False, False), (False, False)])
    (withTempDir "medaka-process-async-before" (dir => [
      startCancelled "\{dir}/expired" (op =>
        deferMap isSome (cancelledBefore (timeout (millis 0) op))),
      startCancelled "\{dir}/live" (op => deferMap isSome (cancelledBefore op)),
    ]))

-- # A started child and a dropped answer

-- Whether no thread of this process has a child left, running or dead and
-- uncollected; `None` where the host does not say.
childless : Unit -> <FileRead> Option Bool
childless () = match listDir "/proc/self/task"
  Ok tasks => Some (all taskChildless tasks)
  Err _ => None

taskChildless : String -> <FileRead> Bool
taskChildless task = match readFile "/proc/self/task/\{task}/children"
  Ok pids => trim pids == ""
  Err _ => False

-- Ends and disposes of the child of a start that answered one.
stopStarted : Result e (Process p) -> Async <Clock, Exec p | e2> Unit
stopStarted (Err _) = deferPure ()
stopStarted (Ok p) = defer
  limit <- Deadline.after (millis boundMs)
  _ <- terminateUntil p (millis 0) limit
  liftIO (_ => bestEffort "the child has been stopped" (dispose p))

-- A child started and waited for in a task of a race that a sleep of
-- `cut` microseconds may win.  The child ends by itself soon after, so a
-- scheduler under which the sleep cannot win does not hold the test up.
racedStart : Int -> Async <Clock, Exec "/bin/sleep"> Bool
racedStart cut =
  deferMap
    isSome
    (race [
      deferMap (_ => ()) (sleep (micros cut)),
      bracket
        (start "/bin/sleep" { options | arguments = ["0.1"] })
        stopStarted
        (started => match started
          Ok p => deferMap (_ => ()) (wait p)
          Err _ => deferPure ()),
    ])

test "a child started under bracket in a task of a race is stopped when the race drops the task" =
  let races = map (i => run (racedStart (i * 50))) [0..=59]
  match childless ()
    Some none => expectEqual (60, True) (length races, none)
    None => expectTrue True
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "run" false) (mem "sleep" false) (mem "liftIO" false) (mem "yield" false) (mem "concurrent" false) (mem "await" false) (mem "until" false) (mem "timeout" false) (mem "waitEvent" false) (mem "newEvent" false) (mem "setEventInPlace" false) (mem "awaitAny" false) (mem "finally" false) (mem "bracket" false) (mem "race" false))))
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
(DUse false (UseGroup ("process_async") ((mem "start" false) (mem "wait" false) (mem "read" false) (mem "write" false) (mem "writeAll" false) (mem "drain" false) (mem "terminateUntil" false) (mem "StopResult" true) (mem "exitWaits" false) (mem "abandonLaunch" false) (mem "DrainResult" true))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false) (mem "decodeUtf8" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "repeat" false) (mem "startsWith" false) (mem "trim" false))))
(DUse false (UseGroup ("fs") ((mem "listDir" false) (mem "withTempDir" false))))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DUse false (UseGroup ("time" "duration") ((mem "micros" false) (mem "millis" false) (mem "toMillis" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectTrue" false) (mem "fail" false) (mem "labelFail" false))))
(DTypeSig false "options" (TyCon "SpawnOptions"))
(DFunDef false "options" () (ERecordCreate "SpawnOptions" ((fa "arguments" (EListLit)) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "stdin" (EVar "Null")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup")))))
(DTypeSig false "pipedOptions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "SpawnOptions")))
(DFunDef false "pipedOptions" ((PVar "args")) (ERecordUpdate (EVar "options") ((fa "arguments" (EVar "args")) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Piped")))))
(DTypeSig false "boundMs" (TyCon "Int"))
(DFunDef false "boundMs" () (ELit (LInt 5000)))
(DTypeSig false "bounded" (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyVar "a")) (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "bounded" ((PVar "operation")) (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (EVar "boundMs"))) (EVar "operation"))))
(DTypeSig false "launch" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyEffect ("Clock" (atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Process") (TyVar "program")))))))
(DFunDef false "launch" ((PVar "program") (PVar "opts")) (EMatch (EApp (EVar "bounded") (EApp (EApp (EVar "start") (EVar "program")) (EVar "opts"))) (arm (PCon "Some" (PCon "Ok" (PVar "p"))) () (EApp (EVar "Ok") (EVar "p"))) (arm (PCon "Some" (PCon "Err" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "display") (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the start passed its bound"))))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EVar "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTest false "how a drain and a stop ended can be compared and printed" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (ELit (LString "Stopped (Exited 3)")) (ELit (LString "Killed (Signalled 9 False)")) (ELit (LString "KillTimedOut"))))) (ETuple (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "Drained") (EApp (EVar "encodeUtf8") (ELit (LString "a")))) (EApp (EVar "Drained") (EApp (EVar "encodeUtf8") (ELit (LString "a"))))) (EBinOp "/=" (EApp (EVar "Drained") (EApp (EVar "encodeUtf8") (ELit (LString "a")))) (EApp (EVar "DrainLimited") (EApp (EVar "encodeUtf8") (ELit (LString "a")))))) (EBinOp "/=" (EApp (EVar "Stopped") (EApp (EVar "Exited") (ELit (LInt 0)))) (EVar "KillTimedOut"))) (EListLit (EApp (EVar "debug") (EApp (EVar "Stopped") (EApp (EVar "Exited") (ELit (LInt 3))))) (EApp (EVar "debug") (EApp (EVar "Killed") (EApp (EApp (EVar "Signalled") (ELit (LInt 9))) (EVar "False")))) (EApp (EVar "debug") (EVar "KillTimedOut"))))))
(DTest false "cancel tokens retain cancellation" (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "before") (EApp (EVar "CancelToken.isCancelledNow") (EVar "token"))) (DoExpr (EApp (EVar "run") (EApp (EVar "CancelToken.cancel") (EVar "token")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True"))) (ETuple (EVar "before") (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")))))))
(DTest false "deadline wait remains absolute after delayed scheduling" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5)))))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "Deadline.expiredNow") (EVar "deadline"))))))
(DTypeSig false "markerOptions" (TyFun (TyCon "String") (TyCon "SpawnOptions")))
(DFunDef false "markerOptions" ((PVar "marker")) (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; : > \"$1\"")) (ELit (LString "sh")) (EVar "marker"))))))
(DTypeSig false "startUnder" (TyFun (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/sh")) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyAuth "/bin/sh")))) (TyApp (TyCon "Process") (TyAuth "/bin/sh")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/sh")) (Some "e"))) (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("Clock" (atom "Exec" "/bin/sh") "FileRead") (Some "e") (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "startUnder" ((PVar "bound") (PVar "marker")) (EBlock (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "bound") (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EApp (EVar "markerOptions") (EVar "marker")))))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 700)))))) (DoExpr (ETuple (EVar "cut") (EApp (EVar "fileExists") (EVar "marker"))))))
(DTest false "a start cut by an expired time limit leaves no child running" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "True") (EVar "False")))) (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-expired"))) (ELam ((PVar "dir")) (EApp (EApp (EVar "startUnder") (ELam ((PVar "op")) (EApp (EApp (EVar "deferMap") (EVar "isNone")) (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "op"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/ran"))))))))
(DTest false "a start under a cancelled token and a passed deadline answers for the outer limit and leaves no child" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt -1)))))) (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoExpr (EApp (EVar "run") (EApp (EVar "CancelToken.cancel") (EVar "token")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "True") (EVar "False")))) (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-both"))) (ELam ((PVar "dir")) (EApp (EApp (EVar "startUnder") (ELam ((PVar "op")) (EApp (EApp (EVar "deferMap") (EVar "isNone")) (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EVar "until") (EApp (EVar "Deadline.wait") (EVar "deadline"))) (EVar "op")))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/ran"))))))))))
(DTest false "launch transfers an owner and observes direct child exit" (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "startAndWait" (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/true")) (Some "e"))) (TyCon "Bool"))))
(DFunDef false "startAndWait" ((PVar "deadline")) (EApp (EApp (EVar "deferMap") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "Some") (EVar "True"))))) (EApp (EApp (EVar "until") (EApp (EVar "Deadline.wait") (EVar "deadline"))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "start") (ELit (LString "/bin/true"))) (EVar "options"))) (ELam ((PVar "outcome")) (EMatch (EVar "outcome") (arm (PCon "Ok" (PVar "p")) () (EApp (EApp (EVar "deferThen") (EApp (EVar "wait") (EVar "p"))) (ELam ((PVar "exited")) (EApp (EVar "liftIO") (ELam (PWild) (EMatch (ETuple (EVar "exited") (EApp (EVar "dispose") (EVar "p"))) (arm (PTuple (PCon "Ok" (PCon "Exited" (PLit (LInt 0)))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))) (arm PWild () (EApp (EVar "deferPure") (EVar "False")))))))))
(DTest false "more tasks than the launch queue holds all start their program" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 20000)))))) (DoLet false false (PVar "ran") (EApp (EVar "run") (EApp (EVar "concurrent") (EApp (EApp (EVar "replicate") (ELit (LInt 24))) (EApp (EVar "startAndWait") (EVar "deadline")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 24))) (EApp (EApp (EVar "count") (EVar "identity")) (EVar "ran"))))))
(DTest false "a wait watches the child's exit while it runs, and nothing of a collected child" (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "read line"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "running") (EApp (EVar "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "collected") (EApp (EVar "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "running") (EVar "closed") (EVar "exited") (EVar "collected") (EVar "disposed")) (arm (PTuple (PLit (LInt 1)) (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PCon "Exited" PWild))) (PLit (LInt 0)) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "a cut wait leaves the child running" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sleep"))) (EVar "sleeper")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 50)))) (EApp (EVar "wait") (EVar "p"))))) (DoLet false false (PVar "watched") (EApp (EVar "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (ELit (LInt 0))) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (arm (PTuple (PVar "stopped") PWild (PVar "disposed")) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (ELit (LInt 1)) (ELit (LString "Ok (Killed (Signalled 9 False))")) (ELit (LString "Ok ()")))) (ETuple (EApp (EApp (EVar "map") (EVar "debug")) (EVar "cut")) (EVar "watched") (EApp (EVar "debug") (EVar "stopped")) (EApp (EVar "debug") (EVar "disposed"))))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "writes and reads child pipes with exact bytes" (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "empty") (EApp (EVar "bounded") (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "")))))) (DoLet false false (PVar "written") (EApp (EVar "bounded") (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "hello")))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "got") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "ended") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "empty") (EVar "written") (EVar "closed") (EVar "got") (EVar "ended") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Some" (PCon "Ok" PWild)) (PCon "Some" (PCon "Ok" PWild)) (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PVar "bytes"))) (PCon "Some" (PCon "Ok" (PVar "end"))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "decodeUtf8") (EVar "bytes")) (EApp (EVar "Some") (ELit (LString "hello")))) (EBinOp "==" (EApp (EVar "B.length") (EVar "end")) (ELit (LInt 0))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "one write answers the count of the one chunk it wrote" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "small") (EApp (EVar "bounded") (EApp (EApp (EVar "write") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "hello")))))) (DoLet false false (PVar "large") (EApp (EVar "bounded") (EApp (EApp (EVar "write") (EVar "p")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "counted") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "small") (EVar "large") (EVar "closed") (EVar "counted") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Some" (PCon "Ok" (PLit (LInt 5)))) (PCon "Some" (PCon "Ok" (PVar "n"))) (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PCon "Drained" (PVar "b")))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EApp (EVar "Some") (EApp (EVar "intToString") (EBinOp "+" (ELit (LInt 5)) (EVar "n")))))) (ETuple (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 1000000)))) (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EVar "b")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the writes did not answer their counts")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "writeCounting" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int"))))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Unit")))))))
(DFunDef false "writeCounting" ((PVar "p") (PVar "region") (PVar "sent") (PVar "bytes")) (EIf (EBinOp ">=" (EUnOp "!" (EVar "sent")) (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EVar "region") (EApp (EApp (EVar "write") (EVar "p")) (EApp (EApp (EVar "B.take") (ELit (LInt 65536))) (EApp (EApp (EVar "B.drop") (EUnOp "!" (EVar "sent"))) (EVar "bytes")))))) (ELam ((PVar "wrote")) (EMatch (EVar "wrote") (arm (PCon "Some" (PCon "Ok" (PVar "n"))) () (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "sent")) (EBinOp "+" (EUnOp "!" (EVar "sent")) (EVar "n")))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "writeCounting") (EVar "p")) (EVar "region")) (EVar "sent")) (EVar "bytes"))))) (arm PWild () (EApp (EVar "deferPure") (ELit LUnit))))))))
(DTest false "writeAll cut by a time limit answers nothing, and the child holds part of the message" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoLet false false (PVar "written") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 100)))) (EApp (EApp (EVar "writeAll") (EVar "p")) (EVar "bytes"))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PVar "count"))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBlock (DoLet false false (PVar "arrived") (EApp (EApp (EVar "optionOr") (ELit (LInt -1))) (EApp (EApp (EVar "andThen") (EApp (EVar "decodeUtf8") (EVar "count"))) (ELam ((PVar "s")) (EApp (EVar "Int.parse") (EApp (EVar "trim") (EVar "s"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "True"))) (ETuple (EApp (EApp (EVar "map") (EVar "debug")) (EVar "written")) (EBinOp "&&" (EBinOp ">" (EVar "arrived") (ELit (LInt 0))) (EBinOp "<" (EVar "arrived") (ELit (LInt 1000000))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child was not heard from")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "a write loop with a time limit per chunk keeps the count of what the child got" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "sent") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoExpr (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "writeCounting") (EVar "p")) (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 100))))) (EVar "sent")) (EVar "bytes")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PVar "count"))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EApp (EVar "Some") (EApp (EVar "intToString") (EUnOp "!" (EVar "sent")))))) (ETuple (EBinOp "&&" (EBinOp ">" (EUnOp "!" (EVar "sent")) (ELit (LInt 0))) (EBinOp "<" (EUnOp "!" (EVar "sent")) (ELit (LInt 1000000)))) (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EVar "count")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child was not heard from")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "cancellation wakes a parked read" (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "reading") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))))))) (DoLet false false (PVar "got") (EApp (EVar "bounded") (EVar "reading"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "got") (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Some" (PCon "None")) (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "a read cut while it waits has consumed nothing" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; printf late"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 50)))) (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100)))))) (DoLet false false (PVar "kept") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LString "Ok late"))) (ELit (LString "Some (Ok (Exited 0))")))) (ETuple (EApp (EApp (EVar "map") (EVar "debug")) (EVar "cut")) (EApp (EApp (EVar "map") (EVar "readText")) (EVar "kept")) (EApp (EVar "debug") (EVar "exited"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "a read under a reached limit still answers the bytes that are there" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "printf waiting"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoExpr (EApp (EVar "run") (EApp (EVar "CancelToken.cancel") (EVar "token")))) (DoLet false false (PVar "timed") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 0)))) (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 4)))))) (DoLet false false (PVar "cancelled") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100)))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "Some (Ok (Exited 0))")) (EApp (EVar "Some") (ELit (LString "Ok wait"))) (EApp (EVar "Some") (ELit (LString "Ok ing"))))) (ETuple (EApp (EVar "debug") (EVar "exited")) (EApp (EApp (EVar "map") (EVar "readText")) (EVar "timed")) (EApp (EApp (EVar "map") (EVar "readText")) (EVar "cancelled"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "readText" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Bytes")) (TyCon "String")))
(DFunDef false "readText" ((PCon "Ok" (PVar "b"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Ok ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "identity")) (EApp (EVar "decodeUtf8") (EVar "b"))))) (ELit (LString ""))))
(DFunDef false "readText" ((PCon "Err" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Err ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "e")))) (ELit (LString ""))))
(DTest false "writeAll cut by a token answers nothing, and the child holds part of the message" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoLet false false (PVar "writing") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 100))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EVar "writeAll") (EVar "p")) (EVar "bytes")))))))) (DoLet false false (PVar "written") (EApp (EVar "run") (EVar "writing"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PVar "count"))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBlock (DoLet false false (PVar "arrived") (EApp (EApp (EVar "optionOr") (ELit (LInt -1))) (EApp (EApp (EVar "andThen") (EApp (EVar "decodeUtf8") (EVar "count"))) (ELam ((PVar "s")) (EApp (EVar "Int.parse") (EApp (EVar "trim") (EVar "s"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "True"))) (ETuple (EApp (EApp (EVar "map") (EVar "debug")) (EVar "written")) (EBinOp "&&" (EBinOp ">" (EVar "arrived") (ELit (LInt 0))) (EBinOp "<" (EVar "arrived") (ELit (LInt 1000000))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child was not heard from")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "yieldSteps" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yieldSteps" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "yieldSteps") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTest false "continuous writable progress yields to cancellation" (EBlock (DoLet false false (PVar "opts") (ERecordCreate "SpawnOptions" ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "cat >/dev/null")))) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup"))))) (DoExpr (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 10000000))) (ELit (LString "x"))))) (DoLet false false (PVar "begun") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "cancelTask") (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldSteps") (ELit (LInt 30)))) (ELam (PWild) (EIf (EUnOp "!" (EVar "begun")) (EApp (EVar "CancelToken.cancel") (EVar "token")) (EApp (EVar "deferPure") (ELit LUnit)))))) (DoLet false false (PVar "writing") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "cancelTask"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "begun")) (EVar "True"))))) (ELam (PWild) (EApp (EApp (EVar "writeAll") (EVar "p")) (EVar "bytes")))))))))) (DoLet false false (PVar "written") (EApp (EVar "run") (EVar "writing"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (ELit (LString "Ok ()")) (ELit (LString "Some (Ok (Exited 0))")) (ELit (LString "Ok ()")))) (ETuple (EApp (EApp (EVar "map") (EVar "debug")) (EVar "written")) (EApp (EVar "debug") (EVar "closed")) (EApp (EVar "debug") (EVar "exited")) (EApp (EVar "debug") (EVar "disposed"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))))
(DTypeSig false "drainLaunch" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Bool")))))
(DFunDef false "drainLaunch" (PWild (PLit (LInt 0))) (EVar "False"))
(DFunDef false "drainLaunch" ((PVar "ticket") (PVar "n")) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchAborted")) () (EVar "True")) (arm (PCon "Ok" (PCon "LaunchFailed" PWild)) () (EVar "True")) (arm (PCon "Ok" (PCon "LaunchPending")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm PWild () (EVar "False"))))
(DTypeSig false "cleanupStart" (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p"))) (TyEffect ("Clock" (atom "Exec" (name "p"))) (Some "e") (TyCon "Bool"))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PVar "p"))) (EBlock (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" PWild)) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))))
(DFunDef false "cleanupStart" ((PCon "Err" (PCon "StartCleanupPending" PWild (PVar "ticket")))) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Err" (PCon "StartRejected" PWild))) (EVar "True"))
(DTest false "partial launch outcomes release their owners" (EBlock (DoLet false false (PVar "cleanedStarted") (EMatch (EApp (EVar "bounded") (EApp (EApp (EVar "start") (ELit (LString "/bin/true"))) (EVar "options"))) (arm (PCon "Some" (PVar "outcome")) () (EApp (EVar "cleanupStart") (EVar "outcome"))) (arm (PCon "None") () (EVar "False")))) (DoLet false false (PVar "rejected") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EVar "cleanupStart") (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EVar "ProcessBusy")) (EVar "ticket"))))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "refused") (EApp (EVar "cleanupStart") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "ProcessBusy"))))) (DoLet false false (PVar "abandoned") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EBlock (DoLet false false (PVar "ended") (EApp (EVar "bounded") (EApp (EApp (EVar "abandonLaunch") (ELit (LInt 0))) (EVar "ticket")))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EVar "debug")) (EVar "ended")) (EApp (EVar "debug") (EApp (EVar "abortStart") (EVar "ticket"))))))) (arm (PCon "Err" (PVar "e")) () (ETuple (EVar "None") (EApp (EVar "debug") (EVar "e")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EVar "True") (EVar "True") (EVar "True")) (ETuple (EApp (EVar "Some") (ELit (LString "()"))) (ELit (LString "Ok LaunchAborted"))))) (ETuple (EListLit (EVar "cleanedStarted") (EVar "rejected") (EVar "refused")) (EVar "abandoned"))))))
(DTest false "a backpressured worker does not prevent another worker or status progress" (EBlock (DoLet false false (PVar "stalled") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "echo") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "first") (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "stalled"))) (DoLet false false (PVar "second") (EApp (EApp (EVar "launch") (ELit (LString "/bin/cat"))) (EVar "echo"))) (DoLet false false (PVar "result") (EMatch (ETuple (EVar "first") (EVar "second")) (arm (PTuple (PCon "Ok" (PVar "a")) (PCon "Ok" (PVar "b"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "progress") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "status") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "offset") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "writing") (EApp (EApp (EApp (EApp (EVar "writeCounting") (EVar "a")) (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token")))) (EVar "offset")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x")))))) (DoLet false false (PVar "both") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "writing"))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "status")) (EVar "True")))))))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "writeAll") (EVar "b")) (EApp (EVar "encodeUtf8") (ELit (LString "ready"))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "read") (EVar "b")) (EVar "ChildStdout")) (ELit (LInt 100)))) (ELam ((PVar "received")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 100))))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "progress")) (EBinOp "&&" (EUnOp "!" (EVar "status")) (EMatch (ETuple (EVar "sent") (EVar "received")) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PVar "bytes"))) () (EBinOp "==" (EApp (EVar "decodeUtf8") (EVar "bytes")) (EApp (EVar "Some") (ELit (LString "ready"))))) (arm PWild () (EVar "False")))))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token"))))))))))))))))) (DoLet false false (PVar "finished") (EApp (EVar "bounded") (EVar "both"))) (DoLet false false (PVar "closedA") (EApp (EVar "closeStdin") (EVar "a"))) (DoLet false false (PVar "closedB") (EApp (EVar "closeStdin") (EVar "b"))) (DoLet false false (PVar "observed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "a")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "exitedA") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "a")))) (DoLet false false (PVar "exitedB") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "b")))) (DoLet false false (PVar "disposedA") (EApp (EVar "dispose") (EVar "a"))) (DoLet false false (PVar "disposedB") (EApp (EVar "dispose") (EVar "b"))) (DoExpr (EMatch (ETuple (EVar "finished") (EVar "observed") (EVar "exitedA") (EVar "exitedB") (EVar "disposedA") (EVar "disposedB") (EVar "closedA") (EVar "closedB")) (arm (PTuple (PCon "Some" PWild) (PCon "Some" (PCon "Ok" (PVar "count"))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EUnOp "!" (EVar "progress")) (EUnOp "!" (EVar "status"))) (EBinOp ">" (EUnOp "!" (EVar "offset")) (ELit (LInt 0)))) (EBinOp "<" (EUnOp "!" (EVar "offset")) (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EVar "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EUnOp "!" (EVar "offset"))))))) (arm PWild () (EVar "False")))))) (arm PWild () (EBlock (DoLet false false PWild (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EVar "p"))))) (EVar "first"))) (DoLet false false PWild (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EVar "p"))))) (EVar "second"))) (DoExpr (EVar "False")))))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "sleeper" (TyCon "SpawnOptions"))
(DFunDef false "sleeper" () (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "30")))))))
(DTypeSig false "deadlineIn" (TyFun (TyCon "Int") (TyEffect ("Clock") (Some "e") (TyCon "Deadline"))))
(DFunDef false "deadlineIn" ((PVar "ms")) (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EVar "ms")))))
(DTypeSig false "reapAfterStop" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")) (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Unit")))))
(DFunDef false "reapAfterStop" (PWild (PCon "Ok" (PCon "Stopped" PWild))) (ELit LUnit))
(DFunDef false "reapAfterStop" (PWild (PCon "Ok" (PCon "Killed" PWild))) (ELit LUnit))
(DFunDef false "reapAfterStop" ((PVar "p") PWild) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child may already be gone"))) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "Kill")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the wait only reaps; dispose reports whether the child ended"))) (EApp (EApp (EVar "optionOr") (EApp (EVar "Err") (EVar "ProcessBusy"))) (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p"))))))))
(DTypeSig false "stopAndDispose" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyFun (TyCon "Deadline") (TyEffect ("Clock" (atom "Exec" (name "p"))) (Some "e") (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")) (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit"))))))))
(DFunDef false "stopAndDispose" ((PVar "p") (PVar "graceMs") (PVar "deadline")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "Instant.now") (ELit LUnit))) (DoLet false false (PVar "stopped") (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (EVar "graceMs"))) (EVar "deadline")))) (DoLet false false (PVar "ms") (EApp (EVar "toMillis") (EApp (EVar "Instant.elapsed") (EVar "t0")))) (DoExpr (EApp (EApp (EVar "reapAfterStop") (EVar "p")) (EVar "stopped"))) (DoExpr (ETuple (EVar "stopped") (EVar "ms") (EApp (EVar "dispose") (EVar "p"))))))
(DTypeSig false "stopSleeper" (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Exec" "/bin/sleep")) None (TyApp (TyCon "Option") (TyCon "StopResult")))))
(DFunDef false "stopSleeper" ((PVar "graceMs")) (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sleep"))) (EVar "sleeper")) (arm (PCon "Ok" (PVar "p")) () (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (EVar "graceMs")) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (arm (PTuple (PCon "Ok" (PVar "result")) PWild (PCon "Ok" PWild)) () (EApp (EVar "Some") (EVar "result"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTest false "terminate on a disposed handle is ProcessClosed" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoLet false false (PVar "stopped") (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 100)))) (EApp (EVar "deadlineIn") (EVar "boundMs"))))) (DoExpr (EApp (EVar "expectTrue") (EMatch (ETuple (EVar "exited") (EVar "disposed") (EVar "stopped")) (arm (PTuple (PCon "Some" (PCon "Ok" PWild)) (PCon "Ok" PWild) (PCon "Err" (PCon "ProcessClosed"))) () (EVar "True")) (arm PWild () (EVar "False"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "a child that honours Terminate within grace is Stopped" (EApp (EVar "expectTrue") (EMatch (EApp (EVar "stopSleeper") (ELit (LInt 2000))) (arm (PCon "Some" (PCon "Stopped" (PCon "Signalled" PWild PWild))) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTest false "zero grace goes straight to Kill" (EApp (EVar "expectTrue") (EMatch (EApp (EVar "stopSleeper") (ELit (LInt 0))) (arm (PCon "Some" (PCon "Killed" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTypeSig false "stubborn" (TyCon "SpawnOptions"))
(DFunDef false "stubborn" () (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "trap '' TERM; echo ready; exec sleep 30")))) (fa "stdout" (EVar "Piped")) (fa "group" (EVar "OwnGroup")))))
(DTypeSig false "heardReady" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Bool"))))
(DFunDef false "heardReady" ((PVar "p")) (EMatch (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100)))) (arm (PCon "Some" (PCon "Ok" (PVar "bytes"))) () (EBinOp ">" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0)))) (arm PWild () (EVar "False"))))
(DTypeSig false "stopStubborn" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("Clock" (atom "Exec" "/bin/sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "StopResult") (TyCon "Int"))))))
(DFunDef false "stopStubborn" ((PTuple (PVar "deadlineMs") (PVar "graceMs"))) (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "stubborn")) (arm (PCon "Ok" (PVar "p")) () (EIf (EApp (EVar "heardReady") (EVar "p")) (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (EVar "graceMs")) (EApp (EVar "deadlineIn") (EVar "deadlineMs"))) (arm (PTuple (PCon "Ok" (PCon "KillTimedOut")) (PVar "ms") PWild) () (EApp (EVar "Ok") (ETuple (EVar "KillTimedOut") (EVar "ms")))) (arm (PTuple (PCon "Ok" (PVar "result")) (PVar "ms") (PCon "Ok" PWild)) () (EApp (EVar "Ok") (ETuple (EVar "result") (EVar "ms")))) (arm (PTuple (PCon "Ok" (PVar "result")) (PVar "ms") (PCon "Err" PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "showResult") (EVar "result")))) (ELit (LString " after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString " ms, then dispose failed"))))) (arm (PTuple (PCon "Err" PWild) PWild PWild) () (EApp (EVar "Err") (ELit (LString "the stop answered an error"))))) (EBlock (DoExpr (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (ELit (LInt 0))) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (arm (PTuple PWild PWild (PVar "disposed")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is being abandoned"))) (EVar "disposed"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the child never reported ready within ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "boundMs")))) (ELit (LString " ms")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the child did not start: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))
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
(DFunDef false "drainShell" ((PVar "script") (PVar "limit") (PVar "ms") (PVar "prepare")) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (EVar "script"))) (fa "stdout" (EVar "Piped"))))) (DoExpr (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "drained") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "prepare") (EVar "token")))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (EVar "ms"))) (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "limit")))))))))))) (DoLet false false (PVar "later") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 2000)))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is killed only to clean up"))) (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "later"))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (EVar "drained") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "cancelled")))) (arm (PCon "Some" (PCon "None")) () (EApp (EVar "Err") (ELit (LString "timed out")))) (arm (PCon "Some" (PCon "Some" (PVar "answer"))) () (EApp (EApp (EVar "mapErr") (EVar "debug")) (EVar "answer"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the child did not start: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))))
(DTypeSig false "cancelledLaunch" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("Clock" "Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "cancelledLaunch" ((PVar "dir") (PVar "turns")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "opts") (EApp (EVar "markerOptions") (EApp (EApp (EVar "markerOf") (EVar "dir")) (EVar "turns")))) (DoLet false false (PVar "outcome") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldSteps") (EVar "turns"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts"))))))))) (DoExpr (EMatch (EVar "outcome") (arm (PCon "None") () (EApp (EVar "Ok") (ELit (LString "cancelled")))) (arm (PCon "Some" (PCon "Ok" (PVar "p"))) () (EMatch (ETuple (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "deadline"))) (EApp (EVar "dispose") (EVar "p"))) (arm (PTuple (PCon "Ok" (PCon "Killed" PWild)) (PCon "Ok" PWild)) () (EApp (EVar "Ok") (ELit (LString "started, and stopped by its owner")))) (arm (PTuple (PVar "stopped") (PVar "disposed")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "started, then ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "stopped")))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "disposed")))) (ELit (LString ""))))))) (arm (PCon "Some" (PCon "Err" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "failed: ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString "")))))))))
(DTypeSig false "markerOf" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "markerOf" ((PVar "dir") (PVar "turns")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/ran-"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "turns")))) (ELit (LString ""))))
(DTypeSig false "launchesCutAt" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "String") (TyEffect ("Clock" "Exec" "FileRead") None (TyTuple (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "launchesCutAt" ((PVar "cuts") (PVar "dir")) (EBlock (DoLet false false (PVar "ended") (EApp (EApp (EVar "map") (EApp (EVar "cancelledLaunch") (EVar "dir"))) (EVar "cuts"))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 700)))))) (DoExpr (ETuple (EApp (EApp (EVar "filter") (EVar "isErr")) (EVar "ended")) (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EApp (EVar "map") (EApp (EVar "markerOf") (EVar "dir"))) (EVar "cuts")))))))
(DTest false "a launch whose task is cancelled leaves no child running, whenever the cancellation arrives" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EListLit) (EListLit)))) (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-cancel"))) (EApp (EVar "launchesCutAt") (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))))
(DTypeSig false "stopWhileCancelled" (TyFun (TyCon "Unit") (TyEffect ("Clock" (atom "Exec" "/bin/sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "stopWhileCancelled" (PWild) (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "stubborn")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "ready") (EApp (EVar "heardReady") (EVar "p"))) (DoLet false false (PVar "stopped") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 50)))) (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 300)))) (EApp (EVar "deadlineIn") (EVar "boundMs")))))) (DoExpr (EApp (EApp (EVar "reapAfterStop") (EVar "p")) (EApp (EApp (EVar "optionOr") (EApp (EVar "Ok") (EVar "KillTimedOut"))) (EVar "stopped")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (ETuple (EVar "ready") (EVar "stopped")) (arm (PTuple (PCon "True") (PCon "Some" (PCon "Ok" (PCon "Killed" PWild)))) () (EApp (EVar "Ok") (ELit (LString "killed")))) (arm (PTuple (PCon "True") (PCon "None")) () (EApp (EVar "Err") (ELit (LString "the stop was cancelled, and the child left running")))) (arm (PTuple (PCon "True") (PCon "Some" (PVar "other"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the stop answered ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString ""))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child never reported ready")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the child did not start: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))
(DTest false "a stop goes on to the kill though the task that asked for it is cancelled meanwhile" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "killed")))) (EApp (EVar "stopWhileCancelled") (ELit LUnit))))
(DTest false "a launch into a missing directory names it" (EMatch (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-gone"))) (ELam ((PVar "dir")) (EApp (EVar "workDirAt") (EVar "dir")))) (arm (PCon "Ok" (PCon "Ok" (PVar "gone"))) () (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "workDir" (EVar "gone"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "could not start the program: entering its working directory failed: ")) (EApp (EVar "$core.display") (EApp (EVar "workDirPath") (EVar "gone")))) (ELit (LString ": no such file or directory")))) (EMatch (EApp (EVar "bounded") (EApp (EApp (EVar "start") (ELit (LString "/bin/true"))) (EVar "opts"))) (arm (PCon "Some" (PCon "Err" (PVar "e"))) () (EApp (EVar "display") (EVar "e"))) (arm PWild () (ELit (LString "the launch did not fail")))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "no removed directory: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))
(DTest false "a launch carries many arguments, many variables and a long argument" (EBlock (DoLet false false (PVar "script") (ELit (LString "[ $# -eq 301 ] && [ ${#1} -eq 100000 ] && [ \"$V299\" = y ]"))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EBinOp "++" (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "x")))) (EApp (EApp (EVar "replicate") (ELit (LInt 300))) (ELit (LString "a"))))) (fa "environment" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "V")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))) (ELit (LString "y"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) false)))))) (DoLet false false (PVar "result") (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EMatch (EApp (EVar "dispose") (EVar "p")) (arm (PCon "Ok" PWild) () (EApp (EVar "debug") (EVar "exited"))) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "dispose failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "e")))) (ELit (LString "")))))))) (arm (PCon "Err" (PVar "why")) () (EVar "why")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (Ok (Exited 0))"))) (EVar "result")))))
(DTypeSig false "drainedText" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DrainResult")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "drainedText" ((PVar "r")) (ELetGroup ((lgb "text" (clause ((PVar "b")) (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "identity")) (EApp (EVar "decodeUtf8") (EVar "b")))))) (EMatch (EVar "r") (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "Drained ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainLimited" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainLimited ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))))))
(DTest false "a drain reads a stream to its end" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "Drained hello world")))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello; printf ' world'"))) (EVar "None")) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))))
(DTest false "a drain keeps exactly the limit, and says so only when the child wrote more" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (ELit (LString "Drained hello"))) (EApp (EVar "Ok") (ELit (LString "DrainLimited hello"))) (EApp (EVar "Ok") (ELit (LString "DrainLimited "))) (EApp (EVar "Ok") (ELit (LString "Drained "))))) (EListLit (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello"))) (EApp (EVar "Some") (ELit (LInt 5)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello; printf ' world'"))) (EApp (EVar "Some") (ELit (LInt 5)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello"))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "true"))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))))))
(DTest false "a drain of more than one read's worth answers every byte" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 200005)))) (EMatch (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "head -c 200005 /dev/zero"))) (EVar "None")) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EVar "Ok") (EApp (EVar "B.length") (EVar "b")))) (arm (PVar "other") () (EApp (EVar "Err") (EApp (EVar "debug") (EVar "other")))))))
(DTest false "a drain cut by its time limit or its token answers nothing" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (ELit (LString "timed out"))) (EApp (EVar "Err") (ELit (LString "cancelled"))))) (EListLit (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf ab; exec sleep 5"))) (EVar "None")) (ELit (LInt 300))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf ab; exec sleep 5"))) (EVar "None")) (ELit (LInt 5000))) (ELam ((PVar "token")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 200))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token"))))))))))
(DTest false "bounding the wait and stopping the child lets a drain answer what it wrote" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "printf ab; exec sleep 5")))) (fa "stdout" (EVar "Piped"))))) (DoExpr (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "both") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (ELam ((PVar "out")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 300)))) (EApp (EVar "wait") (EVar "p")))) (ELam ((PVar "ended")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EVar "boundMs")))) (ELam ((PVar "limit")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "limit"))) (ELam ((PVar "stopped")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "out"))) (ELam ((PVar "got")) (EApp (EVar "deferPure") (ETuple (EVar "ended") (EVar "stopped") (EVar "got")))))))))))))))) (DoLet false false (PVar "answer") (EApp (EVar "bounded") (EVar "both"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Some" (PTuple (PVar "ended") (PVar "stopped") (PVar "got"))) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (ELit (LString "Ok (Killed (Signalled 9 False))")) (EApp (EVar "Ok") (ELit (LString "Drained ab"))))) (ETuple (EApp (EApp (EVar "map") (EVar "debug")) (EVar "ended")) (EApp (EVar "debug") (EVar "stopped")) (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EVar "debug")) (EVar "got")))))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "the drain did not answer")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))))
(DTest false "draining both streams in tasks of their own collects a child that fills both" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "head -c 200000 /dev/zero; head -c 150000 /dev/zero >&2")))) (fa "stdout" (EVar "Piped")) (fa "stderr" (EVar "Piped"))))) (DoLet false false (PVar "collected") (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "both") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (ELam ((PVar "outTask")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStderr")) (EVar "None")))) (ELam ((PVar "errTask")) (EApp (EApp (EVar "deferThen") (EApp (EVar "wait") (EVar "p"))) (ELam ((PVar "ended")) (EApp (EApp (EVar "deferThen") (EApp (EVar "await") (EVar "outTask"))) (ELam ((PVar "out")) (EApp (EApp (EVar "deferThen") (EApp (EVar "await") (EVar "errTask"))) (ELam ((PVar "err")) (EApp (EVar "deferPure") (ETuple (EVar "ended") (EVar "out") (EVar "err")))))))))))))))) (DoLet false false (PVar "answer") (EApp (EVar "Async.run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 10000)))) (EVar "both")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Some" (PTuple (PCon "Ok" (PCon "Exited" (PLit (LInt 0)))) (PCon "Ok" (PCon "Drained" (PVar "out"))) (PCon "Ok" (PCon "Drained" (PVar "err"))))) () (EApp (EVar "Ok") (ETuple (EApp (EVar "B.length") (EVar "out")) (EApp (EVar "B.length") (EVar "err"))))) (arm (PVar "other") () (EApp (EVar "Err") (EApp (EVar "debug") (EVar "other")))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LInt 200000)) (ELit (LInt 150000))))) (EVar "collected")))))
(DTest false "a read begun by a cancelled task takes nothing of the output already waiting" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "printf waiting"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100)))))) (DoLet false false (PVar "kept") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "Some (Ok (Exited 0))")) (EVar "None") (EApp (EVar "Some") (ELit (LString "Ok waiting"))))) (ETuple (EApp (EVar "debug") (EVar "exited")) (EApp (EApp (EVar "map") (EVar "debug")) (EVar "cut")) (EApp (EApp (EVar "map") (EVar "readText")) (EVar "kept"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "a write begun by a cancelled task sends nothing though the pipe has room" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "write") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "lost"))))))) (DoLet false false (PVar "cutAll") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "lost"))))))) (DoLet false false (PVar "cutEmpty") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "write") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString ""))))))) (DoLet false false (PVar "nothing") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString ""))))))) (DoLet false false (PVar "sent") (EApp (EVar "bounded") (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "kept")))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "None") (EVar "None") (EVar "None")) (ELit (LString "Some (Ok ())")) (ELit (LString "Ok ()")) (EApp (EVar "Some") (EApp (EVar "Ok") (ELit (LString "Drained kept")))) (ELit (LString "Some (Ok (Exited 0))")))) (ETuple (ETuple (EApp (EApp (EVar "map") (EVar "debug")) (EVar "cut")) (EApp (EApp (EVar "map") (EVar "debug")) (EVar "cutAll")) (EApp (EApp (EVar "map") (EVar "debug")) (EVar "cutEmpty")) (EApp (EApp (EVar "map") (EVar "debug")) (EVar "nothing"))) (EApp (EVar "debug") (EVar "sent")) (EApp (EVar "debug") (EVar "closed")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EVar "debug")) (EVar "r"))))) (EVar "echoed")) (EApp (EVar "debug") (EVar "exited"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "a write cut while it waits has written nothing" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.6; cat"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "sent") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "filler") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoExpr (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "writeCounting") (EVar "p")) (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 50))))) (EVar "sent")) (EVar "filler")))) (DoLet false false (PVar "mark") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 50)))) (EApp (EApp (EVar "write") (EVar "p")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 8192))) (ELit (LString "M")))))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (EVar "echoed") (arm (PCon "Some" (PCon "Ok" (PCon "Drained" (PVar "b")))) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "True") (EApp (EVar "Some") (EApp (EApp (EVar "repeat") (EUnOp "!" (EVar "sent"))) (ELit (LString "x")))) (ELit (LString "Ok ()")) (ELit (LString "Some (Ok (Exited 0))")))) (ETuple (EApp (EApp (EVar "map") (EVar "debug")) (EVar "mark")) (EBinOp "&&" (EBinOp ">" (EUnOp "!" (EVar "sent")) (ELit (LInt 0))) (EBinOp "<" (EUnOp "!" (EVar "sent")) (ELit (LInt 1000000)))) (EApp (EVar "decodeUtf8") (EVar "b")) (EApp (EVar "debug") (EVar "closed")) (EApp (EVar "debug") (EVar "exited"))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child's echo did not end")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "cutWrite" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "cutWrite" ((PVar "owner") (PVar "p") (PTuple (PVar "cut") (PVar "begin"))) (ELet false (PVar "tag") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "cut")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "begin")))) (ELit (LString "]"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "begin"))) (ELam (PWild) (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (EVar "tag"))))))) (ELam ((PVar "answer")) (EApp (EVar "deferPure") (EMatch (EVar "answer") (arm (PCon "Some" (PCon "Ok" PWild)) () (EApp (EVar "Some") (EVar "tag"))) (arm PWild () (EVar "None"))))))))))))
(DTypeSig false "cutWrites" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "cutWrites" ((PVar "owner") (PVar "p") (PVar "turns")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EApp (EVar "deferPure") (EVar "seen"))) (clause ((PCons (PVar "at") (PVar "rest")) (PVar "seen")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "cutWrite") (EVar "owner")) (EVar "p")) (EVar "at"))) (ELam ((PVar "tag")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "tag") (EVar "seen")))))))) (EApp (EApp (EVar "go") (EVar "turns")) (EListLit))))
(DTest false "a pipe write cut at any turn has reached the child exactly when it answered that it finished" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "turns") (EApp (EApp (EVar "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EVar "map") (ELam ((PVar "begin")) (ETuple (EVar "cut") (EVar "begin")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 12)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 12)) true))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EVar "cutWrites") (EVar "owner")) (EVar "p")) (EVar "turns")))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EApp (EVar "Ok") (EBinOp "++" (ELit (LString "Drained ")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "tag")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "tag")) (EVar "acc")))) (ELit (LString ""))) (EVar "seen"))))) (EVar "True") (EVar "True") (ELit (LString "Ok ()")) (ELit (LString "Some (Ok (Exited 0))")))) (ETuple (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EVar "debug")) (EVar "r"))))) (EVar "echoed")) (EApp (EApp (EVar "any") (EVar "isSome")) (EVar "seen")) (EApp (EApp (EVar "any") (EVar "isNone")) (EVar "seen")) (EApp (EVar "debug") (EVar "closed")) (EApp (EVar "debug") (EVar "exited"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "holdSince" (TyFun (TyCon "Instant") (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyCon "Unit")))))
(DFunDef false "holdSince" ((PVar "t0") (PVar "ms")) (ELetGroup ((lgb "go" (clause (PWild) (EIf (EBinOp ">=" (EApp (EVar "toMillis") (EApp (EVar "Instant.elapsed") (EVar "t0"))) (EVar "ms")) (ELit LUnit) (EApp (EVar "go") (ELit LUnit)))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "held" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyEffect ("Clock") None (TyCon "Bool"))))
(DFunDef false "held" ((PVar "done")) (EBlock (DoExpr (EApp (EApp (EVar "holdSince") (EApp (EVar "Instant.now") (ELit LUnit))) (ELit (LInt 3)))) (DoExpr (EUnOp "!" (EVar "done")))))
(DTypeSig false "pacer" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "pacer" ((PVar "done")) (ELetGroup ((lgb "go" (clause () (EAnnot (ELam ((PVar "left")) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "held") (EVar "done"))))) (ELam ((PVar "over")) (EIf (EBinOp "||" (EVar "over") (EBinOp "<=" (EVar "left") (ELit (LInt 0)))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))))))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))))) (EApp (EVar "go") (ELit (LInt 200)))))
(DTypeSig false "spinning" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "spinning" ((PVar "rounds")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spinning") (EBinOp "-" (EVar "rounds") (ELit (LInt 1))))))))
(DTypeSig false "tokenWrite" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "tokenWrite" ((PVar "owner") (PVar "p") (PVar "message") (PTuple (PVar "cut") (PVar "begin") (PVar "launched"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EVar "None"))))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "launched"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "spinning") (ELit (LInt 400)))) (EApp (EVar "CancelToken.cancel") (EVar "token"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (EVar "begin"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (EVar "message"))))) (ELam ((PVar "answer")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "got")) (EApp (EVar "Some") (EApp (EVar "debug") (EVar "answer")))))))))))))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EUnOp "!" (EVar "got")))))))))))))))
(DTypeSig false "tokenWrites" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "tokenWrites" ((PVar "owner") (PVar "p") (PVar "tagged") (PVar "turns")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EApp (EVar "deferPure") (EVar "seen"))) (clause ((PCons (PVar "at") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "message") (EIf (EVar "tagged") (EApp (EVar "debug") (EVar "at")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "tokenWrite") (EVar "owner")) (EVar "p")) (EVar "message")) (EVar "at"))) (ELam ((PVar "answer")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (ETuple (EVar "message") (EVar "answer")) (EVar "seen")))))))))) (EApp (EApp (EVar "go") (EVar "turns")) (EListLit))))
(DTest false "a pipe write cancelled with the task that cancels its token does not answer that it was cut" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "turns") (EApp (EApp (EVar "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "begin")) (EApp (EApp (EVar "map") (ELam ((PVar "launched")) (ETuple (EVar "cut") (EVar "begin") (EVar "launched")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 20)) true))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EApp (EVar "tokenWrites") (EVar "owner")) (EVar "p")) (EVar "True")) (EVar "turns")))))) (DoLet false false (PVar "empty") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EApp (EVar "tokenWrites") (EVar "owner")) (EVar "p")) (EVar "False")) (EVar "turns")))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoLet false false (PVar "answers") (EApp (EApp (EVar "filterMap") (EVar "snd")) (EBinOp "++" (EVar "seen") (EVar "empty")))) (DoLet false false (PVar "sent") (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "answer"))) (EApp (EVar "isSome") (EVar "answer")))) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EApp (EVar "Some") (EApp (EVar "Ok") (EBinOp "++" (ELit (LString "Drained ")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "message") PWild)) (EBinOp "++" (EVar "message") (EVar "acc")))) (ELit (LString ""))) (EVar "sent"))))) (ETuple (EVar "True") (EVar "True") (EVar "True")) (ELit (LString "Ok ()")) (ELit (LString "Some (Ok (Exited 0))")))) (ETuple (EApp (EApp (EVar "take") (ELit (LInt 3))) (EApp (EApp (EVar "filter") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "Some (Ok "))) (EVar "a"))))) (EVar "answers"))) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EVar "debug")) (EVar "r"))))) (EVar "echoed")) (ETuple (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "sent"))) (EBinOp "<" (EApp (EVar "length") (EVar "sent")) (EApp (EVar "length") (EVar "seen"))) (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "answer"))) (EApp (EVar "isSome") (EVar "answer")))) (EVar "empty"))) (EApp (EVar "debug") (EVar "closed")) (EApp (EVar "debug") (EVar "exited"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "pacedWriteCut" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Bool"))))
(DFunDef false "pacedWriteCut" ((PVar "p")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "x")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EVar "False"))))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "pacer") (EVar "done")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 4194304))) (ELit (LString "x"))))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "done")) (EVar "True"))))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "isSome") (EVar "answer"))))))))))))))))))))
(DTest false "a pipe write sends no further chunk once its task is cancelled, though the pipe takes every chunk at once" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "wc -c"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "answered") (EApp (EVar "bounded") (EApp (EVar "pacedWriteCut") (EVar "p")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "counted") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoLet false false (PVar "arrived") (EMatch (EVar "counted") (arm (PCon "Some" (PCon "Ok" (PCon "Drained" (PVar "b")))) () (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "andThen") (EApp (EVar "decodeUtf8") (EVar "b"))) (ELam ((PVar "s")) (EApp (EVar "Int.parse") (EApp (EVar "trim") (EVar "s"))))))) (arm PWild () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EVar "False")) (EListLit) (ELit (LString "Ok ()")) (ELit (LString "Some (Ok (Exited 0))")))) (ETuple (EVar "answered") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 1048576))) (EBinOp ">" (EVar "n") (ELit (LInt 2097152)))))) (EListLit (EVar "arrived"))) (EApp (EVar "debug") (EVar "closed")) (EApp (EVar "debug") (EVar "exited"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "a wait begun by a cancelled task does not collect a child that has exited" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "exit 3"))))))) (DoExpr (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "watched") (EApp (EVar "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoExpr (EApp (EVar "run") (EApp (EVar "awaitAny") (EApp (EVar "exitWaits") (EVar "p"))))) (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EVar "wait") (EVar "p"))))) (DoLet false false (PVar "uncollected") (EApp (EVar "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EVar "None") (ELit (LInt 1)) (ELit (LString "Some (Ok (Exited 3))")))) (ETuple (EVar "watched") (EApp (EApp (EVar "map") (EVar "debug")) (EVar "cut")) (EVar "uncollected") (EApp (EVar "debug") (EVar "exited"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))))
(DTypeSig false "startCancelled" (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/sh")) None)) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyAuth "/bin/sh")))) (TyApp (TyCon "Process") (TyAuth "/bin/sh")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/sh")) None)) (TyCon "Bool"))) (TyEffect ("Clock" (atom "Exec" "/bin/sh") "FileRead") None (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "startCancelled" ((PVar "marker") (PVar "bound")) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString ": > \"$1\"")) (ELit (LString "sh")) (EVar "marker")))))) (DoLet false false (PVar "answered") (EApp (EVar "run") (EApp (EVar "bound") (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts"))))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 300)))))) (DoExpr (ETuple (EVar "answered") (EApp (EVar "fileExists") (EVar "marker"))))))
(DTest false "a start begun by a cancelled task answers nothing and starts no child" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ETuple (EVar "False") (EVar "False")) (ETuple (EVar "False") (EVar "False"))))) (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-before"))) (ELam ((PVar "dir")) (EListLit (EApp (EApp (EVar "startCancelled") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/expired")))) (ELam ((PVar "op")) (EApp (EApp (EVar "deferMap") (EVar "isSome")) (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "op")))))) (EApp (EApp (EVar "startCancelled") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/live")))) (ELam ((PVar "op")) (EApp (EApp (EVar "deferMap") (EVar "isSome")) (EApp (EVar "cancelledBefore") (EVar "op"))))))))))
(DTypeSig false "childless" (TyFun (TyCon "Unit") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "childless" ((PLit LUnit)) (EMatch (EApp (EVar "listDir") (ELit (LString "/proc/self/task"))) (arm (PCon "Ok" (PVar "tasks")) () (EApp (EVar "Some") (EApp (EApp (EVar "all") (EVar "taskChildless")) (EVar "tasks")))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTypeSig false "taskChildless" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Bool"))))
(DFunDef false "taskChildless" ((PVar "task")) (EMatch (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "/proc/self/task/")) (EApp (EVar "$core.display") (EVar "task"))) (ELit (LString "/children")))) (arm (PCon "Ok" (PVar "pids")) () (EBinOp "==" (EApp (EVar "trim") (EVar "pids")) (ELit (LString "")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "stopStarted" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e2"))) (TyCon "Unit"))))
(DFunDef false "stopStarted" ((PCon "Err" PWild)) (EApp (EVar "deferPure") (ELit LUnit)))
(DFunDef false "stopStarted" ((PCon "Ok" (PVar "p"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EVar "boundMs")))) (ELam ((PVar "limit")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "limit"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "bestEffort") (ELit (LString "the child has been stopped"))) (EApp (EVar "dispose") (EVar "p"))))))))))
(DTypeSig false "racedStart" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/sleep")) None)) (TyCon "Bool"))))
(DFunDef false "racedStart" ((PVar "cut")) (EApp (EApp (EVar "deferMap") (EVar "isSome")) (EApp (EVar "race") (EListLit (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "sleep") (EApp (EVar "micros") (EVar "cut")))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "start") (ELit (LString "/bin/sleep"))) (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "0.1")))))))) (EVar "stopStarted")) (ELam ((PVar "started")) (EMatch (EVar "started") (arm (PCon "Ok" (PVar "p")) () (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "wait") (EVar "p")))) (arm (PCon "Err" PWild) () (EApp (EVar "deferPure") (ELit LUnit))))))))))
(DTest false "a child started under bracket in a task of a race is stopped when the race drops the task" (EBlock (DoLet false false (PVar "races") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EVar "run") (EApp (EVar "racedStart") (EBinOp "*" (EVar "i") (ELit (LInt 50))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 59)) true))) (DoExpr (EMatch (EApp (EVar "childless") (ELit LUnit)) (arm (PCon "Some" (PVar "none")) () (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 60)) (EVar "True"))) (ETuple (EApp (EVar "length") (EVar "races")) (EVar "none")))) (arm (PCon "None") () (EApp (EVar "expectTrue") (EVar "True")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "run" false) (mem "sleep" false) (mem "liftIO" false) (mem "yield" false) (mem "concurrent" false) (mem "await" false) (mem "until" false) (mem "timeout" false) (mem "waitEvent" false) (mem "newEvent" false) (mem "setEventInPlace" false) (mem "awaitAny" false) (mem "finally" false) (mem "bracket" false) (mem "race" false))))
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
(DUse false (UseGroup ("process_async") ((mem "start" false) (mem "wait" false) (mem "read" false) (mem "write" false) (mem "writeAll" false) (mem "drain" false) (mem "terminateUntil" false) (mem "StopResult" true) (mem "exitWaits" false) (mem "abandonLaunch" false) (mem "DrainResult" true))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false) (mem "decodeUtf8" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "repeat" false) (mem "startsWith" false) (mem "trim" false))))
(DUse false (UseGroup ("fs") ((mem "listDir" false) (mem "withTempDir" false))))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DUse false (UseGroup ("time" "duration") ((mem "micros" false) (mem "millis" false) (mem "toMillis" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectTrue" false) (mem "fail" false) (mem "labelFail" false))))
(DTypeSig false "options" (TyCon "SpawnOptions"))
(DFunDef false "options" () (ERecordCreate "SpawnOptions" ((fa "arguments" (EListLit)) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "stdin" (EVar "Null")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup")))))
(DTypeSig false "pipedOptions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "SpawnOptions")))
(DFunDef false "pipedOptions" ((PVar "args")) (ERecordUpdate (EVar "options") ((fa "arguments" (EVar "args")) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Piped")))))
(DTypeSig false "boundMs" (TyCon "Int"))
(DFunDef false "boundMs" () (ELit (LInt 5000)))
(DTypeSig false "bounded" (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyVar "a")) (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "bounded" ((PVar "operation")) (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (EVar "boundMs"))) (EVar "operation"))))
(DTypeSig false "launch" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyEffect ("Clock" (atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Process") (TyVar "program")))))))
(DFunDef false "launch" ((PVar "program") (PVar "opts")) (EMatch (EApp (EVar "bounded") (EApp (EApp (EVar "start") (EVar "program")) (EVar "opts"))) (arm (PCon "Some" (PCon "Ok" (PVar "p"))) () (EApp (EVar "Ok") (EVar "p"))) (arm (PCon "Some" (PCon "Err" (PVar "e"))) () (EApp (EVar "Err") (EApp (EMethodRef "display") (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the start passed its bound"))))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EMethodRef "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTest false "how a drain and a stop ended can be compared and printed" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (ELit (LString "Stopped (Exited 3)")) (ELit (LString "Killed (Signalled 9 False)")) (ELit (LString "KillTimedOut"))))) (ETuple (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "Drained") (EApp (EVar "encodeUtf8") (ELit (LString "a")))) (EApp (EVar "Drained") (EApp (EVar "encodeUtf8") (ELit (LString "a"))))) (EBinOp "/=" (EApp (EVar "Drained") (EApp (EVar "encodeUtf8") (ELit (LString "a")))) (EApp (EVar "DrainLimited") (EApp (EVar "encodeUtf8") (ELit (LString "a")))))) (EBinOp "/=" (EApp (EVar "Stopped") (EApp (EVar "Exited") (ELit (LInt 0)))) (EVar "KillTimedOut"))) (EListLit (EApp (EMethodRef "debug") (EApp (EVar "Stopped") (EApp (EVar "Exited") (ELit (LInt 3))))) (EApp (EMethodRef "debug") (EApp (EVar "Killed") (EApp (EApp (EVar "Signalled") (ELit (LInt 9))) (EVar "False")))) (EApp (EMethodRef "debug") (EVar "KillTimedOut"))))))
(DTest false "cancel tokens retain cancellation" (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "before") (EApp (EVar "CancelToken.isCancelledNow") (EVar "token"))) (DoExpr (EApp (EVar "run") (EApp (EVar "CancelToken.cancel") (EVar "token")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True"))) (ETuple (EVar "before") (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")))))))
(DTest false "deadline wait remains absolute after delayed scheduling" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5)))))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "Deadline.expiredNow") (EVar "deadline"))))))
(DTypeSig false "markerOptions" (TyFun (TyCon "String") (TyCon "SpawnOptions")))
(DFunDef false "markerOptions" ((PVar "marker")) (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; : > \"$1\"")) (ELit (LString "sh")) (EVar "marker"))))))
(DTypeSig false "startUnder" (TyFun (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/sh")) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyAuth "/bin/sh")))) (TyApp (TyCon "Process") (TyAuth "/bin/sh")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/sh")) (Some "e"))) (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("Clock" (atom "Exec" "/bin/sh") "FileRead") (Some "e") (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "startUnder" ((PVar "bound") (PVar "marker")) (EBlock (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "bound") (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EApp (EVar "markerOptions") (EVar "marker")))))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 700)))))) (DoExpr (ETuple (EVar "cut") (EApp (EVar "fileExists") (EVar "marker"))))))
(DTest false "a start cut by an expired time limit leaves no child running" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "True") (EVar "False")))) (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-expired"))) (ELam ((PVar "dir")) (EApp (EApp (EVar "startUnder") (ELam ((PVar "op")) (EApp (EApp (EMethodRef "deferMap") (EVar "isNone")) (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "op"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/ran"))))))))
(DTest false "a start under a cancelled token and a passed deadline answers for the outer limit and leaves no child" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt -1)))))) (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoExpr (EApp (EVar "run") (EApp (EVar "CancelToken.cancel") (EVar "token")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "True") (EVar "False")))) (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-both"))) (ELam ((PVar "dir")) (EApp (EApp (EVar "startUnder") (ELam ((PVar "op")) (EApp (EApp (EMethodRef "deferMap") (EVar "isNone")) (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EVar "until") (EApp (EVar "Deadline.wait") (EVar "deadline"))) (EVar "op")))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/ran"))))))))))
(DTest false "launch transfers an owner and observes direct child exit" (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "startAndWait" (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/true")) (Some "e"))) (TyCon "Bool"))))
(DFunDef false "startAndWait" ((PVar "deadline")) (EApp (EApp (EMethodRef "deferMap") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "Some") (EVar "True"))))) (EApp (EApp (EVar "until") (EApp (EVar "Deadline.wait") (EVar "deadline"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "start") (ELit (LString "/bin/true"))) (EVar "options"))) (ELam ((PVar "outcome")) (EMatch (EVar "outcome") (arm (PCon "Ok" (PVar "p")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "wait") (EVar "p"))) (ELam ((PVar "exited")) (EApp (EVar "liftIO") (ELam (PWild) (EMatch (ETuple (EVar "exited") (EApp (EVar "dispose") (EVar "p"))) (arm (PTuple (PCon "Ok" (PCon "Exited" (PLit (LInt 0)))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))) (arm PWild () (EApp (EMethodRef "deferPure") (EVar "False")))))))))
(DTest false "more tasks than the launch queue holds all start their program" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 20000)))))) (DoLet false false (PVar "ran") (EApp (EVar "run") (EApp (EVar "concurrent") (EApp (EApp (EVar "replicate") (ELit (LInt 24))) (EApp (EVar "startAndWait") (EVar "deadline")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 24))) (EApp (EApp (EDictApp "count") (EVar "identity")) (EVar "ran"))))))
(DTest false "a wait watches the child's exit while it runs, and nothing of a collected child" (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "read line"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "running") (EApp (EMethodRef "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "collected") (EApp (EMethodRef "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "running") (EVar "closed") (EVar "exited") (EVar "collected") (EVar "disposed")) (arm (PTuple (PLit (LInt 1)) (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PCon "Exited" PWild))) (PLit (LInt 0)) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "a cut wait leaves the child running" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sleep"))) (EVar "sleeper")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 50)))) (EApp (EVar "wait") (EVar "p"))))) (DoLet false false (PVar "watched") (EApp (EMethodRef "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (ELit (LInt 0))) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (arm (PTuple (PVar "stopped") PWild (PVar "disposed")) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (ELit (LInt 1)) (ELit (LString "Ok (Killed (Signalled 9 False))")) (ELit (LString "Ok ()")))) (ETuple (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "cut")) (EVar "watched") (EApp (EMethodRef "debug") (EVar "stopped")) (EApp (EMethodRef "debug") (EVar "disposed"))))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "writes and reads child pipes with exact bytes" (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "empty") (EApp (EVar "bounded") (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "")))))) (DoLet false false (PVar "written") (EApp (EVar "bounded") (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "hello")))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "got") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "ended") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EMethodRef "empty") (EVar "written") (EVar "closed") (EVar "got") (EVar "ended") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Some" (PCon "Ok" PWild)) (PCon "Some" (PCon "Ok" PWild)) (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PVar "bytes"))) (PCon "Some" (PCon "Ok" (PVar "end"))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "decodeUtf8") (EVar "bytes")) (EApp (EVar "Some") (ELit (LString "hello")))) (EBinOp "==" (EApp (EVar "B.length") (EVar "end")) (ELit (LInt 0))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "one write answers the count of the one chunk it wrote" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "small") (EApp (EVar "bounded") (EApp (EApp (EVar "write") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "hello")))))) (DoLet false false (PVar "large") (EApp (EVar "bounded") (EApp (EApp (EVar "write") (EVar "p")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "counted") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "small") (EVar "large") (EVar "closed") (EVar "counted") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Some" (PCon "Ok" (PLit (LInt 5)))) (PCon "Some" (PCon "Ok" (PVar "n"))) (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PCon "Drained" (PVar "b")))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EApp (EVar "Some") (EApp (EVar "intToString") (EBinOp "+" (ELit (LInt 5)) (EVar "n")))))) (ETuple (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 1000000)))) (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EVar "b")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the writes did not answer their counts")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "writeCounting" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int"))))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Unit")))))))
(DFunDef false "writeCounting" ((PVar "p") (PVar "region") (PVar "sent") (PVar "bytes")) (EIf (EBinOp ">=" (EUnOp "!" (EVar "sent")) (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "region") (EApp (EApp (EVar "write") (EVar "p")) (EApp (EApp (EVar "B.take") (ELit (LInt 65536))) (EApp (EApp (EVar "B.drop") (EUnOp "!" (EVar "sent"))) (EVar "bytes")))))) (ELam ((PVar "wrote")) (EMatch (EVar "wrote") (arm (PCon "Some" (PCon "Ok" (PVar "n"))) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "sent")) (EBinOp "+" (EUnOp "!" (EVar "sent")) (EVar "n")))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "writeCounting") (EVar "p")) (EVar "region")) (EVar "sent")) (EVar "bytes"))))) (arm PWild () (EApp (EMethodRef "deferPure") (ELit LUnit))))))))
(DTest false "writeAll cut by a time limit answers nothing, and the child holds part of the message" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoLet false false (PVar "written") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 100)))) (EApp (EApp (EVar "writeAll") (EVar "p")) (EVar "bytes"))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PVar "count"))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBlock (DoLet false false (PVar "arrived") (EApp (EApp (EVar "optionOr") (ELit (LInt -1))) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "decodeUtf8") (EDictApp "count"))) (ELam ((PVar "s")) (EApp (EVar "Int.parse") (EApp (EVar "trim") (EVar "s"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "True"))) (ETuple (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "written")) (EBinOp "&&" (EBinOp ">" (EVar "arrived") (ELit (LInt 0))) (EBinOp "<" (EVar "arrived") (ELit (LInt 1000000))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child was not heard from")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "a write loop with a time limit per chunk keeps the count of what the child got" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "sent") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoExpr (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "writeCounting") (EVar "p")) (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 100))))) (EVar "sent")) (EVar "bytes")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PVar "count"))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EApp (EVar "Some") (EApp (EVar "intToString") (EUnOp "!" (EVar "sent")))))) (ETuple (EBinOp "&&" (EBinOp ">" (EUnOp "!" (EVar "sent")) (ELit (LInt 0))) (EBinOp "<" (EUnOp "!" (EVar "sent")) (ELit (LInt 1000000)))) (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EDictApp "count")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child was not heard from")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "cancellation wakes a parked read" (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "reading") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))))))) (DoLet false false (PVar "got") (EApp (EVar "bounded") (EVar "reading"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "got") (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Some" (PCon "None")) (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "a read cut while it waits has consumed nothing" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; printf late"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 50)))) (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100)))))) (DoLet false false (PVar "kept") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LString "Ok late"))) (ELit (LString "Some (Ok (Exited 0))")))) (ETuple (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "cut")) (EApp (EApp (EMethodRef "map") (EVar "readText")) (EVar "kept")) (EApp (EMethodRef "debug") (EVar "exited"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "a read under a reached limit still answers the bytes that are there" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "printf waiting"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoExpr (EApp (EVar "run") (EApp (EVar "CancelToken.cancel") (EVar "token")))) (DoLet false false (PVar "timed") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 0)))) (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 4)))))) (DoLet false false (PVar "cancelled") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100)))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "Some (Ok (Exited 0))")) (EApp (EVar "Some") (ELit (LString "Ok wait"))) (EApp (EVar "Some") (ELit (LString "Ok ing"))))) (ETuple (EApp (EMethodRef "debug") (EVar "exited")) (EApp (EApp (EMethodRef "map") (EVar "readText")) (EVar "timed")) (EApp (EApp (EMethodRef "map") (EVar "readText")) (EVar "cancelled"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "readText" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Bytes")) (TyCon "String")))
(DFunDef false "readText" ((PCon "Ok" (PVar "b"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Ok ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "identity")) (EApp (EVar "decodeUtf8") (EVar "b"))))) (ELit (LString ""))))
(DFunDef false "readText" ((PCon "Err" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Err ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "e")))) (ELit (LString ""))))
(DTest false "writeAll cut by a token answers nothing, and the child holds part of the message" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoLet false false (PVar "writing") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 100))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EVar "writeAll") (EVar "p")) (EVar "bytes")))))))) (DoLet false false (PVar "written") (EApp (EVar "run") (EVar "writing"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" (PVar "count"))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBlock (DoLet false false (PVar "arrived") (EApp (EApp (EVar "optionOr") (ELit (LInt -1))) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "decodeUtf8") (EDictApp "count"))) (ELam ((PVar "s")) (EApp (EVar "Int.parse") (EApp (EVar "trim") (EVar "s"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "True"))) (ETuple (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "written")) (EBinOp "&&" (EBinOp ">" (EVar "arrived") (ELit (LInt 0))) (EBinOp "<" (EVar "arrived") (ELit (LInt 1000000))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child was not heard from")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "yieldSteps" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yieldSteps" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "yieldSteps") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTest false "continuous writable progress yields to cancellation" (EBlock (DoLet false false (PVar "opts") (ERecordCreate "SpawnOptions" ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "cat >/dev/null")))) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup"))))) (DoExpr (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 10000000))) (ELit (LString "x"))))) (DoLet false false (PVar "begun") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "cancelTask") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldSteps") (ELit (LInt 30)))) (ELam (PWild) (EIf (EUnOp "!" (EVar "begun")) (EApp (EVar "CancelToken.cancel") (EVar "token")) (EApp (EMethodRef "deferPure") (ELit LUnit)))))) (DoLet false false (PVar "writing") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "cancelTask"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "begun")) (EVar "True"))))) (ELam (PWild) (EApp (EApp (EVar "writeAll") (EVar "p")) (EVar "bytes")))))))))) (DoLet false false (PVar "written") (EApp (EVar "run") (EVar "writing"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (ELit (LString "Ok ()")) (ELit (LString "Some (Ok (Exited 0))")) (ELit (LString "Ok ()")))) (ETuple (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "written")) (EApp (EMethodRef "debug") (EVar "closed")) (EApp (EMethodRef "debug") (EVar "exited")) (EApp (EMethodRef "debug") (EVar "disposed"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))))
(DTypeSig false "drainLaunch" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Bool")))))
(DFunDef false "drainLaunch" (PWild (PLit (LInt 0))) (EVar "False"))
(DFunDef false "drainLaunch" ((PVar "ticket") (PVar "n")) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchAborted")) () (EVar "True")) (arm (PCon "Ok" (PCon "LaunchFailed" PWild)) () (EVar "True")) (arm (PCon "Ok" (PCon "LaunchPending")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm PWild () (EVar "False"))))
(DTypeSig false "cleanupStart" (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p"))) (TyEffect ("Clock" (atom "Exec" (name "p"))) (Some "e") (TyCon "Bool"))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PVar "p"))) (EBlock (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" PWild) (PCon "Some" (PCon "Ok" PWild)) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))))
(DFunDef false "cleanupStart" ((PCon "Err" (PCon "StartCleanupPending" PWild (PVar "ticket")))) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Err" (PCon "StartRejected" PWild))) (EVar "True"))
(DTest false "partial launch outcomes release their owners" (EBlock (DoLet false false (PVar "cleanedStarted") (EMatch (EApp (EVar "bounded") (EApp (EApp (EVar "start") (ELit (LString "/bin/true"))) (EVar "options"))) (arm (PCon "Some" (PVar "outcome")) () (EApp (EVar "cleanupStart") (EVar "outcome"))) (arm (PCon "None") () (EVar "False")))) (DoLet false false (PVar "rejected") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EVar "cleanupStart") (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EVar "ProcessBusy")) (EVar "ticket"))))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "refused") (EApp (EVar "cleanupStart") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "ProcessBusy"))))) (DoLet false false (PVar "abandoned") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EBlock (DoLet false false (PVar "ended") (EApp (EVar "bounded") (EApp (EApp (EVar "abandonLaunch") (ELit (LInt 0))) (EVar "ticket")))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "ended")) (EApp (EMethodRef "debug") (EApp (EVar "abortStart") (EVar "ticket"))))))) (arm (PCon "Err" (PVar "e")) () (ETuple (EVar "None") (EApp (EMethodRef "debug") (EVar "e")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EVar "True") (EVar "True") (EVar "True")) (ETuple (EApp (EVar "Some") (ELit (LString "()"))) (ELit (LString "Ok LaunchAborted"))))) (ETuple (EListLit (EVar "cleanedStarted") (EVar "rejected") (EVar "refused")) (EVar "abandoned"))))))
(DTest false "a backpressured worker does not prevent another worker or status progress" (EBlock (DoLet false false (PVar "stalled") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "echo") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "first") (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "stalled"))) (DoLet false false (PVar "second") (EApp (EApp (EVar "launch") (ELit (LString "/bin/cat"))) (EVar "echo"))) (DoLet false false (PVar "result") (EMatch (ETuple (EVar "first") (EVar "second")) (arm (PTuple (PCon "Ok" (PVar "a")) (PCon "Ok" (PVar "b"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "progress") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "status") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "offset") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "writing") (EApp (EApp (EApp (EApp (EVar "writeCounting") (EVar "a")) (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token")))) (EVar "offset")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x")))))) (DoLet false false (PVar "both") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "writing"))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "status")) (EVar "True")))))))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "writeAll") (EVar "b")) (EApp (EVar "encodeUtf8") (ELit (LString "ready"))))) (ELam ((PVar "sent")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "read") (EVar "b")) (EVar "ChildStdout")) (ELit (LInt 100)))) (ELam ((PVar "received")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 100))))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "progress")) (EBinOp "&&" (EUnOp "!" (EVar "status")) (EMatch (ETuple (EVar "sent") (EVar "received")) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PVar "bytes"))) () (EBinOp "==" (EApp (EVar "decodeUtf8") (EVar "bytes")) (EApp (EVar "Some") (ELit (LString "ready"))))) (arm PWild () (EVar "False")))))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token"))))))))))))))))) (DoLet false false (PVar "finished") (EApp (EVar "bounded") (EVar "both"))) (DoLet false false (PVar "closedA") (EApp (EVar "closeStdin") (EVar "a"))) (DoLet false false (PVar "closedB") (EApp (EVar "closeStdin") (EVar "b"))) (DoLet false false (PVar "observed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "a")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoLet false false (PVar "exitedA") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "a")))) (DoLet false false (PVar "exitedB") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "b")))) (DoLet false false (PVar "disposedA") (EApp (EVar "dispose") (EVar "a"))) (DoLet false false (PVar "disposedB") (EApp (EVar "dispose") (EVar "b"))) (DoExpr (EMatch (ETuple (EVar "finished") (EVar "observed") (EVar "exitedA") (EVar "exitedB") (EVar "disposedA") (EVar "disposedB") (EVar "closedA") (EVar "closedB")) (arm (PTuple (PCon "Some" PWild) (PCon "Some" (PCon "Ok" (PVar "count"))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Some" (PCon "Ok" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EUnOp "!" (EVar "progress")) (EUnOp "!" (EVar "status"))) (EBinOp ">" (EUnOp "!" (EVar "offset")) (ELit (LInt 0)))) (EBinOp "<" (EUnOp "!" (EVar "offset")) (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EDictApp "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EUnOp "!" (EVar "offset"))))))) (arm PWild () (EVar "False")))))) (arm PWild () (EBlock (DoLet false false PWild (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EVar "p"))))) (EVar "first"))) (DoLet false false PWild (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EVar "p"))))) (EVar "second"))) (DoExpr (EVar "False")))))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "sleeper" (TyCon "SpawnOptions"))
(DFunDef false "sleeper" () (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "30")))))))
(DTypeSig false "deadlineIn" (TyFun (TyCon "Int") (TyEffect ("Clock") (Some "e") (TyCon "Deadline"))))
(DFunDef false "deadlineIn" ((PVar "ms")) (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EVar "ms")))))
(DTypeSig false "reapAfterStop" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")) (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Unit")))))
(DFunDef false "reapAfterStop" (PWild (PCon "Ok" (PCon "Stopped" PWild))) (ELit LUnit))
(DFunDef false "reapAfterStop" (PWild (PCon "Ok" (PCon "Killed" PWild))) (ELit LUnit))
(DFunDef false "reapAfterStop" ((PVar "p") PWild) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child may already be gone"))) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "Kill")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the wait only reaps; dispose reports whether the child ended"))) (EApp (EApp (EVar "optionOr") (EApp (EVar "Err") (EVar "ProcessBusy"))) (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p"))))))))
(DTypeSig false "stopAndDispose" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyFun (TyCon "Deadline") (TyEffect ("Clock" (atom "Exec" (name "p"))) (Some "e") (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")) (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit"))))))))
(DFunDef false "stopAndDispose" ((PVar "p") (PVar "graceMs") (PVar "deadline")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "Instant.now") (ELit LUnit))) (DoLet false false (PVar "stopped") (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (EVar "graceMs"))) (EVar "deadline")))) (DoLet false false (PVar "ms") (EApp (EVar "toMillis") (EApp (EVar "Instant.elapsed") (EVar "t0")))) (DoExpr (EApp (EApp (EVar "reapAfterStop") (EVar "p")) (EVar "stopped"))) (DoExpr (ETuple (EVar "stopped") (EVar "ms") (EApp (EVar "dispose") (EVar "p"))))))
(DTypeSig false "stopSleeper" (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Exec" "/bin/sleep")) None (TyApp (TyCon "Option") (TyCon "StopResult")))))
(DFunDef false "stopSleeper" ((PVar "graceMs")) (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sleep"))) (EVar "sleeper")) (arm (PCon "Ok" (PVar "p")) () (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (EVar "graceMs")) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (arm (PTuple (PCon "Ok" (PVar "result")) PWild (PCon "Ok" PWild)) () (EApp (EVar "Some") (EVar "result"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTest false "terminate on a disposed handle is ProcessClosed" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoLet false false (PVar "stopped") (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 100)))) (EApp (EVar "deadlineIn") (EVar "boundMs"))))) (DoExpr (EApp (EVar "expectTrue") (EMatch (ETuple (EVar "exited") (EVar "disposed") (EVar "stopped")) (arm (PTuple (PCon "Some" (PCon "Ok" PWild)) (PCon "Ok" PWild) (PCon "Err" (PCon "ProcessClosed"))) () (EVar "True")) (arm PWild () (EVar "False"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "a child that honours Terminate within grace is Stopped" (EApp (EVar "expectTrue") (EMatch (EApp (EVar "stopSleeper") (ELit (LInt 2000))) (arm (PCon "Some" (PCon "Stopped" (PCon "Signalled" PWild PWild))) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTest false "zero grace goes straight to Kill" (EApp (EVar "expectTrue") (EMatch (EApp (EVar "stopSleeper") (ELit (LInt 0))) (arm (PCon "Some" (PCon "Killed" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTypeSig false "stubborn" (TyCon "SpawnOptions"))
(DFunDef false "stubborn" () (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "trap '' TERM; echo ready; exec sleep 30")))) (fa "stdout" (EVar "Piped")) (fa "group" (EVar "OwnGroup")))))
(DTypeSig false "heardReady" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Bool"))))
(DFunDef false "heardReady" ((PVar "p")) (EMatch (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100)))) (arm (PCon "Some" (PCon "Ok" (PVar "bytes"))) () (EBinOp ">" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0)))) (arm PWild () (EVar "False"))))
(DTypeSig false "stopStubborn" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("Clock" (atom "Exec" "/bin/sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "StopResult") (TyCon "Int"))))))
(DFunDef false "stopStubborn" ((PTuple (PVar "deadlineMs") (PVar "graceMs"))) (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "stubborn")) (arm (PCon "Ok" (PVar "p")) () (EIf (EApp (EVar "heardReady") (EVar "p")) (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (EVar "graceMs")) (EApp (EVar "deadlineIn") (EVar "deadlineMs"))) (arm (PTuple (PCon "Ok" (PCon "KillTimedOut")) (PVar "ms") PWild) () (EApp (EVar "Ok") (ETuple (EVar "KillTimedOut") (EVar "ms")))) (arm (PTuple (PCon "Ok" (PVar "result")) (PVar "ms") (PCon "Ok" PWild)) () (EApp (EVar "Ok") (ETuple (EVar "result") (EVar "ms")))) (arm (PTuple (PCon "Ok" (PVar "result")) (PVar "ms") (PCon "Err" PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "showResult") (EVar "result")))) (ELit (LString " after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString " ms, then dispose failed"))))) (arm (PTuple (PCon "Err" PWild) PWild PWild) () (EApp (EVar "Err") (ELit (LString "the stop answered an error"))))) (EBlock (DoExpr (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (ELit (LInt 0))) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (arm (PTuple PWild PWild (PVar "disposed")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is being abandoned"))) (EVar "disposed"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the child never reported ready within ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "boundMs")))) (ELit (LString " ms")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the child did not start: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))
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
(DFunDef false "drainShell" ((PVar "script") (PVar "limit") (PVar "ms") (PVar "prepare")) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (EVar "script"))) (fa "stdout" (EVar "Piped"))))) (DoExpr (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "drained") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "prepare") (EVar "token")))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (EVar "ms"))) (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "limit")))))))))))) (DoLet false false (PVar "later") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 2000)))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is killed only to clean up"))) (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "later"))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (EVar "drained") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "cancelled")))) (arm (PCon "Some" (PCon "None")) () (EApp (EVar "Err") (ELit (LString "timed out")))) (arm (PCon "Some" (PCon "Some" (PVar "answer"))) () (EApp (EApp (EVar "mapErr") (EMethodRef "debug")) (EVar "answer"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the child did not start: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))))
(DTypeSig false "cancelledLaunch" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("Clock" "Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "cancelledLaunch" ((PVar "dir") (PVar "turns")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "opts") (EApp (EVar "markerOptions") (EApp (EApp (EVar "markerOf") (EVar "dir")) (EVar "turns")))) (DoLet false false (PVar "outcome") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldSteps") (EVar "turns"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts"))))))))) (DoExpr (EMatch (EVar "outcome") (arm (PCon "None") () (EApp (EVar "Ok") (ELit (LString "cancelled")))) (arm (PCon "Some" (PCon "Ok" (PVar "p"))) () (EMatch (ETuple (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "deadline"))) (EApp (EVar "dispose") (EVar "p"))) (arm (PTuple (PCon "Ok" (PCon "Killed" PWild)) (PCon "Ok" PWild)) () (EApp (EVar "Ok") (ELit (LString "started, and stopped by its owner")))) (arm (PTuple (PVar "stopped") (PVar "disposed")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "started, then ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "stopped")))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "disposed")))) (ELit (LString ""))))))) (arm (PCon "Some" (PCon "Err" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString "")))))))))
(DTypeSig false "markerOf" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "markerOf" ((PVar "dir") (PVar "turns")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/ran-"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "turns")))) (ELit (LString ""))))
(DTypeSig false "launchesCutAt" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "String") (TyEffect ("Clock" "Exec" "FileRead") None (TyTuple (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "launchesCutAt" ((PVar "cuts") (PVar "dir")) (EBlock (DoLet false false (PVar "ended") (EApp (EApp (EMethodRef "map") (EApp (EVar "cancelledLaunch") (EVar "dir"))) (EVar "cuts"))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 700)))))) (DoExpr (ETuple (EApp (EApp (EMethodRef "filter") (EVar "isErr")) (EVar "ended")) (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EApp (EMethodRef "map") (EApp (EVar "markerOf") (EVar "dir"))) (EVar "cuts")))))))
(DTest false "a launch whose task is cancelled leaves no child running, whenever the cancellation arrives" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EListLit) (EListLit)))) (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-cancel"))) (EApp (EVar "launchesCutAt") (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))))
(DTypeSig false "stopWhileCancelled" (TyFun (TyCon "Unit") (TyEffect ("Clock" (atom "Exec" "/bin/sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "stopWhileCancelled" (PWild) (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "stubborn")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "ready") (EApp (EVar "heardReady") (EVar "p"))) (DoLet false false (PVar "stopped") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 50)))) (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 300)))) (EApp (EVar "deadlineIn") (EVar "boundMs")))))) (DoExpr (EApp (EApp (EVar "reapAfterStop") (EVar "p")) (EApp (EApp (EVar "optionOr") (EApp (EVar "Ok") (EVar "KillTimedOut"))) (EVar "stopped")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (ETuple (EVar "ready") (EVar "stopped")) (arm (PTuple (PCon "True") (PCon "Some" (PCon "Ok" (PCon "Killed" PWild)))) () (EApp (EVar "Ok") (ELit (LString "killed")))) (arm (PTuple (PCon "True") (PCon "None")) () (EApp (EVar "Err") (ELit (LString "the stop was cancelled, and the child left running")))) (arm (PTuple (PCon "True") (PCon "Some" (PVar "other"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the stop answered ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString ""))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child never reported ready")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the child did not start: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))
(DTest false "a stop goes on to the kill though the task that asked for it is cancelled meanwhile" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "killed")))) (EApp (EVar "stopWhileCancelled") (ELit LUnit))))
(DTest false "a launch into a missing directory names it" (EMatch (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-gone"))) (ELam ((PVar "dir")) (EApp (EVar "workDirAt") (EVar "dir")))) (arm (PCon "Ok" (PCon "Ok" (PVar "gone"))) () (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "workDir" (EVar "gone"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "could not start the program: entering its working directory failed: ")) (EApp (EVar "$core.display") (EApp (EVar "workDirPath") (EVar "gone")))) (ELit (LString ": no such file or directory")))) (EMatch (EApp (EVar "bounded") (EApp (EApp (EVar "start") (ELit (LString "/bin/true"))) (EVar "opts"))) (arm (PCon "Some" (PCon "Err" (PVar "e"))) () (EApp (EMethodRef "display") (EVar "e"))) (arm PWild () (ELit (LString "the launch did not fail")))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "no removed directory: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))
(DTest false "a launch carries many arguments, many variables and a long argument" (EBlock (DoLet false false (PVar "script") (ELit (LString "[ $# -eq 301 ] && [ ${#1} -eq 100000 ] && [ \"$V299\" = y ]"))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EBinOp "++" (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "x")))) (EApp (EApp (EVar "replicate") (ELit (LInt 300))) (ELit (LString "a"))))) (fa "environment" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "V")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))) (ELit (LString "y"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) false)))))) (DoLet false false (PVar "result") (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EMatch (EApp (EVar "dispose") (EVar "p")) (arm (PCon "Ok" PWild) () (EApp (EMethodRef "debug") (EVar "exited"))) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "dispose failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "e")))) (ELit (LString "")))))))) (arm (PCon "Err" (PVar "why")) () (EVar "why")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (Ok (Exited 0))"))) (EVar "result")))))
(DTypeSig false "drainedText" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DrainResult")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "drainedText" ((PVar "r")) (ELetGroup ((lgb "text" (clause ((PVar "b")) (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "identity")) (EApp (EVar "decodeUtf8") (EVar "b")))))) (EMatch (EVar "r") (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "Drained ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainLimited" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainLimited ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))))))
(DTest false "a drain reads a stream to its end" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "Drained hello world")))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello; printf ' world'"))) (EVar "None")) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))
(DTest false "a drain keeps exactly the limit, and says so only when the child wrote more" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (ELit (LString "Drained hello"))) (EApp (EVar "Ok") (ELit (LString "DrainLimited hello"))) (EApp (EVar "Ok") (ELit (LString "DrainLimited "))) (EApp (EVar "Ok") (ELit (LString "Drained "))))) (EListLit (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello"))) (EApp (EVar "Some") (ELit (LInt 5)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello; printf ' world'"))) (EApp (EVar "Some") (ELit (LInt 5)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello"))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "true"))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))))))
(DTest false "a drain of more than one read's worth answers every byte" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 200005)))) (EMatch (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "head -c 200005 /dev/zero"))) (EVar "None")) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EVar "Ok") (EApp (EVar "B.length") (EVar "b")))) (arm (PVar "other") () (EApp (EVar "Err") (EApp (EMethodRef "debug") (EVar "other")))))))
(DTest false "a drain cut by its time limit or its token answers nothing" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (ELit (LString "timed out"))) (EApp (EVar "Err") (ELit (LString "cancelled"))))) (EListLit (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf ab; exec sleep 5"))) (EVar "None")) (ELit (LInt 300))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf ab; exec sleep 5"))) (EVar "None")) (ELit (LInt 5000))) (ELam ((PVar "token")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 200))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token"))))))))))
(DTest false "bounding the wait and stopping the child lets a drain answer what it wrote" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "printf ab; exec sleep 5")))) (fa "stdout" (EVar "Piped"))))) (DoExpr (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "both") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (ELam ((PVar "out")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 300)))) (EApp (EVar "wait") (EVar "p")))) (ELam ((PVar "ended")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EVar "boundMs")))) (ELam ((PVar "limit")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "limit"))) (ELam ((PVar "stopped")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "out"))) (ELam ((PVar "got")) (EApp (EMethodRef "deferPure") (ETuple (EVar "ended") (EVar "stopped") (EVar "got")))))))))))))))) (DoLet false false (PVar "answer") (EApp (EVar "bounded") (EVar "both"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Some" (PTuple (PVar "ended") (PVar "stopped") (PVar "got"))) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (ELit (LString "Ok (Killed (Signalled 9 False))")) (EApp (EVar "Ok") (ELit (LString "Drained ab"))))) (ETuple (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "ended")) (EApp (EMethodRef "debug") (EVar "stopped")) (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EMethodRef "debug")) (EVar "got")))))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "the drain did not answer")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))))
(DTest false "draining both streams in tasks of their own collects a child that fills both" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "head -c 200000 /dev/zero; head -c 150000 /dev/zero >&2")))) (fa "stdout" (EVar "Piped")) (fa "stderr" (EVar "Piped"))))) (DoLet false false (PVar "collected") (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "both") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (ELam ((PVar "outTask")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStderr")) (EVar "None")))) (ELam ((PVar "errTask")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "wait") (EVar "p"))) (ELam ((PVar "ended")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "await") (EVar "outTask"))) (ELam ((PVar "out")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "await") (EVar "errTask"))) (ELam ((PVar "err")) (EApp (EMethodRef "deferPure") (ETuple (EVar "ended") (EVar "out") (EVar "err")))))))))))))))) (DoLet false false (PVar "answer") (EApp (EVar "Async.run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 10000)))) (EVar "both")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Some" (PTuple (PCon "Ok" (PCon "Exited" (PLit (LInt 0)))) (PCon "Ok" (PCon "Drained" (PVar "out"))) (PCon "Ok" (PCon "Drained" (PVar "err"))))) () (EApp (EVar "Ok") (ETuple (EApp (EVar "B.length") (EVar "out")) (EApp (EVar "B.length") (EVar "err"))))) (arm (PVar "other") () (EApp (EVar "Err") (EApp (EMethodRef "debug") (EVar "other")))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LInt 200000)) (ELit (LInt 150000))))) (EVar "collected")))))
(DTest false "a read begun by a cancelled task takes nothing of the output already waiting" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "printf waiting"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100)))))) (DoLet false false (PVar "kept") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "Some (Ok (Exited 0))")) (EVar "None") (EApp (EVar "Some") (ELit (LString "Ok waiting"))))) (ETuple (EApp (EMethodRef "debug") (EVar "exited")) (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "cut")) (EApp (EApp (EMethodRef "map") (EVar "readText")) (EVar "kept"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "a write begun by a cancelled task sends nothing though the pipe has room" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "write") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "lost"))))))) (DoLet false false (PVar "cutAll") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "lost"))))))) (DoLet false false (PVar "cutEmpty") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "write") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString ""))))))) (DoLet false false (PVar "nothing") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString ""))))))) (DoLet false false (PVar "sent") (EApp (EVar "bounded") (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "kept")))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "None") (EVar "None") (EVar "None")) (ELit (LString "Some (Ok ())")) (ELit (LString "Ok ()")) (EApp (EVar "Some") (EApp (EVar "Ok") (ELit (LString "Drained kept")))) (ELit (LString "Some (Ok (Exited 0))")))) (ETuple (ETuple (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "cut")) (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "cutAll")) (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "cutEmpty")) (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "nothing"))) (EApp (EMethodRef "debug") (EVar "sent")) (EApp (EMethodRef "debug") (EVar "closed")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EMethodRef "debug")) (EVar "r"))))) (EVar "echoed")) (EApp (EMethodRef "debug") (EVar "exited"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "a write cut while it waits has written nothing" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.6; cat"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "sent") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "filler") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoExpr (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "writeCounting") (EVar "p")) (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 50))))) (EVar "sent")) (EVar "filler")))) (DoLet false false (PVar "mark") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 50)))) (EApp (EApp (EVar "write") (EVar "p")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 8192))) (ELit (LString "M")))))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (EVar "echoed") (arm (PCon "Some" (PCon "Ok" (PCon "Drained" (PVar "b")))) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "True") (EApp (EVar "Some") (EApp (EApp (EVar "repeat") (EUnOp "!" (EVar "sent"))) (ELit (LString "x")))) (ELit (LString "Ok ()")) (ELit (LString "Some (Ok (Exited 0))")))) (ETuple (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "mark")) (EBinOp "&&" (EBinOp ">" (EUnOp "!" (EVar "sent")) (ELit (LInt 0))) (EBinOp "<" (EUnOp "!" (EVar "sent")) (ELit (LInt 1000000)))) (EApp (EVar "decodeUtf8") (EVar "b")) (EApp (EMethodRef "debug") (EVar "closed")) (EApp (EMethodRef "debug") (EVar "exited"))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child's echo did not end")))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "cutWrite" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "cutWrite" ((PVar "owner") (PVar "p") (PTuple (PVar "cut") (PVar "begin"))) (ELet false (PVar "tag") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "cut")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "begin")))) (ELit (LString "]"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "begin"))) (ELam (PWild) (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (EVar "tag"))))))) (ELam ((PVar "answer")) (EApp (EMethodRef "deferPure") (EMatch (EVar "answer") (arm (PCon "Some" (PCon "Ok" PWild)) () (EApp (EVar "Some") (EVar "tag"))) (arm PWild () (EVar "None"))))))))))))
(DTypeSig false "cutWrites" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "cutWrites" ((PVar "owner") (PVar "p") (PVar "turns")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EApp (EMethodRef "deferPure") (EVar "seen"))) (clause ((PCons (PVar "at") (PVar "rest")) (PVar "seen")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "cutWrite") (EVar "owner")) (EVar "p")) (EVar "at"))) (ELam ((PVar "tag")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "tag") (EVar "seen")))))))) (EApp (EApp (EVar "go") (EVar "turns")) (EListLit))))
(DTest false "a pipe write cut at any turn has reached the child exactly when it answered that it finished" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "turns") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "begin")) (ETuple (EVar "cut") (EVar "begin")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 12)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 12)) true))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EVar "cutWrites") (EVar "owner")) (EVar "p")) (EVar "turns")))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EApp (EVar "Ok") (EBinOp "++" (ELit (LString "Drained ")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "tag")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "tag")) (EVar "acc")))) (ELit (LString ""))) (EVar "seen"))))) (EVar "True") (EVar "True") (ELit (LString "Ok ()")) (ELit (LString "Some (Ok (Exited 0))")))) (ETuple (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EMethodRef "debug")) (EVar "r"))))) (EVar "echoed")) (EApp (EApp (EDictApp "any") (EVar "isSome")) (EVar "seen")) (EApp (EApp (EDictApp "any") (EVar "isNone")) (EVar "seen")) (EApp (EMethodRef "debug") (EVar "closed")) (EApp (EMethodRef "debug") (EVar "exited"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "holdSince" (TyFun (TyCon "Instant") (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyCon "Unit")))))
(DFunDef false "holdSince" ((PVar "t0") (PVar "ms")) (ELetGroup ((lgb "go" (clause (PWild) (EIf (EBinOp ">=" (EApp (EVar "toMillis") (EApp (EVar "Instant.elapsed") (EVar "t0"))) (EVar "ms")) (ELit LUnit) (EApp (EVar "go") (ELit LUnit)))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "held" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyEffect ("Clock") None (TyCon "Bool"))))
(DFunDef false "held" ((PVar "done")) (EBlock (DoExpr (EApp (EApp (EVar "holdSince") (EApp (EVar "Instant.now") (ELit LUnit))) (ELit (LInt 3)))) (DoExpr (EUnOp "!" (EVar "done")))))
(DTypeSig false "pacer" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "pacer" ((PVar "done")) (ELetGroup ((lgb "go" (clause () (EAnnot (ELam ((PVar "left")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "held") (EVar "done"))))) (ELam ((PVar "over")) (EIf (EBinOp "||" (EVar "over") (EBinOp "<=" (EVar "left") (ELit (LInt 0)))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))))))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))))) (EApp (EVar "go") (ELit (LInt 200)))))
(DTypeSig false "spinning" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "spinning" ((PVar "rounds")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spinning") (EBinOp "-" (EVar "rounds") (ELit (LInt 1))))))))
(DTypeSig false "tokenWrite" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "tokenWrite" ((PVar "owner") (PVar "p") (PVar "message") (PTuple (PVar "cut") (PVar "begin") (PVar "launched"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EVar "None"))))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "launched"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "spinning") (ELit (LInt 400)))) (EApp (EVar "CancelToken.cancel") (EVar "token"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (EVar "begin"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "CancelToken.wait") (EVar "token"))) (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (EVar "message"))))) (ELam ((PVar "answer")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "got")) (EApp (EVar "Some") (EApp (EMethodRef "debug") (EVar "answer")))))))))))))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EUnOp "!" (EVar "got")))))))))))))))
(DTypeSig false "tokenWrites" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "tokenWrites" ((PVar "owner") (PVar "p") (PVar "tagged") (PVar "turns")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EApp (EMethodRef "deferPure") (EVar "seen"))) (clause ((PCons (PVar "at") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "message") (EIf (EVar "tagged") (EApp (EMethodRef "debug") (EVar "at")) (ELit (LString "")))) (DoExpr (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "tokenWrite") (EVar "owner")) (EVar "p")) (EVar "message")) (EVar "at"))) (ELam ((PVar "answer")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (ETuple (EVar "message") (EVar "answer")) (EVar "seen")))))))))) (EApp (EApp (EVar "go") (EVar "turns")) (EListLit))))
(DTest false "a pipe write cancelled with the task that cancels its token does not answer that it was cut" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "turns") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "begin")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "launched")) (ETuple (EVar "cut") (EVar "begin") (EVar "launched")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 20)) true))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EApp (EVar "tokenWrites") (EVar "owner")) (EVar "p")) (EVar "True")) (EVar "turns")))))) (DoLet false false (PVar "empty") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EApp (EVar "tokenWrites") (EVar "owner")) (EVar "p")) (EVar "False")) (EVar "turns")))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoLet false false (PVar "answers") (EApp (EApp (EMethodRef "filterMap") (EVar "snd")) (EBinOp "++" (EVar "seen") (EMethodRef "empty")))) (DoLet false false (PVar "sent") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "answer"))) (EApp (EVar "isSome") (EVar "answer")))) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EApp (EVar "Some") (EApp (EVar "Ok") (EBinOp "++" (ELit (LString "Drained ")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "message") PWild)) (EBinOp "++" (EVar "message") (EVar "acc")))) (ELit (LString ""))) (EVar "sent"))))) (ETuple (EVar "True") (EVar "True") (EVar "True")) (ELit (LString "Ok ()")) (ELit (LString "Some (Ok (Exited 0))")))) (ETuple (EApp (EApp (EVar "take") (ELit (LInt 3))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "Some (Ok "))) (EVar "a"))))) (EVar "answers"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EMethodRef "debug")) (EVar "r"))))) (EVar "echoed")) (ETuple (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "sent"))) (EBinOp "<" (EApp (EMethodRef "length") (EVar "sent")) (EApp (EMethodRef "length") (EVar "seen"))) (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "answer"))) (EApp (EVar "isSome") (EVar "answer")))) (EMethodRef "empty"))) (EApp (EMethodRef "debug") (EVar "closed")) (EApp (EMethodRef "debug") (EVar "exited"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "pacedWriteCut" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Bool"))))
(DFunDef false "pacedWriteCut" ((PVar "p")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "x")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EVar "False"))))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "pacer") (EVar "done")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "writeAll") (EVar "p")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 4194304))) (ELit (LString "x"))))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "done")) (EVar "True"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "isSome") (EVar "answer"))))))))))))))))))))
(DTest false "a pipe write sends no further chunk once its task is cancelled, though the pipe takes every chunk at once" (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "wc -c"))))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "answered") (EApp (EVar "bounded") (EApp (EVar "pacedWriteCut") (EVar "p")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "counted") (EApp (EVar "bounded") (EApp (EApp (EApp (EVar "drain") (EVar "p")) (EVar "ChildStdout")) (EVar "None")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoLet false false (PVar "arrived") (EMatch (EVar "counted") (arm (PCon "Some" (PCon "Ok" (PCon "Drained" (PVar "b")))) () (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "decodeUtf8") (EVar "b"))) (ELam ((PVar "s")) (EApp (EVar "Int.parse") (EApp (EVar "trim") (EVar "s"))))))) (arm PWild () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EVar "False")) (EListLit) (ELit (LString "Ok ()")) (ELit (LString "Some (Ok (Exited 0))")))) (ETuple (EVar "answered") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 1048576))) (EBinOp ">" (EVar "n") (ELit (LInt 2097152)))))) (EListLit (EVar "arrived"))) (EApp (EMethodRef "debug") (EVar "closed")) (EApp (EMethodRef "debug") (EVar "exited"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTest false "a wait begun by a cancelled task does not collect a child that has exited" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "exit 3"))))))) (DoExpr (EMatch (EApp (EApp (EVar "launch") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "watched") (EApp (EMethodRef "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoExpr (EApp (EVar "run") (EApp (EVar "awaitAny") (EApp (EVar "exitWaits") (EVar "p"))))) (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EVar "wait") (EVar "p"))))) (DoLet false false (PVar "uncollected") (EApp (EMethodRef "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "exited") (EApp (EVar "bounded") (EApp (EVar "wait") (EVar "p")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EVar "None") (ELit (LInt 1)) (ELit (LString "Some (Ok (Exited 3))")))) (ETuple (EVar "watched") (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "cut")) (EVar "uncollected") (EApp (EMethodRef "debug") (EVar "exited"))))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))))
(DTypeSig false "startCancelled" (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/sh")) None)) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyAuth "/bin/sh")))) (TyApp (TyCon "Process") (TyAuth "/bin/sh")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/sh")) None)) (TyCon "Bool"))) (TyEffect ("Clock" (atom "Exec" "/bin/sh") "FileRead") None (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "startCancelled" ((PVar "marker") (PVar "bound")) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString ": > \"$1\"")) (ELit (LString "sh")) (EVar "marker")))))) (DoLet false false (PVar "answered") (EApp (EVar "run") (EApp (EVar "bound") (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts"))))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 300)))))) (DoExpr (ETuple (EVar "answered") (EApp (EVar "fileExists") (EVar "marker"))))))
(DTest false "a start begun by a cancelled task answers nothing and starts no child" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ETuple (EVar "False") (EVar "False")) (ETuple (EVar "False") (EVar "False"))))) (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-before"))) (ELam ((PVar "dir")) (EListLit (EApp (EApp (EVar "startCancelled") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/expired")))) (ELam ((PVar "op")) (EApp (EApp (EMethodRef "deferMap") (EVar "isSome")) (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "op")))))) (EApp (EApp (EVar "startCancelled") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/live")))) (ELam ((PVar "op")) (EApp (EApp (EMethodRef "deferMap") (EVar "isSome")) (EApp (EVar "cancelledBefore") (EVar "op"))))))))))
(DTypeSig false "childless" (TyFun (TyCon "Unit") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "childless" ((PLit LUnit)) (EMatch (EApp (EVar "listDir") (ELit (LString "/proc/self/task"))) (arm (PCon "Ok" (PVar "tasks")) () (EApp (EVar "Some") (EApp (EApp (EDictApp "all") (EVar "taskChildless")) (EVar "tasks")))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTypeSig false "taskChildless" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Bool"))))
(DFunDef false "taskChildless" ((PVar "task")) (EMatch (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "/proc/self/task/")) (EApp (EVar "$core.display") (EVar "task"))) (ELit (LString "/children")))) (arm (PCon "Ok" (PVar "pids")) () (EBinOp "==" (EApp (EVar "trim") (EVar "pids")) (ELit (LString "")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "stopStarted" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e2"))) (TyCon "Unit"))))
(DFunDef false "stopStarted" ((PCon "Err" PWild)) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DFunDef false "stopStarted" ((PCon "Ok" (PVar "p"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EVar "boundMs")))) (ELam ((PVar "limit")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "limit"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "bestEffort") (ELit (LString "the child has been stopped"))) (EApp (EVar "dispose") (EVar "p"))))))))))
(DTypeSig false "racedStart" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/sleep")) None)) (TyCon "Bool"))))
(DFunDef false "racedStart" ((PVar "cut")) (EApp (EApp (EMethodRef "deferMap") (EVar "isSome")) (EApp (EVar "race") (EListLit (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "sleep") (EApp (EVar "micros") (EVar "cut")))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "start") (ELit (LString "/bin/sleep"))) (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "0.1")))))))) (EVar "stopStarted")) (ELam ((PVar "started")) (EMatch (EVar "started") (arm (PCon "Ok" (PVar "p")) () (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "wait") (EVar "p")))) (arm (PCon "Err" PWild) () (EApp (EMethodRef "deferPure") (ELit LUnit))))))))))
(DTest false "a child started under bracket in a task of a race is stopped when the race drops the task" (EBlock (DoLet false false (PVar "races") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EVar "run") (EApp (EVar "racedStart") (EBinOp "*" (EVar "i") (ELit (LInt 50))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 59)) true))) (DoExpr (EMatch (EApp (EVar "childless") (ELit LUnit)) (arm (PCon "Some" (PVar "none")) () (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 60)) (EVar "True"))) (ETuple (EApp (EMethodRef "length") (EVar "races")) (EVar "none")))) (arm (PCon "None") () (EApp (EVar "expectTrue") (EVar "True")))))))
