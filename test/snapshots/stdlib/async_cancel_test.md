# META
source_lines=1778
stages=DESUGAR,MARK
# SOURCE
-- Tests for cancellation in `stdlib/async.mdk`: `until`, `timeout`, `bracket`,
-- `finally`, `onCancel` and `shield`, and the waits of a `Semaphore`, a
-- `Channel` and a `Task` under them.
--
-- A region is cancelled here by an event that another task sets after a number
-- of steps, so no test but the `timeout` one depends on the clock.

import async.{
  Async,
  Event,
  Task,
  await,
  attempt,
  awaitAny,
  awaitHandOff,
  bracket,
  checkpoint,
  concurrent,
  concurrentAtMost,
  finally,
  finished,
  liftIO,
  newEvent,
  newSemaphore,
  onCancel,
  run,
  setEventInPlace,
  shield,
  sleep,
  timeout,
  until,
  waitEvent,
  wasCancelled,
  withPermit,
  yield,
}
import async.channel.{Channel}
import async.scope.{Scope, scope}
import async.task.{join}
import list.{reverse, sort, take}
import test.{expectAll, expectEqual, expectTrue}
import time.duration.{hours, millis}

-- Held in other test files too, for the reason `idle` below is.
-- lint-disable-next-line rule-duplicate-body
note : Ref (List String) -> String -> Async e Unit
note log s = liftIO (_ => log := s :: !log)

-- `n` steps that do nothing.  A bind is one step, where a `yield` and the
-- bind after it are two, so counting in these reaches every round of the
-- scheduler.  None of them is a place where a task is cancelled.  The test
-- files of the modules built on `async` hold this helper again: one shared
-- copy would need a new stdlib export, because no module they all import can
-- hold it.
-- lint-disable-next-line rule-duplicate-body
idle : Int -> Async e Unit
idle n =
  if n <= 0 then deferPure () else deferThen (deferPure ()) (_ => idle (n - 1))

-- `n` yields.  Each is a place where a cancelled task ends, so a task that
-- gets through them was not cancelled.  Held in other test files too, for the
-- reason `idle` is.
-- lint-disable-next-line rule-duplicate-body
yields : Int -> Async e Unit
yields n = fold (done _ => deferThen done (_ => yield)) (deferPure ()) [1..=n]

-- Starts a task that sets `event` once the others have had `n` turns, two
-- steps each.
setAfter : Scope -> Int -> Event -> Async e Unit
setAfter owner n event =
  Scope.spawn
    owner
    (deferThen (idle (2 * n)) (_ => liftIO (_ => setEventInPlace event)))

-- Parks on an event nothing sets.  Held in other test files too, for the
-- reason `idle` is.
-- lint-disable-next-line rule-duplicate-body
forever : Unit -> Async e Unit
forever _ =
  deferThen (liftIO (_ => newEvent ())) (never => awaitAny [waitEvent never])

-- Waits for good, then logs and answers 1: neither happens in a task that is
-- cancelled at the wait.
afterWait : Ref (List String) -> Async e Int
afterWait log = defer
  forever ()
  note log "after the wait"
  deferPure 1

guarded : String -> Ref (List String) -> Async e Int -> Async e Int
guarded name log use =
  bracket (note log "open \{name}") (_ => note log "close \{name}") (_ => use)

-- ── regions ────────────────────────────────────────────────────────────────

test "until answers Some when the task finishes before the trigger" =
  let never = newEvent ()
  expectEqual
    (Some 7)
    (run (until (waitEvent never) (deferThen (idle 6) (_ => deferPure 7))))

test "a cancelled task ends at its wait: the finalizer runs and the code after the wait does not" =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        setAfter owner 5 stop
        until (waitEvent stop) (guarded "A" log (afterWait log))))
  expectEqual (None, ["open A", "close A"]) (answer, reverse !log)

innerRegion : Ref (List String) -> Event -> Async e Int
innerRegion log never = defer
  answer <- until (waitEvent never) (guarded "B" log (afterWait log))
  note log "the inner region answered"
  deferPure (optionOr 0 answer)

test "cancelling the outer of two regions unwinds both, innermost first, and the inner one does not answer" =
  let stop = newEvent ()
  let never = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        setAfter owner 8 stop
        until (waitEvent stop) (guarded "A" log (innerRegion log never))))
  expectEqual
    (None, ["open A", "open B", "close B", "close A"])
    (answer, reverse !log)

outerGoesOn : Scope -> Ref (List String) -> Event -> Async e (Option Int)
outerGoesOn owner log stop = defer
  setAfter owner 4 stop
  inner <- until (waitEvent stop) (afterWait log)
  note log "the outer region goes on"
  deferPure inner

test "cancelling the inner of two regions leaves the outer one running" =
  let stop = newEvent ()
  let never = newEvent ()
  let log = Ref []
  let answer =
    run (until (waitEvent never) (scope (owner => outerGoesOn owner log stop)))
  expectEqual (Some None, ["the outer region goes on"]) (answer, reverse !log)

goesOn : Ref (List String) -> Event -> Async e Int
goesOn log stop = defer
  liftIO (_ => setEventInPlace stop)
  note log "a"
  note log "b"
  forever ()
  note log "c"
  deferPure 3

test "a task that is running when it is cancelled goes on to its next wait" =
  let stop = newEvent ()
  let log = Ref []
  let answer = run (until (waitEvent stop) (goesOn log stop))
  expectEqual (None, ["a", "b"]) (answer, reverse !log)

plainWait : Ref (List String) -> Event -> Async e Int
plainWait log ready = defer
  awaitAny [waitEvent ready]
  note log "woke for what it waited for"
  deferPure 4

-- Cancels the region and sets `ready` in one step, after `n` turns.
bothAfter : Scope -> Int -> Event -> Event -> Async e Unit
bothAfter owner n stop ready =
  Scope.spawn
    owner
    (deferThen (idle (2 * n)) (_ => liftIO (_ =>
      setEventInPlace stop
      setEventInPlace ready)))

test "a task whose wait is satisfied in the step it is cancelled in ends at that wait all the same" =
  let stop = newEvent ()
  let ready = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        bothAfter owner 5 stop ready
        until (waitEvent stop) (plainWait log ready)))
  expectEqual (None, []) (answer, reverse !log)

throughSetEvent : Ref (List String) -> Event -> Async e Int
throughSetEvent log stop = defer
  ready <- liftIO (_ => newEvent ())
  liftIO (_ => setEventInPlace ready)
  liftIO (_ => setEventInPlace stop)
  idle 6
  awaitAny [waitEvent ready]
  note log "through the wait"
  deferPure 4

test "a cancelled task does not get past a wait for an event that is already set" =
  let stop = newEvent ()
  let log = Ref []
  let answer = run (until (waitEvent stop) (throughSetEvent log stop))
  expectEqual (None, []) (answer, reverse !log)

-- An operation that another task completes by putting a ticket in `slot` and
-- setting `turn`, written as `async.channel` writes its own.
takeTicket : Ref (Option Int) -> Event -> Async e Int
takeTicket slot turn =
  checkpoint
    (awaitHandOff (_ => isSome !slot) [waitEvent turn] (_ => optionOr 0 !slot))

ticketThenWait : Ref (List String) -> Ref (Option Int) -> Event -> Async e Int
ticketThenWait log slot turn = defer
  n <- takeTicket slot turn
  note log "took ticket \{debug n}"
  forever ()
  note log "after the next wait"
  deferPure n

-- Sets `turn` and cancels the region in one step, after `n` turns, with a
-- ticket in `slot` first when `served`.
wakeAndCancel : Scope ->
  Int ->
  Bool ->
  Ref (Option Int) ->
  Event ->
  Event ->
  Async e Unit
wakeAndCancel owner n served slot turn stop =
  Scope.spawn
    owner
    (deferThen (idle (2 * n)) (_ => liftIO (_ =>
      slot := if served then Some 7 else None
      setEventInPlace turn
      setEventInPlace stop)))

handOff : Bool -> (Option Int, List String)
handOff served =
  let stop = newEvent ()
  let turn = newEvent ()
  let slot = Ref None
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        wakeAndCancel owner 5 served slot turn stop
        until (waitEvent stop) (ticketThenWait log slot turn)))
  (answer, reverse !log)

test "a task served in the step it is cancelled in takes what it was handed, and ends at its next operation" =
  expectEqual (None, ["took ticket 7"]) (handOff True)

test "a task woken in the step it is cancelled in with nothing handed to it ends at that wait" =
  expectEqual (None, []) (handOff False)

-- Waits on `quit` over and over, which is set for good once it is set.
ticks : Event -> Int -> Async e Int
ticks quit n =
  if n > 1000 then
    deferPure n
  else
    deferThen (awaitAny [waitEvent quit]) (_ => ticks quit (n + 1))

test "a task that waits in a loop on the event that cancels it is cancelled all the same" =
  let quit = newEvent ()
  let answer =
    run
      (scope (owner => defer
        setAfter owner 3 quit
        until (waitEvent quit) (ticks quit 0)))
  expectEqual None answer

spin : Unit -> Async e Int
spin _ = deferThen yield (_ => spin ())

test "a task that only yields ends at a yield once it is cancelled" =
  let stop = newEvent ()
  let answer =
    run
      (scope (owner => defer
        setAfter owner 6 stop
        until (waitEvent stop) (spin ())))
  expectEqual None answer

-- ── the next operation that can wait ───────────────────────────────────────

-- Sends 1, 2, 3 and on, `most` values at most.
produce : Channel Int -> Int -> Async e Unit
produce ch most = go 1
  where
    go k =
      if k > most then
        deferPure ()
      else
        deferThen (Channel.send ch k) (_ => go (k + 1))

-- Receives `most` values at most, and answers how many it took.
consume : Channel Int -> Int -> Async e Int
consume ch most = go 0
  where
    go taken =
      if taken >= most then
        deferPure taken
      else
        deferThen (Channel.recv ch) (_ => go (taken + 1))

-- A sender and a receiver on one channel.  Neither waits for long: each wait
-- is served by the other task, and most operations find the channel neither
-- full nor empty and do not wait at all.
pipeline : Scope -> Int -> Async e Int
pipeline owner most = defer
  ch <- Channel.new 2
  Scope.spawn owner (produce ch most)
  consume ch most

-- `step` again and again, `most` times at most, answering how often it ran.
repeated : Int -> Async e a -> Async e Int
repeated most step = go 0
  where
    go ran =
      if ran >= most then deferPure ran else deferThen step (_ => go (ran + 1))

-- What a region around `loop` answers when it is cancelled after 20 turns.
-- A loop that cancelling does not end runs its 20,000 rounds and answers
-- `Some`.
cutLoop : Async <> Int -> Option Int
cutLoop loop =
  let stop = newEvent ()
  run
    (scope (owner => defer
      setAfter owner 20 stop
      until (waitEvent stop) loop))

test "two cancelled tasks that serve each other's waits both end" =
  expectEqual None (cutLoop (scope (owner => pipeline owner 20000)))

test "a cancelled task whose waits are served at once ends at the next one all the same" =
  expectEqual
    [None, None, None]
    [
      cutLoop
        (scope (owner =>
          repeated
            20000
            (deferThen (Scope.spawnTask owner (deferPure 1)) await))),
      cutLoop (repeated 20000 (concurrent [deferPure 1, deferPure 2])),
      cutLoop
        (deferThen (newSemaphore 1) (sem =>
          repeated 20000 (withPermit sem (deferPure 1)))),
    ]

-- `operation` begun by a task that is already cancelled: the task cancels its
-- own region and takes steps enough for that to arrive, none of them a wait.
-- Held again by the same test files as `idle`, for the same reason.
-- lint-disable-next-line rule-duplicate-body
cancelledBefore : Async e a -> Async e (Option a)
cancelledBefore operation = defer
  stop <- liftIO (_ => newEvent ())
  until (waitEvent stop) (defer
    liftIO (_ => setEventInPlace stop)
    idle 6
    operation)

test "an operation begun by a cancelled task does not start: nothing is taken, sent or entered" =
  let log = Ref []
  let seen =
    run
      (scope (owner => defer
        full <- Channel.new 2
        fill full [1, 2]
        roomy <- Channel.new 2
        sem <- newSemaphore 1
        done <- Scope.spawnTask owner (deferPure 1)
        yields 2
        received <- cancelledBefore (Channel.recv full)
        sent <- cancelledBefore (Channel.send roomy 9)
        entered <- cancelledBefore
          (withPermit sem (note log "inside the permit"))
        awaited <- cancelledBefore (await done)
        joined <- cancelledBefore (join done)
        checked <- cancelledBefore (checkpoint (note log "past the checkpoint"))
        Channel.close full
        Channel.close roomy
        kept <- drainInto [] full
        arrived <- drainInto [] roomy
        withPermit sem (note log "the permit is free")
        deferPure (
          [
            isSome received,
            isSome sent,
            isSome entered,
            isSome awaited,
            isSome joined,
            isSome checked,
          ],
          finished done,
          sort kept,
          arrived,
        )))
  expectEqual
    (
      ([False, False, False, False, False, False], Some 1, [1, 2], []),
      ["the permit is free"],
    )
    (seen, reverse !log)

-- Waits to be handed a ticket through `gate`, then puts it back.
visitor : Event -> Ref (Option Int) -> Ref Int -> Async e Unit
visitor gate slot back =
  awaitHandOff
    (_ => isSome !slot)
    [waitEvent gate]
    (_ => match !slot
      Some n =>
        slot := None
        back := !back + n
      None => ())

-- Hands every slot a ticket, opens the gate and cancels the region, all in one
-- step.
openAndCancel : List (Ref (Option Int)) -> Event -> Event -> Unit
openAndCancel slots gate stop =
  each (slot => slot := Some 1) slots
  setEventInPlace gate
  setEventInPlace stop

test "every task served through one event goes on, though all are cancelled in the step that serves them" =
  let gate = newEvent ()
  let stop = newEvent ()
  let back = Ref 0
  let slots = [Ref None, Ref None, Ref None]
  let answer =
    run
      (scope (owner => defer
        Scope.spawn
          owner
          (deferThen (idle 20) (_ => liftIO (_ =>
            openAndCancel slots gate stop)))
        until
          (waitEvent stop)
          (concurrent (map (slot => visitor gate slot back) slots))))
  expectEqual (None, 3) (map (_ => ()) answer, !back)

taker : Ref (List String) -> Task Int -> String -> Async e Unit
taker log t name = deferThen (await t) (v => note log "\{name} took \{debug v}")

-- Finishes with 42 once `gate` is set, cancelling the region in the step
-- before the one it finishes in.
answering : Event -> Event -> Async e Int
answering gate stop = deferThen (awaitAny [waitEvent gate]) (_ => liftIO (_ =>
  setEventInPlace stop
  42))

-- Three tasks of a region and its own task await `t`, which then finishes as
-- the region is cancelled.  A finished task hands nothing over: its value
-- stays with it, for whoever awaits it next.
awaitedByAll : Scope -> Ref (List String) -> Event -> Task Int -> Async e Unit
awaitedByAll owner log gate t = defer
  Scope.spawn owner (taker log t "a")
  Scope.spawn owner (taker log t "b")
  Scope.spawn owner (taker log t "c")
  idle 10
  liftIO (_ => setEventInPlace gate)
  taker log t "the region's task"

test "tasks that await a task that finishes as they are cancelled end at the wait, and its value stays with it" =
  let log = Ref []
  let stop = newEvent ()
  let gate = newEvent ()
  let seen =
    run
      (scope (owner => defer
        t <- Scope.spawnTask owner (answering gate stop)
        answer <- until
          (waitEvent stop)
          (scope (inner => awaitedByAll inner log gate t))
        kept <- await t
        deferPure (answer, kept)))
  expectEqual ((None, 42), []) (seen, sort !log)

-- Waits for good, and closes `ch` when it ends.
closesAtEnd : Channel Int -> Async e Unit
closesAtEnd ch = finally (forever ()) (Channel.close ch)

-- Receives until the channel is closed, and then says so.
untilClosed : Ref (List String) -> Channel Int -> Async e Unit
untilClosed log ch = go ()
  where
    go _ = deferThen (Channel.recv ch) (got => match got
      Some _ => go ()
      None => note log "end of stream")

-- Sends, and says so once the send has answered.
sendsAndTells : Ref (List String) -> Channel Int -> Async e Unit
sendsAndTells log ch =
  deferThen (Channel.send ch 9) (_ => note log "the send answered")

-- A task that waits on a channel and a task that closes the channel as it
-- ends, cancelled together, started in either order.  The waiting task is a
-- sender on a full channel or a receiver on an empty one.
closedUnder : Bool -> Bool -> (Option Unit, List String)
closedUnder sender closerFirst =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        ch <- Channel.new 1
        fill ch (if sender then [1] else [])
        waiter <- deferPure (if sender then
          sendsAndTells log ch
        else
          untilClosed log ch)
        setAfter owner 20 stop
        until
          (waitEvent stop)
          (scope (inner => defer
            Scope.spawn inner (if closerFirst then closesAtEnd ch else waiter)
            Scope.spawn inner (if closerFirst then waiter else closesAtEnd ch)
            forever ()))))
  (answer, reverse !log)

test "a channel closed by the finalizer of a cancelled task is not the end of the stream for a receiver cancelled with it" =
  expectEqual
    [(None, []), (None, [])]
    [closedUnder False True, closedUnder False False]

test "a channel closed by the finalizer of a cancelled task does not answer the send of a sender cancelled with it" =
  expectEqual
    [(None, []), (None, [])]
    [closedUnder True True, closedUnder True False]

-- Joins a task, and says what it saw.
joinsAndTells : Ref (List String) -> Task Int -> Async e Unit
joinsAndTells log t =
  deferThen (join t) (seen => note log "join answered \{debug seen}")

-- A task that joins another, both cancelled together.  The joined task is the
-- one spawned first or the one spawned second, so that either may end first.
joinedWithCaller : Bool -> (Option Unit, List String)
joinedWithCaller joinInRegionTask =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        setAfter owner 20 stop
        until
          (waitEvent stop)
          (scope (inner => defer
            t <- Scope.spawnTask
              inner
              (deferThen (forever ()) (_ => deferPure 1))
            if joinInRegionTask then
              joinsAndTells log t
            else
              deferThen (Scope.spawn inner (joinsAndTells log t)) (_ =>
                forever ())))))
  (answer, reverse !log)

test "join on a task cancelled with its caller ends the caller there, and answers nothing" =
  expectEqual
    [(None, []), (None, [])]
    [joinedWithCaller True, joinedWithCaller False]

-- `step` after a few steps that do nothing, so that a task on the other side
-- of a channel is always ahead of this one.
slowly : Async e a -> Async e a
slowly step = deferThen (idle 4) (_ => step)

-- A loop of sends, or of receives, cancelled while a task outside the region
-- keeps the channel from ever making it wait.
oneSided : Bool -> Option Int
oneSided cutSender =
  let stop = newEvent ()
  run
    (scope (owner => defer
      ch <- Channel.new 2
      Scope.spawn owner (if cutSender then
        deferMap (_ => ()) (consume ch 30000)
      else
        produce ch 30000)
      setAfter owner 20 stop
      answer <- until (waitEvent stop) (if cutSender then
        repeated 20000 (slowly (Channel.send ch 1))
      else
        repeated 20000 (slowly (Channel.recv ch)))
      Channel.close ch
      deferPure answer))

test "a cancelled sender whose sends never wait ends at the next one, and so does a cancelled receiver" =
  expectEqual [None, None] [oneSided True, oneSided False]

test "a region begun by a cancelled task does not start, and a cancelled task that loops over regions ends" =
  let log = Ref []
  let never = newEvent ()
  let seen = run (defer
    entered <- cancelledBefore
      (until (waitEvent never) (note log "inside the region"))
    timed <- cancelledBefore (timeout (hours 1) (note log "inside the timeout"))
    deferPure (isSome entered, isSome timed))
  expectEqual
    ((False, False), [], [None, None, None])
    (
      seen,
      reverse !log,
      [
        cutLoop (repeated 20000 (until (waitEvent never) (deferPure 1))),
        cutLoop
          (repeated
            20000
            (until
              (waitEvent never)
              (scope (owner => Scope.spawn owner (deferPure ()))))),
        cutLoop
          (repeated
            20000
            (until
              (waitEvent never)
              (scope (owner => Scope.spawn owner (shield (yields 1)))))),
      ],
    )

test "concurrent and concurrentAtMost begun by a cancelled task start nothing, and loops over empty ones end" =
  let log = Ref []
  let seen = run (defer
    all <- cancelledBefore (concurrent [note log "a job of concurrent"])
    pooled <- cancelledBefore
      (concurrentAtMost 2 [note log "a job of the pool"])
    deferPure (isSome all, isSome pooled))
  expectEqual
    ((False, False), [], [None, None])
    (
      seen,
      reverse !log,
      [
        cutLoop (repeated 20000 (concurrent (take 0 [deferPure 1]))),
        cutLoop (repeated 20000 (concurrentAtMost 2 (take 0 [deferPure 1]))),
      ],
    )

-- A job that cannot be cancelled and takes a few turns.
shieldedJob : Ref Int -> Async e Unit
shieldedJob ran = shield (defer
  yields 3
  liftIO (_ => ran := !ran + 1))

test "the workers of concurrentAtMost take no job once they are cancelled, though no job can be cancelled" =
  let stop = newEvent ()
  let ran = Ref 0
  let answer =
    run
      (scope (owner => defer
        setAfter owner 20 stop
        until
          (waitEvent stop)
          (concurrentAtMost 2 (map (_ => shieldedJob ran) [1..=200]))))
  expectEqual (None, True) (map (_ => ()) answer, !ran < 60)

-- A finalizer of two steps, and one of one step around it.
twoStepFinalizers : Ref (List String) -> Async e Int
twoStepFinalizers log =
  finally
    (finally
      (afterWait log)
      (deferThen (note log "inner 1") (_ => note log "inner 2")))
    (note log "outer")

-- Cancels the region, and takes three steps more: the cancelled task wakes
-- after the first of them.
cancelsAndGoesOn : Ref (List String) -> Event -> Async e Unit
cancelsAndGoesOn log stop = defer
  idle 12
  liftIO (_ => setEventInPlace stop)
  note log "other"
  note log "other"
  note log "other"

test "a finalizer of several steps lets other tasks run between them, and the one around it follows its last" =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        Scope.spawn owner (cancelsAndGoesOn log stop)
        until (waitEvent stop) (twoStepFinalizers log)))
  expectEqual
    (None, ["other", "inner 1", "other", "inner 2", "outer", "other"])
    (answer, reverse !log)

test "timeout answers None once the time has run out, and Some before, without waiting the time out" =
  let late =
    run (timeout (millis 5) (deferThen (sleep (hours 1)) (_ => deferPure 1)))
  let early = run (timeout (hours 1) (deferPure 2))
  expectEqual (None, Some 2) (late, early)

-- ── tasks spawned inside a region ──────────────────────────────────────────

-- Finishes with 5 and leaves a task parked for good that has no finalizer, so
-- that task ends in the step it is cancelled in.
leavesBare : Scope -> Ref (List String) -> Async e Int
leavesBare owner log = defer
  Scope.spawn owner (deferMap (_ => ()) (afterWait log))
  deferPure 5

-- The same, and the body runs on after the task it left was cancelled.
outlivesBare : Scope -> Ref (List String) -> Event -> Async e Int
outlivesBare owner log stop = defer
  Scope.spawn owner (deferMap (_ => ()) (afterWait log))
  idle 3
  liftIO (_ => setEventInPlace stop)
  idle 20
  deferPure 6

test "a region answers None when a task spawned inside was cut short, though its own task finished" =
  let stop = newEvent ()
  let log = Ref []
  let waited =
    run
      (scope (owner => defer
        setAfter owner 6 stop
        until (waitEvent stop) (scope (inner => leavesBare inner log))))
  let ranOn =
    run (until (waitEvent stop) (scope (owner => outlivesBare owner log stop)))
  let timed =
    run
      (timeout
        (millis 5)
        (scope (owner => deferThen (Scope.spawn owner (sleep (hours 1))) (_ =>
          deferPure 7))))
  expectEqual ((None, None, None), []) ((waited, ranOn, timed), !log)

test "a region whose trigger fires answers Some when its task and those it spawned still ran to their end" =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (until
        (waitEvent stop)
        (scope (owner => defer
          Scope.spawn
            owner
            (deferThen (idle 12) (_ => note log "the child finished"))
          liftIO (_ => setEventInPlace stop)
          idle 6
          deferPure 8)))
  expectEqual (Some 8, ["the child finished"]) (answer, !log)

leavesChild : Scope -> Ref (List String) -> Async e Int
leavesChild owner log = defer
  Scope.spawn owner (deferMap (_ => ()) (guarded "child" log (afterWait log)))
  deferPure 5

test "a task spawned inside a region is cancelled with it, and the region answers after that task has unwound" =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        setAfter owner 6 stop
        answer <- until
          (waitEvent stop)
          (scope (inner => leavesChild inner log))
        note log "the region answered"
        deferPure answer))
  expectEqual
    (None, ["open child", "close child", "the region answered"])
    (answer, reverse !log)

slowChild : Scope -> Ref (List String) -> Async e Int
slowChild owner log = defer
  Scope.spawn
    owner
    (deferMap
      (_ => ())
      (bracket
        (note log "open child")
        (_ => slowClose log)
        (_ => afterWait log)))
  forever ()
  deferPure 5

test "a cancelled region answers only after a task spawned inside has finished unwinding, however long that takes" =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        setAfter owner 6 stop
        answer <- until (waitEvent stop) (scope (inner => slowChild inner log))
        note log "the region answered"
        deferPure answer))
  expectEqual
    (None, ["open child", "close, three yields later", "the region answered"])
    (answer, reverse !log)

quickChild : Scope -> Ref (List String) -> Async e Int
quickChild owner log = defer
  Scope.spawn owner (deferThen (idle 6) (_ => note log "the child finished"))
  deferPure 6

test "a region whose task has finished waits for the tasks spawned inside, and then answers Some" =
  let never = newEvent ()
  let log = Ref []
  let answer = run (defer
    answer <- until (waitEvent never) (scope (owner => quickChild owner log))
    note log "the region answered"
    deferPure answer)
  expectEqual
    (Some 6, ["the child finished", "the region answered"])
    (answer, reverse !log)

-- Two tasks of different lengths, left running by a task that ends at once.
leavesTwo : Scope -> Ref (List String) -> Async e Unit
leavesTwo owner log = defer
  Scope.spawn owner (deferThen (idle 10) (_ => note log "the short task ended"))
  Scope.spawn owner (deferThen (idle 50) (_ => note log "the long task ended"))

test "a region answers after the last of the tasks spawned inside has ended, not the first" =
  let never = newEvent ()
  let log = Ref []
  let answer = run (defer
    answer <- until (waitEvent never) (scope (owner => leavesTwo owner log))
    note log "the region answered"
    deferPure answer)
  expectEqual
    (
      Some (),
      ["the short task ended", "the long task ended", "the region answered"],
    )
    (answer, reverse !log)

keepsHandle : Scope -> Ref (Option (Task Int)) -> Async e Int
keepsHandle owner cell = defer
  task <- Scope.spawnTask owner (deferThen (forever ()) (_ => deferPure 1))
  liftIO (_ => cell := Some task)
  forever ()
  deferPure 2

test "join answers None for a task cancelled with its region, and Some for one that finished" =
  let stop = newEvent ()
  let cell = Ref None
  let seen =
    run
      (scope (owner => defer
        setAfter owner 6 stop
        _ <- until (waitEvent stop) (scope (inner => keepsHandle inner cell))
        task <- liftIO (_ =>
          optionOrPanic "the handle of the spawned task" !cell)
        cancelled <- join task
        done <- Scope.spawnTask owner (deferPure 9)
        kept <- join done
        deferPure (
          (cancelled, wasCancelled task, finished task),
          (kept, wasCancelled done),
        )))
  expectEqual ((None, True, None), (Some 9, False)) seen

test "a task that awaits tasks cancelled with it ends there, and each of them unwinds" =
  let stop = newEvent ()
  let log = Ref []
  let both =
    run
      (scope (owner => defer
        setAfter owner 6 stop
        all <- until
          (waitEvent stop)
          (concurrent [
            guarded "a" log (afterWait log),
            guarded "b" log (afterWait log),
          ])
        setAfter owner 6 stop
        pooled <- until
          (waitEvent stop)
          (concurrentAtMost 2 [afterWait log, afterWait log, afterWait log])
        deferPure (all, pooled)))
  expectEqual
    ((None, None), ["open a", "open b", "close a", "close b"])
    (both, reverse !log)

-- ── finalizers ─────────────────────────────────────────────────────────────

closesBoth : Ref (List String) -> Async e Unit
closesBoth log = defer
  _ <- concurrent [
    deferThen (yields 2) (_ => note log "closed one"),
    deferThen (yields 4) (_ => note log "closed two"),
  ]
  note log "closed both"

test "a finalizer may run tasks of its own, which are not cancelled either" =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        setAfter owner 5 stop
        until
          (waitEvent stop)
          (bracket
            (note log "open")
            (_ => closesBoth log)
            (_ => afterWait log))))
  expectEqual
    (None, ["open", "closed one", "closed two", "closed both"])
    (answer, reverse !log)

shieldsChildren : Ref (List String) -> Event -> Async e Int
shieldsChildren log stop = defer
  liftIO (_ => setEventInPlace stop)
  both <- shield
    (concurrent [
      deferThen (yields 3) (_ => deferPure 1),
      deferThen (yields 5) (_ => deferPure 2),
    ])
  note log "the shielded tasks answered \{debug both}"
  forever ()
  deferPure 0

test "tasks spawned under a shield are shielded with it, and the region waits for them" =
  let stop = newEvent ()
  let log = Ref []
  let answer = run (until (waitEvent stop) (shieldsChildren log stop))
  expectEqual
    (None, ["the shielded tasks answered [1, 2]"])
    (answer, reverse !log)

-- The finalizer's task yields twelve times, each a place where a cancelled
-- task ends.
test "the tasks of a scope that a finalizer opens run to their end, and the region answers after them" =
  let stop = newEvent ()
  let log = Ref []
  let work = deferThen (yields 12) (_ => note log "the finalizer's task ended")
  let answer =
    run
      (scope (owner => defer
        setAfter owner 5 stop
        answer <- until
          (waitEvent stop)
          (finally (forever ()) (scope (own => Scope.spawn own work)))
        note log "the region answered"
        deferPure answer))
  expectEqual
    (None, ["the finalizer's task ended", "the region answered"])
    (answer, reverse !log)

slowClose : Ref (List String) -> Async e Unit
slowClose log = defer
  yields 3
  note log "close, three yields later"

test "a finalizer may yield and wait, and is not cancelled itself" =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        setAfter owner 5 stop
        until
          (waitEvent stop)
          (bracket
            (note log "open")
            (_ => slowClose log)
            (_ => afterWait log))))
  expectEqual
    (None, ["open", "close, three yields later"])
    (answer, reverse !log)

test "a release is applied when it runs, so it sees what the use wrote" =
  let log = Ref []
  let _ =
    run
      (bracket
        (liftIO (_ => Ref 0))
        (cell => note log "release sees \{debug !cell}")
        (cell => liftIO (_ => cell := 5)))
  expectEqual ["release sees 5"] !log

-- Three finalizers around a wait, and a task that runs whenever it gets a turn.
threeDeep : Ref (List String) -> Async e Unit
threeDeep log =
  finally
    (onCancel (finally (forever ()) (note log "inner")) (note log "middle"))
    (note log "outer")

-- Cancels the region it runs in, then waits, as a release that has more to
-- do than one step.
slowRelease : Ref (List String) -> Event -> Async e Unit
slowRelease log stop = defer
  liftIO (_ => setEventInPlace stop)
  yields 6
  note log "the release ran to its end"

test "a release that follows a finished task is not cancelled, though its region is by then" =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (until
        (waitEvent stop)
        (bracket (deferPure ()) (_ => slowRelease log stop) (_ => deferPure 1)))
  expectEqual (Some 1, ["the release ran to its end"]) (answer, reverse !log)

test "the finalizers of a cancelled task follow one another with no other task in between" =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        Scope.spawn
          owner
          (deferThen (awaitAny [waitEvent stop]) (_ => deferThen (note
            log
            "other 1") (_ =>
            note log "other 2")))
        setAfter owner 5 stop
        until (waitEvent stop) (threeDeep log)))
  expectEqual
    (None, ["inner", "middle", "outer"])
    (answer, take 3 (reverse !log))

test "a bracket cancelled while it acquires does not release" =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        setAfter owner 5 stop
        until
          (waitEvent stop)
          (bracket
            (deferThen (forever ()) (_ => note log "acquired"))
            (_ => note log "released")
            (_ => deferPure 1))))
  expectEqual (None, []) (answer, reverse !log)

test "bracket releases once when its task finishes, after the task" =
  let log = Ref []
  let answer =
    run (guarded "A" log (deferThen (note log "use") (_ => deferPure 1)))
  expectEqual (1, ["open A", "use", "close A"]) (answer, reverse !log)

test "finally runs its cleanup on both ways out" =
  let stop = newEvent ()
  let log = Ref []
  let answers =
    run
      (scope (owner => defer
        finished <- finally (deferPure 1) (note log "after a finished task")
        setAfter owner 5 stop
        cancelled <- until
          (waitEvent stop)
          (finally (afterWait log) (note log "after a cancelled task"))
        deferPure (finished, cancelled)))
  expectEqual
    ((1, None), ["after a finished task", "after a cancelled task"])
    (answers, reverse !log)

test "onCancel runs its cleanup for a cancelled task and not for a finished one" =
  let stop = newEvent ()
  let log = Ref []
  let answers =
    run
      (scope (owner => defer
        finished <- onCancel (deferPure 1) (note log "undone: must not happen")
        setAfter owner 5 stop
        cancelled <- until
          (waitEvent stop)
          (onCancel (afterWait log) (note log "undone"))
        deferPure (finished, cancelled)))
  expectEqual ((1, None), ["undone"]) (answers, reverse !log)

mustFinish : Ref (List String) -> Event -> Async e Unit
mustFinish log stop = defer
  liftIO (_ => setEventInPlace stop)
  idle 4
  note log "the shielded task finished"

shieldThenWait : Ref (List String) -> Event -> Async e Int
shieldThenWait log stop = defer
  shield (mustFinish log stop)
  note log "still running after the shield"
  forever ()
  note log "after the wait"
  deferPure 7

test "a shielded task runs to its end, and the cancellation takes the task at its next wait" =
  let stop = newEvent ()
  let log = Ref []
  let answer = run (until (waitEvent stop) (shieldThenWait log stop))
  expectEqual
    (None, ["the shielded task finished", "still running after the shield"])
    (answer, reverse !log)

-- A bracket opening or closing, by its depth: two events of one kind, not a
-- failure and a success.
-- lint-disable-next-line rule-clone-type
data Mark = Open Int | Close Int deriving (Eq, Debug)

mark : Ref (List Mark) -> Mark -> Async e Unit
mark log m = liftIO (_ => log := m :: !log)

-- Brackets nested `depth` deep, two yields apart, around a wait for good.
nested : Ref (List Mark) -> Int -> Async e Unit
nested log depth =
  if depth == 0 then
    forever ()
  else
    bracket
      (mark log (Open depth))
      (_ => mark log (Close depth))
      (_ => deferThen (yields 2) (_ => nested log (depth - 1)))

-- Whether every `Open` is closed, the last opened first.
wellNested : List Int -> List Mark -> Bool
wellNested open [] = isEmpty open
wellNested open ((Open depth) :: rest) = wellNested (depth :: open) rest
wellNested [] ((Close _) :: _) = False
wellNested (top :: open) ((Close depth) :: rest) =
  depth == top && wellNested open rest

unwoundAfter : Int -> Bool
unwoundAfter n =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        setAfter owner n stop
        until (waitEvent stop) (nested log 4)))
  isNone answer && wellNested [] (reverse !log)

test "wherever nested brackets are cancelled, each one opened is released, the last opened first" =
  expectTrue (all unwoundAfter [0..=24])

-- ── permits ────────────────────────────────────────────────────────────────

holding : Ref (List String) -> Event -> Async e Unit
holding log release = defer
  note log "A holds the permit"
  awaitAny [waitEvent release]
  note log "A gives it back"

test "a task cancelled while it waits for a permit is passed over when the permit comes back" =
  let stop = newEvent ()
  let release = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        sem <- newSemaphore 1
        Scope.spawn owner (withPermit sem (holding log release))
        idle 6
        setAfter owner 4 stop
        answer <- until
          (waitEvent stop)
          (withPermit sem (note log "B inside: must not happen"))
        liftIO (_ => setEventInPlace release)
        withPermit sem (note log "C inside")
        deferPure answer))
  expectEqual
    (None, ["A holds the permit", "A gives it back", "C inside"])
    (answer, reverse !log)

test "a permit that comes back passes over a task cancelled in the line, to the tasks behind it" =
  let stop = newEvent ()
  let release = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        sem <- newSemaphore 1
        Scope.spawn owner (withPermit sem (holding log release))
        yields 2
        first <- Scope.spawnTask
          owner
          (until
            (waitEvent stop)
            (withPermit sem (note log "B inside: must not happen")))
        yields 2
        third <- Scope.spawnTask owner (withPermit sem (note log "C inside"))
        fourth <- Scope.spawnTask owner (withPermit sem (note log "D inside"))
        yields 2
        liftIO (_ => setEventInPlace stop)
        answer <- await first
        liftIO (_ => setEventInPlace release)
        await third
        await fourth
        deferPure answer))
  expectEqual
    (None, ["A holds the permit", "A gives it back", "C inside", "D inside"])
    (answer, reverse !log)

test "a task cancelled while it holds a permit gives it back" =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (scope (owner => defer
        sem <- newSemaphore 1
        setAfter owner 4 stop
        answer <- until (waitEvent stop) (withPermit sem (afterWait log))
        withPermit sem (note log "the next holder is inside")
        deferPure answer))
  expectEqual (None, ["the next holder is inside"]) (answer, reverse !log)

-- One task holds the only permit for `hold` steps while another waits for it
-- in a region cancelled after `cut` steps.  Answers whether a third task can
-- have the permit afterwards: it gives up after 60 steps without it.
permitIsFree : (Int, Int) -> Bool
permitIsFree (hold, cut) =
  let stop = newEvent ()
  let giveUp = newEvent ()
  isSome
    (run
      (scope (owner => defer
        sem <- newSemaphore 1
        Scope.spawn owner (withPermit sem (idle hold))
        Scope.spawn
          owner
          (deferThen (idle cut) (_ => liftIO (_ => setEventInPlace stop)))
        _ <- until (waitEvent stop) (withPermit sem (deferPure ()))
        setAfter owner 30 giveUp
        until (waitEvent giveUp) (withPermit sem (deferPure ())))))

test "a permit passed to a task as it is cancelled is not lost, whichever step each happens in" =
  expectEqual
    []
    (filter
      (at => not (permitIsFree at))
      (flatMap (hold => map (cut => (hold, cut)) [0..=14]) [0..=14]))

-- A holds the only permit and waits for good, and B waits for the permit,
-- both in a region cut after `cut` steps: nothing but A's own cancellation
-- gives the permit back.  C asks for it afterwards, and gives up after 60
-- steps without it.  Who was inside, in order.
insideAfterCut : (Int, Int) -> List String
insideAfterCut (cut, wait) =
  let stop = newEvent ()
  let giveUp = newEvent ()
  let log = Ref []
  run
    (scope (owner => defer
      sem <- newSemaphore 1
      Scope.spawn
        owner
        (deferThen (idle cut) (_ => liftIO (_ => setEventInPlace stop)))
      _ <- until
        (waitEvent stop)
        (scope (inner => defer
          Scope.spawn
            inner
            (withPermit sem (deferThen (note log "A") (_ => forever ())))
          idle wait
          withPermit sem (note log "B")))
      setAfter owner 30 giveUp
      _ <- until (waitEvent giveUp) (withPermit sem (note log "C"))
      deferPure ()))
  reverse !log

test "a task waiting for a permit is not let in by the cancellation that takes the permit from its holder, and the permit goes on" =
  expectEqual
    []
    (filter
      (at => insideAfterCut at /= ["A", "C"])
      (flatMap (cut => map (wait => (cut, wait)) [2..=12]) [20..=40]))

-- A holds the only permit for 60 steps and C waits for it, both outside any
-- region.  B waits behind C, in a region cut after `cut` steps, while A
-- still holds.  B was passed nothing, so it has nothing to pass on: a B that
-- gave a permit on would let C in beside A.  Who went in and came out, in
-- order.
cutBehindAnother : (Int, Int) -> List String
cutBehindAnother (cut, wait) =
  let stop = newEvent ()
  let log = Ref []
  run
    (scope (owner => defer
      sem <- newSemaphore 1
      Scope.spawn
        owner
        (withPermit
          sem
          (deferThen (note log "A in") (_ => deferThen (idle 60) (_ =>
            note log "A out"))))
      Scope.spawn
        owner
        (deferThen (idle 4) (_ => withPermit sem (note log "C in")))
      Scope.spawn
        owner
        (deferThen (idle cut) (_ => liftIO (_ => setEventInPlace stop)))
      _ <- until
        (waitEvent stop)
        (deferThen (idle wait) (_ => withPermit sem (note log "B in")))
      deferPure ()))
  reverse !log

test "a task cancelled while it waits behind another for a permit lets no task in beside the holder" =
  expectEqual
    []
    (filter
      (at => cutBehindAnother at /= ["A in", "A out", "C in"])
      (flatMap (cut => map (wait => (cut, wait)) [8..=14]) [18..=40]))

-- A holds the only permit and waits for good, and B waits for the permit,
-- both in a region cut after `cut` steps.  D waits behind B, outside the
-- region, and gives up 200 steps in.  The permit A's cancellation gives back
-- is passed to B, which is cancelled, and must reach D: one that B put back
-- with no word to the line would leave D waiting.  Who was inside, in order.
passedToTheNext : (Int, Int) -> List String
passedToTheNext (cut, wait) =
  let stop = newEvent ()
  let giveUp = newEvent ()
  let log = Ref []
  run
    (scope (owner => defer
      sem <- newSemaphore 1
      Scope.spawn
        owner
        (deferThen (idle cut) (_ => liftIO (_ => setEventInPlace stop)))
      Scope.spawn
        owner
        (deferThen (idle 200) (_ => liftIO (_ => setEventInPlace giveUp)))
      Scope.spawn
        owner
        (deferMap
          (_ => ())
          (until
            (waitEvent giveUp)
            (deferThen (idle (wait + 6)) (_ => withPermit sem (note log "D")))))
      _ <- until
        (waitEvent stop)
        (scope (inner => defer
          Scope.spawn
            inner
            (withPermit sem (deferThen (note log "A") (_ => forever ())))
          idle wait
          withPermit sem (note log "B")))
      deferPure ()))
  reverse !log

test "a permit passed to a task cancelled in the line reaches the task that waits behind it" =
  expectEqual
    []
    (filter
      (at => passedToTheNext at /= ["A", "D"])
      (flatMap (cut => map (wait => (cut, wait)) [2..=12]) [30..=50]))

-- ── channels ───────────────────────────────────────────────────────────────

receiving : Channel Int -> Async e (List Int)
receiving ch = deferMap optionToList (Channel.recv ch)

optionToList : Option a -> List a
optionToList (Some a) = [a]
optionToList None = []

sending : Channel Int -> Async e (List Int)
sending ch = deferMap sentValue (Channel.send ch 7)

sentValue : Result e Unit -> List Int
sentValue (Ok _) = [7]
sentValue (Err _) = []

-- `task` inside a region that `stop` cancels, when `cut` says so.
cuttable : Bool -> Event -> Async e (List Int) -> Async e (List Int)
cuttable False _ task = task
cuttable True stop task = deferMap (optionOr []) (until (waitEvent stop) task)

-- Sends each value in turn.
fill : Channel Int -> List Int -> Async e Unit
fill ch values =
  fold
    (queued v => deferThen queued (_ => deferMap (_ => ()) (Channel.send ch v)))
    (deferPure ())
    values

-- Every value left in a closed channel, after `seen`.
drainInto : List Int -> Channel Int -> Async e (List Int)
drainInto seen ch = deferThen (Channel.recv ch) (more seen ch)

more : List Int -> Channel Int -> Option Int -> Async e (List Int)
more seen _ None = deferPure seen
more seen ch (Some v) = drainInto (v :: seen) ch

-- A receiver and a sender on a channel of capacity `cap`, each starting after
-- steps of its own.  The receiver, or else the sender, is inside a region that
-- is cancelled after `cut` steps; a sender that can be cancelled finds the
-- channel full, so it has to wait in line.  The answer is what the senders
-- were told they sent, and what arrived: at the receiver, or left in the
-- channel.
exchange : Bool -> (Int, Int, Int, Int) -> (List Int, List Int)
exchange cutReceiver (cap, startR, startS, cut) =
  let stop = newEvent ()
  let filled = if cutReceiver then [] else [1..=cap]
  run
    (scope
      (owner => defer
        ch <- Channel.new cap
        fill ch filled
        r <- Scope.spawnTask
          owner
          (deferThen (idle startR) (_ =>
            cuttable cutReceiver stop (receiving ch)))
        s <- Scope.spawnTask
          owner
          (deferThen (idle startS) (_ =>
            cuttable (not cutReceiver) stop (sending ch)))
        setAfter owner cut stop
        first <- await (if cutReceiver then r else s)
        -- time for the other task to meet what the cancelled one left in its line
        idle 16
        Channel.close ch
        second <- await (if cutReceiver then s else r)
        left <- drainInto [] ch
        deferPure (if cutReceiver then
          (second, sort (first ++ left))
        else
          (sort (filled ++ first), sort (second ++ left)))))

-- Every capacity, start and cut up to 7 steps: the steps between a task's
-- joining a line and its wait, and the turn it is served in, are among them.
-- The receiver starts up to 15 steps in, which is after a sender that was
-- cut has gone: what the sender left in its line would reach the receiver.
exchanges : List (Int, Int, Int, Int)
exchanges =
  flatMap
    (cap =>
      flatMap
        (a => flatMap (b => map (c => (cap, a, b, c)) [0..=7]) [0..=7])
        [0..=15])
    [1, 2]

lost : Bool -> List (Int, Int, Int, Int)
lost cutReceiver =
  filter
    (at => match exchange cutReceiver at
      (sent, arrived) => sent /= arrived)
    exchanges

test "whenever a receiver is cancelled, a value is sent exactly when it arrives" =
  expectEqual [] (lost True)

test "whenever a sender is cancelled, a value is sent exactly when it arrives" =
  expectEqual [] (lost False)

test "a receiver cancelled while it waits leaves the line, and the next value goes to the receiver after it" =
  let stop = newEvent ()
  let seen =
    run
      (scope (owner => defer
        ch <- Channel.new 1
        setAfter owner 4 stop
        cancelled <- until (waitEvent stop) (Channel.recv ch)
        waiting <- Scope.spawnTask owner (Channel.recv ch)
        idle 6
        _ <- Channel.send ch 7
        got <- await waiting
        deferPure (cancelled, got)))
  expectEqual (None, Some 7) seen

test "a sender cancelled while it waits on a full channel leaves no value behind" =
  let stop = newEvent ()
  let seen =
    run
      (scope (owner => defer
        ch <- Channel.new 1
        _ <- Channel.send ch 1
        setAfter owner 4 stop
        cancelled <- until (waitEvent stop) (Channel.send ch 2)
        first <- Channel.recv ch
        Channel.close ch
        second <- Channel.recv ch
        deferPure (cancelled, first, second)))
  expectEqual (None, Some 1, None) seen

-- A receiver is cancelled after 8 turns, and a sender sends 7 after `n`
-- steps.  Answers what the cancelled receiver got and what was left in the
-- channel.
sentAround : Int -> (Option (Option Int), Option Int)
sentAround n =
  let stop = newEvent ()
  run
    (scope (owner => defer
      ch <- Channel.new 1
      setAfter owner 8 stop
      Scope.spawn
        owner
        (deferThen (idle n) (_ => deferMap (_ => ()) (Channel.send ch 7)))
      got <- until (waitEvent stop) (Channel.recv ch)
      idle 48
      Channel.close ch
      kept <- Channel.recv ch
      deferPure (got, kept)))

-- The value went to the cancelled receiver or stayed in the channel, and not
-- both.
deliveredOnce : (Option (Option Int), Option Int) -> Bool
deliveredOnce (Some (Some 7), None) = True
deliveredOnce (None, Some 7) = True
deliveredOnce _ = False

test "a value sent as its receiver is cancelled is delivered once, whichever step it is sent in" =
  let seen = map sentAround [0..=48]
  expectAll [
    expectTrue (all deliveredOnce seen),
    expectTrue (any (== (None, Some 7)) seen),
    expectTrue (any (== (Some (Some 7), None)) seen),
  ]

handsOver : Channel Int -> Event -> Async e (Option Int)
handsOver ch stop = defer
  _ <- Channel.send ch 5
  liftIO (_ => setEventInPlace stop)
  deferPure (Some 0)

test "a receiver that a sender has served is not cancelled at that wait: it has the value" =
  let stop = newEvent ()
  let seen =
    run
      (scope (owner => defer
        ch <- Channel.new 1
        Scope.spawn
          owner
          (deferMap (_ => ()) (deferThen (idle 6) (_ => handsOver ch stop)))
        got <- until (waitEvent stop) (Channel.recv ch)
        deferPure got))
  expectEqual (Some (Some 5)) seen

-- # A look made after the cancellation

-- Yields in turn for good: a task that is running, and ends at the yield its
-- cancellation finds it in.
spinning : Unit -> Async e Unit
spinning _ = deferThen yield (_ => spinning ())

-- A region cut after `cut` steps.  One task in it asks `op` after `n` steps
-- and logs the answer.  Another, started `m` steps in, spins and runs `fin`
-- when it is cancelled.  Nothing but `fin` can answer `op`, and `fin` runs
-- only for the cancellation that ends the asker too, so the asker is never
-- answered.  The closer is running and may stand ahead of the asker in the
-- queue: over the cuts and starts, `fin` falls in every turn there is between
-- the asker's test of the cancellation and its look.
askedAsClosed : (Scope -> Async e (Async e String, Async e Unit)) ->
  (Int, Int, Int) ->
  <e> List String
askedAsClosed build (cut, n, m) =
  let log = Ref []
  let stop = newEvent ()
  let _ =
    run
      (scope (owner => defer
        Scope.spawn
          owner
          (deferThen (idle cut) (_ => liftIO (_ => setEventInPlace stop)))
        until
          (waitEvent stop)
          (scope (inner => defer
            pair <- build inner
            let (op, fin) = pair
            Scope.spawn
              inner
              (deferThen (idle m) (_ => finally (spinning ()) fin))
            idle n
            answer <- op
            note log answer))))
  !log

turns : List (Int, Int, Int)
turns =
  flatMap
    (cut => flatMap (n => map (m => (cut, n, m)) [0..=5]) [0..=14])
    [0..=24]

-- The turns in which the asker logged an answer.
answered : (Scope -> Async e (Async e String, Async e Unit)) ->
  <e> List (Int, Int, Int)
answered build = filter (at => not (isEmpty (askedAsClosed build at))) turns

fullThenClosed : Scope -> Async e (Async e String, Async e Unit)
fullThenClosed _ = defer
  ch <- Channel.new 1
  Channel.send ch 0
  deferPure (deferMap debug (Channel.send ch 1), Channel.close ch)

emptyThenClosed : Scope -> Async e (Async e String, Async e Unit)
emptyThenClosed _ = defer
  ch <- Channel.new 1
  let asked : Async e (Option Int) = Channel.recv ch
  deferPure (deferMap debug asked, Channel.close ch)

-- A receive under a limit of its own, which only the finalizer reaches.
emptyThenLimitReached : Scope -> Async e (Async e String, Async e Unit)
emptyThenLimitReached _ = defer
  ch <- Channel.new 1
  limit <- liftIO (_ => newEvent ())
  let asked : Async e (Option (Option Int)) =
    until (waitEvent limit) (Channel.recv ch)
  deferPure (deferMap debug asked, liftIO (_ => setEventInPlace limit))

joinedThenCancelled : Scope -> Async e (Async e String, Async e Unit)
joinedThenCancelled owner = defer
  task <- Scope.spawnTask owner (spinning ())
  deferPure (deferMap debug (join task), deferPure ())

test "a send cancelled with the task that closes its channel does not answer that the channel closed" =
  expectEqual [] (answered fullThenClosed)

test "a receive cancelled with the task that closes its channel does not answer the end of the stream" =
  expectEqual [] (answered emptyThenClosed)

test "a receive cancelled with the task whose finalizer reaches its limit does not answer that the limit was reached" =
  expectEqual [] (answered emptyThenLimitReached)

test "a join cancelled with the task it waits for does not answer that the task was cancelled" =
  expectEqual [] (answered joinedThenCancelled)

-- A consumer that commits when its channel closes, which is how a stream
-- ends, and a producer that closes the channel on every way out.
commitsAtEnd : Ref (List String) -> Channel Int -> Async e Unit
commitsAtEnd log ch = go ()
  where
    go _ = deferThen (Channel.recv ch) (got => match got
      Some _ => go ()
      None => note log "committed")

produces : Channel Int -> Int -> Async e Unit
produces ch k = deferThen yield (_ => deferThen (Channel.send ch k) (_ =>
  produces ch (k + 1)))

-- What the consumer logged when the two were cancelled together after `cut`
-- steps, the consumer having started `n` steps in.
stream : (Int, Int) -> List String
stream (cut, n) =
  let log = Ref []
  let stop = newEvent ()
  let _ =
    run
      (scope (owner => defer
        ch <- Channel.new 1
        Scope.spawn
          owner
          (deferThen (idle cut) (_ => liftIO (_ => setEventInPlace stop)))
        until
          (waitEvent stop)
          (scope (inner => defer
            Scope.spawn inner (deferThen (idle n) (_ => commitsAtEnd log ch))
            finally (produces ch 0) (Channel.close ch)))))
  !log

streams : List (Int, Int)
streams = flatMap (cut => map (n => (cut, n)) [0..=14]) [0..=40]

test "a consumer cancelled with its producer does not commit: the close of a cancelled producer is not the end of the stream" =
  expectEqual [] (filter (at => not (isEmpty (stream at))) streams)

-- A task in a region cut after `cut` steps that waits for an event set from
-- outside after `k` steps, and then reads, with `attempt`, a flag that only a
-- finalizer of the region's cancellation sets.  What it logs is what it read.
flagAfterWake : (Int, Int, Int) -> List String
flagAfterWake (cut, k, m) =
  let log = Ref []
  let stop = newEvent ()
  let woken = newEvent ()
  let closed = Ref False
  let _ =
    run
      (scope (owner => defer
        Scope.spawn
          owner
          (deferThen (idle cut) (_ => liftIO (_ => setEventInPlace stop)))
        Scope.spawn
          owner
          (deferThen (idle k) (_ => liftIO (_ => setEventInPlace woken)))
        until
          (waitEvent stop)
          (scope (inner => defer
            Scope.spawn
              inner
              (deferThen (idle m) (_ =>
                finally (spinning ()) (liftIO (_ => closed := True))))
            awaitAny [waitEvent woken]
            seen <- attempt (_ => !closed)
            note log (debug seen)))))
  !log

-- The same with a receive under a limit reached from outside after `k`
-- steps, on a channel that only a finalizer of the cancellation closes.
closedAfterWake : (Int, Int, Int) -> List String
closedAfterWake (cut, k, m) =
  let log = Ref []
  let stop = newEvent ()
  let limit = newEvent ()
  let prog : Async <> (Option Unit) = scope (owner => defer
    ch <- Channel.new 1
    Scope.spawn
      owner
      (deferThen (idle cut) (_ => liftIO (_ => setEventInPlace stop)))
    Scope.spawn
      owner
      (deferThen (idle k) (_ => liftIO (_ => setEventInPlace limit)))
    until
      (waitEvent stop)
      (scope (inner => defer
        Scope.spawn
          inner
          (deferThen (idle m) (_ => finally (spinning ()) (Channel.close ch)))
        let asked : Async <> (Option (Option Int)) =
          until (waitEvent limit) (Channel.recv ch)
        answer <- asked
        note log (debug answer))))
  let _ = run prog
  !log

wakes : List (Int, Int, Int)
wakes =
  flatMap
    (cut => flatMap (k => map (m => (cut, k, m)) [0..=3]) [0..=16])
    [0..=16]

test "an attempt after a wake does not read what a finalizer of the task's own cancellation wrote" = expectAll
  [
    expectEqual [] (filter (at => flagAfterWake at == ["True"]) wakes),
    expectTrue (any (at => flagAfterWake at == ["False"]) wakes),
  ]

-- What the receive logs for a closed channel, and for its limit.
sawClosed : List String
sawClosed = [debug (Some (None : Option Int))]

sawLimit : List String
sawLimit = [debug (None : Option (Option Int))]

test "a receive woken by its limit as its task is cancelled does not answer that the channel closed" = expectAll
  [
    expectEqual [] (filter (at => closedAfterWake at == sawClosed) wakes),
    expectTrue (any (at => closedAfterWake at == sawLimit) wakes),
  ]

-- # An await and a limit

-- A task that has finished, awaited under a limit that was reached before the
-- `await` began.
awaitedLate : (Async <Clock> Int -> Async <Clock> (Option Int)) ->
  Async <Clock> (Option Int)
awaitedLate limited = scope (owner => defer
  task <- Scope.spawnTask owner (deferPure 7)
  _ <- await task
  limited (await task))

underSetEvent : Async <Clock> a -> Async <Clock> (Option a)
underSetEvent task = defer
  reached <- liftIO (_ => newEvent ())
  _ <- liftIO (_ => setEventInPlace reached)
  until (waitEvent reached) task

test "an await on a task that has finished answers under a limit reached before it began" =
  expectEqual
    (Some 7, Some 7)
    (
      run (awaitedLate (timeout (millis (-1000)))),
      run (awaitedLate underSetEvent),
    )

-- Reaches `limit` and answers 7 in one step.
reachAndAnswer : Event -> Int
reachAndAnswer limit =
  setEventInPlace limit
  7

test "an await whose task ends in the step its limit is reached is cut, and the value is there for the next await" =
  let prog : Async <> (Option Int, Option Int, Int) = scope (owner => defer
    limit <- liftIO (_ => newEvent ())
    task <- Scope.spawnTask
      owner
      (deferThen (yields 12) (_ => liftIO (_ => reachAndAnswer limit)))
    cut <- until (waitEvent limit) (await task)
    again <- await task
    deferPure (cut, finished task, again))
  expectEqual (None, Some 7, 7) (run prog)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "Task" false) (mem "await" false) (mem "attempt" false) (mem "awaitAny" false) (mem "awaitHandOff" false) (mem "bracket" false) (mem "checkpoint" false) (mem "concurrent" false) (mem "concurrentAtMost" false) (mem "finally" false) (mem "finished" false) (mem "liftIO" false) (mem "newEvent" false) (mem "newSemaphore" false) (mem "onCancel" false) (mem "run" false) (mem "setEventInPlace" false) (mem "shield" false) (mem "sleep" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false) (mem "wasCancelled" false) (mem "withPermit" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "channel") ((mem "Channel" false))))
(DUse false (UseAlias ("async" "channel") "Channel"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("async" "task") ((mem "join" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false) (mem "take" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("time" "duration") ((mem "hours" false) (mem "millis" false))))
(DTypeSig false "note" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "note" ((PVar "log") (PVar "s")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "s") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EVar "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "yields" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yields" ((PVar "n")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "done") PWild) (EApp (EApp (EVar "deferThen") (EVar "done")) (ELam (PWild) (EVar "yield"))))) (EApp (EVar "deferPure") (ELit LUnit))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTypeSig false "setAfter" (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "setAfter" ((PVar "owner") (PVar "n") (PVar "event")) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EBinOp "*" (ELit (LInt 2)) (EVar "n")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "event"))))))))
(DTypeSig false "forever" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "forever" (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never")))))))
(DTypeSig false "afterWait" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "afterWait" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the wait")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))))))
(DTypeSig false "guarded" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))
(DFunDef false "guarded" ((PVar "name") (PVar "log") (PVar "use")) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "open ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "close ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (ELam (PWild) (EVar "use"))))
(DTest false "until answers Some when the task finishes before the trigger" (EBlock (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7)))))))))))
(DTest false "a cancelled task ends at its wait: the finalizer runs and the code after the wait does not" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "A"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open A")) (ELit (LString "close A"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "innerRegion" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "innerRegion" ((PVar "log") (PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "B"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log"))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the inner region answered")))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "answer"))))))))
(DTest false "cancelling the outer of two regions unwinds both, innermost first, and the inner one does not answer" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 8))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "A"))) (EVar "log")) (EApp (EApp (EVar "innerRegion") (EVar "log")) (EVar "never")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open A")) (ELit (LString "open B")) (ELit (LString "close B")) (ELit (LString "close A"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "outerGoesOn" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "outerGoesOn" ((PVar "owner") (PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "afterWait") (EVar "log")))) (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the outer region goes on")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "inner")))))))))
(DTest false "cancelling the inner of two regions leaves the outer one running" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EVar "outerGoesOn") (EVar "owner")) (EVar "log")) (EVar "stop"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EVar "None")) (EListLit (ELit (LString "the outer region goes on"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "goesOn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "goesOn" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "a")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "b")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "c")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 3))))))))))))))
(DTest false "a task that is running when it is cancelled goes on to its next wait" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "goesOn") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "a")) (ELit (LString "b"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "plainWait" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "plainWait" ((PVar "log") (PVar "ready")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "woke for what it waited for")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 4))))))))
(DTypeSig false "bothAfter" (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "bothAfter" ((PVar "owner") (PVar "n") (PVar "stop") (PVar "ready")) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EBinOp "*" (ELit (LInt 2)) (EVar "n")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "ready"))))))))))
(DTest false "a task whose wait is satisfied in the step it is cancelled in ends at that wait all the same" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "ready") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "bothAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop")) (EVar "ready"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "plainWait") (EVar "log")) (EVar "ready"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "throughSetEvent" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "throughSetEvent" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "ready")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "through the wait")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 4))))))))))))))))
(DTest false "a cancelled task does not get past a wait for an event that is already set" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "throughSetEvent") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "takeTicket" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "takeTicket" ((PVar "slot") (PVar "turn")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EVar "awaitHandOff") (ELam (PWild) (EApp (EVar "isSome") (EUnOp "!" (EVar "slot"))))) (EListLit (EApp (EVar "waitEvent") (EVar "turn")))) (ELam (PWild) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EUnOp "!" (EVar "slot")))))))
(DTypeSig false "ticketThenWait" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))
(DFunDef false "ticketThenWait" ((PVar "log") (PVar "slot") (PVar "turn")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "takeTicket") (EVar "slot")) (EVar "turn"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "took ticket ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "n")))) (ELit (LString ""))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the next wait")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "n")))))))))))
(DTypeSig false "wakeAndCancel" (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))))
(DFunDef false "wakeAndCancel" ((PVar "owner") (PVar "n") (PVar "served") (PVar "slot") (PVar "turn") (PVar "stop")) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EBinOp "*" (ELit (LInt 2)) (EVar "n")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EIf (EVar "served") (EApp (EVar "Some") (ELit (LInt 7))) (EVar "None")))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "turn"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop"))))))))))
(DTypeSig false "handOff" (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "handOff" ((PVar "served")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "turn") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "slot") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wakeAndCancel") (EVar "owner")) (ELit (LInt 5))) (EVar "served")) (EVar "slot")) (EVar "turn")) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "ticketThenWait") (EVar "log")) (EVar "slot")) (EVar "turn"))))))))) (DoExpr (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))
(DTest false "a task served in the step it is cancelled in takes what it was handed, and ends at its next operation" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "took ticket 7"))))) (EApp (EVar "handOff") (EVar "True"))))
(DTest false "a task woken in the step it is cancelled in with nothing handed to it ends at that wait" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (EApp (EVar "handOff") (EVar "False"))))
(DTypeSig false "ticks" (TyFun (TyCon "Event") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "ticks" ((PVar "quit") (PVar "n")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 1000))) (EApp (EVar "deferPure") (EVar "n")) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "quit"))))) (ELam (PWild) (EApp (EApp (EVar "ticks") (EVar "quit")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))
(DTest false "a task that waits in a loop on the event that cancels it is cancelled all the same" (EBlock (DoLet false false (PVar "quit") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 3))) (EVar "quit"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "quit"))) (EApp (EApp (EVar "ticks") (EVar "quit")) (ELit (LInt 0)))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "answer")))))
(DTypeSig false "spin" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "spin" (PWild) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spin") (ELit LUnit)))))
(DTest false "a task that only yields ends at a yield once it is cancelled" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "spin") (ELit LUnit))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "answer")))))
(DTypeSig false "produce" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "produce" ((PVar "ch") (PVar "most")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">" (EVar "k") (EVar "most")) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "k"))) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))))) (EApp (EVar "go") (ELit (LInt 1)))))
(DTypeSig false "consume" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "consume" ((PVar "ch") (PVar "most")) (ELetGroup ((lgb "go" (clause ((PVar "taken")) (EIf (EBinOp ">=" (EVar "taken") (EVar "most")) (EApp (EVar "deferPure") (EVar "taken")) (EApp (EApp (EVar "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "taken") (ELit (LInt 1)))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "pipeline" (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "pipeline" ((PVar "owner") (PVar "most")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "produce") (EVar "ch")) (EVar "most")))) (ELam (PWild) (EApp (EApp (EVar "consume") (EVar "ch")) (EVar "most")))))))
(DTypeSig false "repeated" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "repeated" ((PVar "most") (PVar "step")) (ELetGroup ((lgb "go" (clause ((PVar "ran")) (EIf (EBinOp ">=" (EVar "ran") (EVar "most")) (EApp (EVar "deferPure") (EVar "ran")) (EApp (EApp (EVar "deferThen") (EVar "step")) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "ran") (ELit (LInt 1)))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "cutLoop" (TyFun (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "cutLoop" ((PVar "loop")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 20))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EVar "loop"))))))))))
(DTest false "two cancelled tasks that serve each other's waits both end" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "cutLoop") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "pipeline") (EVar "owner")) (ELit (LInt 20000))))))))
(DTest false "a cancelled task whose waits are served at once ends at the next one all the same" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EVar "None") (EVar "None"))) (EListLit (EApp (EVar "cutLoop") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "deferPure") (ELit (LInt 1))))) (EVar "await")))))) (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EVar "concurrent") (EListLit (EApp (EVar "deferPure") (ELit (LInt 1))) (EApp (EVar "deferPure") (ELit (LInt 2))))))) (EApp (EVar "cutLoop") (EApp (EApp (EVar "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "deferPure") (ELit (LInt 1)))))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTest false "an operation begun by a cancelled task does not start: nothing is taken, sent or entered" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "full")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "fill") (EVar "full")) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "roomy")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "deferPure") (ELit (LInt 1))))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "Channel.recv") (EVar "full")))) (ELam ((PVar "received")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "Channel.send") (EVar "roomy")) (ELit (LInt 9))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inside the permit")))))) (ELam ((PVar "entered")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "await") (EVar "done")))) (ELam ((PVar "awaited")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "join") (EVar "done")))) (ELam ((PVar "joined")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "checkpoint") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "past the checkpoint")))))) (ELam ((PVar "checked")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "full"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "roomy"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "drainInto") (EListLit)) (EVar "full"))) (ELam ((PVar "kept")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "drainInto") (EListLit)) (EVar "roomy"))) (ELam ((PVar "arrived")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the permit is free"))))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EListLit (EApp (EVar "isSome") (EVar "received")) (EApp (EVar "isSome") (EVar "sent")) (EApp (EVar "isSome") (EVar "entered")) (EApp (EVar "isSome") (EVar "awaited")) (EApp (EVar "isSome") (EVar "joined")) (EApp (EVar "isSome") (EVar "checked"))) (EApp (EVar "finished") (EVar "done")) (EApp (EVar "sort") (EVar "kept")) (EVar "arrived"))))))))))))))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EListLit (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False")) (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit)) (EListLit (ELit (LString "the permit is free"))))) (ETuple (EVar "seen") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "visitor" (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "visitor" ((PVar "gate") (PVar "slot") (PVar "back")) (EApp (EApp (EApp (EVar "awaitHandOff") (ELam (PWild) (EApp (EVar "isSome") (EUnOp "!" (EVar "slot"))))) (EListLit (EApp (EVar "waitEvent") (EVar "gate")))) (ELam (PWild) (EMatch (EUnOp "!" (EVar "slot")) (arm (PCon "Some" (PVar "n")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EVar "None"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "back")) (EBinOp "+" (EUnOp "!" (EVar "back")) (EVar "n")))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "openAndCancel" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int")))) (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyCon "Unit")))))
(DFunDef false "openAndCancel" ((PVar "slots") (PVar "gate") (PVar "stop")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "slot")) (EApp (EApp (EVar "$setRef") (EVar "slot")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EVar "slots"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "gate"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop")))))
(DTest false "every task served through one event goes on, though all are cancelled in the step that serves them" (EBlock (DoLet false false (PVar "gate") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "back") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "slots") (EListLit (EApp (EVar "Ref") (EVar "None")) (EApp (EVar "Ref") (EVar "None")) (EApp (EVar "Ref") (EVar "None")))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 20)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EApp (EVar "openAndCancel") (EVar "slots")) (EVar "gate")) (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "concurrent") (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (EApp (EApp (EApp (EVar "visitor") (EVar "gate")) (EVar "slot")) (EVar "back")))) (EVar "slots")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (ELit (LInt 3)))) (ETuple (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EVar "answer")) (EUnOp "!" (EVar "back")))))))
(DTypeSig false "taker" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "taker" ((PVar "log") (PVar "t") (PVar "name")) (EApp (EApp (EVar "deferThen") (EApp (EVar "await") (EVar "t"))) (ELam ((PVar "v")) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " took "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "v")))) (ELit (LString "")))))))
(DTypeSig false "answering" (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "answering" ((PVar "gate") (PVar "stop")) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "gate"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop"))) (DoExpr (ELit (LInt 42)))))))))
(DTypeSig false "awaitedByAll" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "awaitedByAll" ((PVar "owner") (PVar "log") (PVar "gate") (PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "a"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "b"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "c"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 10)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "gate"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "the region's task"))))))))))))))
(DTest false "tasks that await a task that finishes as they are cancelled end at the wait, and its value stays with it" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "gate") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "answering") (EVar "gate")) (EVar "stop")))) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EApp (EApp (EVar "awaitedByAll") (EVar "inner")) (EVar "log")) (EVar "gate")) (EVar "t")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "t"))) (ELam ((PVar "kept")) (EApp (EVar "deferPure") (ETuple (EVar "answer") (EVar "kept"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (ELit (LInt 42))) (EListLit))) (ETuple (EVar "seen") (EApp (EVar "sort") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "closesAtEnd" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "closesAtEnd" ((PVar "ch")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EVar "Channel.close") (EVar "ch"))))
(DTypeSig false "untilClosed" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "untilClosed" ((PVar "log") (PVar "ch")) (ELetGroup ((lgb "go" (clause (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Some" PWild) () (EApp (EVar "go") (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "end of stream")))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "sendsAndTells" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "sendsAndTells" ((PVar "log") (PVar "ch")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 9)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the send answered"))))))
(DTypeSig false "closedUnder" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "Option") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closedUnder" ((PVar "sender") (PVar "closerFirst")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "fill") (EVar "ch")) (EIf (EVar "sender") (EListLit (ELit (LInt 1))) (EListLit)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "deferPure") (EIf (EVar "sender") (EApp (EApp (EVar "sendsAndTells") (EVar "log")) (EVar "ch")) (EApp (EApp (EVar "untilClosed") (EVar "log")) (EVar "ch"))))) (ELam ((PVar "waiter")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 20))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EIf (EVar "closerFirst") (EApp (EVar "closesAtEnd") (EVar "ch")) (EVar "waiter")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EIf (EVar "closerFirst") (EVar "waiter") (EApp (EVar "closesAtEnd") (EVar "ch"))))) (ELam (PWild) (EApp (EVar "forever") (ELit LUnit))))))))))))))))))))) (DoExpr (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))
(DTest false "a channel closed by the finalizer of a cancelled task is not the end of the stream for a receiver cancelled with it" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "None") (EListLit)) (ETuple (EVar "None") (EListLit)))) (EListLit (EApp (EApp (EVar "closedUnder") (EVar "False")) (EVar "True")) (EApp (EApp (EVar "closedUnder") (EVar "False")) (EVar "False")))))
(DTest false "a channel closed by the finalizer of a cancelled task does not answer the send of a sender cancelled with it" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "None") (EListLit)) (ETuple (EVar "None") (EListLit)))) (EListLit (EApp (EApp (EVar "closedUnder") (EVar "True")) (EVar "True")) (EApp (EApp (EVar "closedUnder") (EVar "True")) (EVar "False")))))
(DTypeSig false "joinsAndTells" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "joinsAndTells" ((PVar "log") (PVar "t")) (EApp (EApp (EVar "deferThen") (EApp (EVar "join") (EVar "t"))) (ELam ((PVar "seen")) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "join answered ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "seen")))) (ELit (LString "")))))))
(DTypeSig false "joinedWithCaller" (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "Option") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "joinedWithCaller" ((PVar "joinInRegionTask")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 20))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "inner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))))) (ELam ((PVar "t")) (EIf (EVar "joinInRegionTask") (EApp (EApp (EVar "joinsAndTells") (EVar "log")) (EVar "t")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "joinsAndTells") (EVar "log")) (EVar "t")))) (ELam (PWild) (EApp (EVar "forever") (ELit LUnit)))))))))))))))) (DoExpr (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))
(DTest false "join on a task cancelled with its caller ends the caller there, and answers nothing" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "None") (EListLit)) (ETuple (EVar "None") (EListLit)))) (EListLit (EApp (EVar "joinedWithCaller") (EVar "True")) (EApp (EVar "joinedWithCaller") (EVar "False")))))
(DTypeSig false "slowly" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "slowly" ((PVar "step")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EVar "step"))))
(DTypeSig false "oneSided" (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "oneSided" ((PVar "cutSender")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EIf (EVar "cutSender") (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "consume") (EVar "ch")) (ELit (LInt 30000)))) (EApp (EApp (EVar "produce") (EVar "ch")) (ELit (LInt 30000)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 20))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EIf (EVar "cutSender") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EVar "slowly") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1))))) (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EVar "slowly") (EApp (EVar "Channel.recv") (EVar "ch"))))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer"))))))))))))))))))
(DTest false "a cancelled sender whose sends never wait ends at the next one, and so does a cancelled receiver" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EVar "None"))) (EListLit (EApp (EVar "oneSided") (EVar "True")) (EApp (EVar "oneSided") (EVar "False")))))
(DTest false "a region begun by a cancelled task does not start, and a cancelled task that loops over regions ends" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inside the region")))))) (ELam ((PVar "entered")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "timeout") (EApp (EVar "hours") (ELit (LInt 1)))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inside the timeout")))))) (ELam ((PVar "timed")) (EApp (EVar "deferPure") (ETuple (EApp (EVar "isSome") (EVar "entered")) (EApp (EVar "isSome") (EVar "timed")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "False") (EVar "False")) (EListLit) (EListLit (EVar "None") (EVar "None") (EVar "None")))) (ETuple (EVar "seen") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EListLit (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EVar "deferPure") (ELit (LInt 1)))))) (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "deferPure") (ELit LUnit)))))))) (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "shield") (EApp (EVar "yields") (ELit (LInt 1))))))))))))))))
(DTest false "concurrent and concurrentAtMost begun by a cancelled task start nothing, and loops over empty ones end" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "concurrent") (EListLit (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "a job of concurrent"))))))) (ELam ((PVar "all")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EListLit (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "a job of the pool"))))))) (ELam ((PVar "pooled")) (EApp (EVar "deferPure") (ETuple (EApp (EVar "isSome") (EVar "all")) (EApp (EVar "isSome") (EVar "pooled")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "False") (EVar "False")) (EListLit) (EListLit (EVar "None") (EVar "None")))) (ETuple (EVar "seen") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EListLit (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EVar "concurrent") (EApp (EApp (EVar "take") (ELit (LInt 0))) (EListLit (EApp (EVar "deferPure") (ELit (LInt 1)))))))) (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EApp (EApp (EVar "take") (ELit (LInt 0))) (EListLit (EApp (EVar "deferPure") (ELit (LInt 1))))))))))))))
(DTypeSig false "shieldedJob" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "shieldedJob" ((PVar "ran")) (EApp (EVar "shield") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 3)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "ran")) (EBinOp "+" (EUnOp "!" (EVar "ran")) (ELit (LInt 1))))))))))
(DTest false "the workers of concurrentAtMost take no job once they are cancelled, though no job can be cancelled" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "ran") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 20))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EVar "shieldedJob") (EVar "ran")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true)))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "True"))) (ETuple (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EVar "answer")) (EBinOp "<" (EUnOp "!" (EVar "ran")) (ELit (LInt 60))))))))
(DTypeSig false "twoStepFinalizers" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "twoStepFinalizers" ((PVar "log")) (EApp (EApp (EVar "finally") (EApp (EApp (EVar "finally") (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inner 1")))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inner 2"))))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "outer")))))
(DTypeSig false "cancelsAndGoesOn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "cancelsAndGoesOn" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 12)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other")))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other"))))))))))))
(DTest false "a finalizer of several steps lets other tasks run between them, and the one around it follows its last" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "cancelsAndGoesOn") (EVar "log")) (EVar "stop")))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "twoStepFinalizers") (EVar "log"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "other")) (ELit (LString "inner 1")) (ELit (LString "other")) (ELit (LString "inner 2")) (ELit (LString "outer")) (ELit (LString "other"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "timeout answers None once the time has run out, and Some before, without waiting the time out" (EBlock (DoLet false false (PVar "late") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "hours") (ELit (LInt 1))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1)))))))) (DoLet false false (PVar "early") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "hours") (ELit (LInt 1)))) (EApp (EVar "deferPure") (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 2))))) (ETuple (EVar "late") (EVar "early"))))))
(DTypeSig false "leavesBare" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "leavesBare" ((PVar "owner") (PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "afterWait") (EVar "log"))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 5))))))
(DTypeSig false "outlivesBare" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))
(DFunDef false "outlivesBare" ((PVar "owner") (PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "afterWait") (EVar "log"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 20)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 6))))))))))))
(DTest false "a region answers None when a task spawned inside was cut short, though its own task finished" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "waited") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "leavesBare") (EVar "inner")) (EVar "log"))))))))))) (DoLet false false (PVar "ranOn") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EVar "outlivesBare") (EVar "owner")) (EVar "log")) (EVar "stop"))))))) (DoLet false false (PVar "timed") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "sleep") (EApp (EVar "hours") (ELit (LInt 1)))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7)))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "None") (EVar "None")) (EListLit))) (ETuple (ETuple (EVar "waited") (EVar "ranOn") (EVar "timed")) (EUnOp "!" (EVar "log")))))))
(DTest false "a region whose trigger fires answers Some when its task and those it spawned still ran to their end" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 12)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the child finished"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 8)))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 8))) (EListLit (ELit (LString "the child finished"))))) (ETuple (EVar "answer") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "leavesChild" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "leavesChild" ((PVar "owner") (PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "child"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log")))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 5))))))
(DTest false "a task spawned inside a region is cancelled with it, and the region answers after that task has unwound" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "leavesChild") (EVar "inner")) (EVar "log")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open child")) (ELit (LString "close child")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "slowChild" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "slowChild" ((PVar "owner") (PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "open child")))) (ELam (PWild) (EApp (EVar "slowClose") (EVar "log")))) (ELam (PWild) (EApp (EVar "afterWait") (EVar "log"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 5))))))))
(DTest false "a cancelled region answers only after a task spawned inside has finished unwinding, however long that takes" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "slowChild") (EVar "inner")) (EVar "log")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open child")) (ELit (LString "close, three yields later")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "quickChild" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "quickChild" ((PVar "owner") (PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the child finished"))))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 6))))))
(DTest false "a region whose task has finished waits for the tasks spawned inside, and then answers Some" (EBlock (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "quickChild") (EVar "owner")) (EVar "log")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 6))) (EListLit (ELit (LString "the child finished")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "leavesTwo" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "leavesTwo" ((PVar "owner") (PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 10)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the short task ended"))))))) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 50)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the long task ended")))))))))
(DTest false "a region answers after the last of the tasks spawned inside has ended, not the first" (EBlock (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "leavesTwo") (EVar "owner")) (EVar "log")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit LUnit)) (EListLit (ELit (LString "the short task ended")) (ELit (LString "the long task ended")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "keepsHandle" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "Task") (TyCon "Int")))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "keepsHandle" ((PVar "owner") (PVar "cell")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "task")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 2))))))))))
(DTest false "join answers None for a task cancelled with its region, and Some for one that finished" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "keepsHandle") (EVar "inner")) (EVar "cell")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "the handle of the spawned task"))) (EUnOp "!" (EVar "cell")))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "join") (EVar "task"))) (ELam ((PVar "cancelled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "deferPure") (ELit (LInt 9))))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "join") (EVar "done"))) (ELam ((PVar "kept")) (EApp (EVar "deferPure") (ETuple (ETuple (EVar "cancelled") (EApp (EVar "wasCancelled") (EVar "task")) (EApp (EVar "finished") (EVar "task"))) (ETuple (EVar "kept") (EApp (EVar "wasCancelled") (EVar "done"))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "True") (EVar "None")) (ETuple (EApp (EVar "Some") (ELit (LInt 9))) (EVar "False")))) (EVar "seen")))))
(DTest false "a task that awaits tasks cancelled with it ends there, and each of them unwinds" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "both") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "concurrent") (EListLit (EApp (EApp (EApp (EVar "guarded") (ELit (LString "a"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "b"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log"))))))) (ELam ((PVar "all")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EListLit (EApp (EVar "afterWait") (EVar "log")) (EApp (EVar "afterWait") (EVar "log")) (EApp (EVar "afterWait") (EVar "log")))))) (ELam ((PVar "pooled")) (EApp (EVar "deferPure") (ETuple (EVar "all") (EVar "pooled"))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "None")) (EListLit (ELit (LString "open a")) (ELit (LString "open b")) (ELit (LString "close a")) (ELit (LString "close b"))))) (ETuple (EVar "both") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "closesBoth" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "closesBoth" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "concurrent") (EListLit (EApp (EApp (EVar "deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "closed one"))))) (EApp (EApp (EVar "deferThen") (EApp (EVar "yields") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "closed two")))))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "closed both"))))))
(DTest false "a finalizer may run tasks of its own, which are not cancelled either" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "open")))) (ELam (PWild) (EApp (EVar "closesBoth") (EVar "log")))) (ELam (PWild) (EApp (EVar "afterWait") (EVar "log"))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open")) (ELit (LString "closed one")) (ELit (LString "closed two")) (ELit (LString "closed both"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "shieldsChildren" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "shieldsChildren" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "shield") (EApp (EVar "concurrent") (EListLit (EApp (EApp (EVar "deferThen") (EApp (EVar "yields") (ELit (LInt 3)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))) (EApp (EApp (EVar "deferThen") (EApp (EVar "yields") (ELit (LInt 5)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 2))))))))) (ELam ((PVar "both")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "the shielded tasks answered ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "both")))) (ELit (LString ""))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 0))))))))))))
(DTest false "tasks spawned under a shield are shielded with it, and the region waits for them" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "shieldsChildren") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the shielded tasks answered [1, 2]"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "the tasks of a scope that a finalizer opens run to their end, and the region answers after them" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "work") (EApp (EApp (EVar "deferThen") (EApp (EVar "yields") (ELit (LInt 12)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the finalizer's task ended")))))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EVar "scope") (ELam ((PVar "own")) (EApp (EApp (EVar "Scope.spawn") (EVar "own")) (EVar "work"))))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the finalizer's task ended")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "slowClose" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "slowClose" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "close, three yields later"))))))
(DTest false "a finalizer may yield and wait, and is not cancelled itself" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "open")))) (ELam (PWild) (EApp (EVar "slowClose") (EVar "log")))) (ELam (PWild) (EApp (EVar "afterWait") (EVar "log"))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open")) (ELit (LString "close, three yields later"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a release is applied when it runs, so it sees what the use wrote" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false PWild (EApp (EVar "run") (EApp (EApp (EApp (EVar "bracket") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (ELit (LInt 0)))))) (ELam ((PVar "cell")) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "release sees ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EUnOp "!" (EVar "cell"))))) (ELit (LString "")))))) (ELam ((PVar "cell")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "cell")) (ELit (LInt 5))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "release sees 5")))) (EUnOp "!" (EVar "log"))))))
(DTypeSig false "threeDeep" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "threeDeep" ((PVar "log")) (EApp (EApp (EVar "finally") (EApp (EApp (EVar "onCancel") (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inner"))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "middle"))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "outer")))))
(DTypeSig false "slowRelease" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "slowRelease" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the release ran to its end"))))))))
(DTest false "a release that follows a finished task is not cancelled, though its region is by then" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EVar "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "slowRelease") (EVar "log")) (EVar "stop")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LString "the release ran to its end"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "the finalizers of a cancelled task follow one another with no other task in between" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other 1")))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other 2"))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "threeDeep") (EVar "log"))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "inner")) (ELit (LString "middle")) (ELit (LString "outer"))))) (ETuple (EVar "answer") (EApp (EApp (EVar "take") (ELit (LInt 3))) (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))))
(DTest false "a bracket cancelled while it acquires does not release" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "acquired")))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "released"))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1)))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "bracket releases once when its task finishes, after the task" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EApp (EVar "guarded") (ELit (LString "A"))) (EVar "log")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "use")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EListLit (ELit (LString "open A")) (ELit (LString "use")) (ELit (LString "close A"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "finally runs its cleanup on both ways out" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answers") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "finally") (EApp (EVar "deferPure") (ELit (LInt 1)))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after a finished task"))))) (ELam ((PVar "finished")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "finally") (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after a cancelled task")))))) (ELam ((PVar "cancelled")) (EApp (EVar "deferPure") (ETuple (EVar "finished") (EVar "cancelled"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LInt 1)) (EVar "None")) (EListLit (ELit (LString "after a finished task")) (ELit (LString "after a cancelled task"))))) (ETuple (EVar "answers") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "onCancel runs its cleanup for a cancelled task and not for a finished one" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answers") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "onCancel") (EApp (EVar "deferPure") (ELit (LInt 1)))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "undone: must not happen"))))) (ELam ((PVar "finished")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "onCancel") (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "undone")))))) (ELam ((PVar "cancelled")) (EApp (EVar "deferPure") (ETuple (EVar "finished") (EVar "cancelled"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LInt 1)) (EVar "None")) (EListLit (ELit (LString "undone"))))) (ETuple (EVar "answers") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "mustFinish" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "mustFinish" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the shielded task finished"))))))))
(DTypeSig false "shieldThenWait" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "shieldThenWait" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "shield") (EApp (EApp (EVar "mustFinish") (EVar "log")) (EVar "stop")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "still running after the shield")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the wait")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7))))))))))))
(DTest false "a shielded task runs to its end, and the cancellation takes the task at its next wait" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "shieldThenWait") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the shielded task finished")) (ELit (LString "still running after the shield"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DData Private "Mark" () ((variant "Open" (ConPos (TyCon "Int"))) (variant "Close" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Mark")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Open" (PVar "$der$a0")) (PCon "Open" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Close" (PVar "$der$a0")) (PCon "Close" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Mark")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Open" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Open ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Close" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Close ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "mark" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mark"))) (TyFun (TyCon "Mark") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "mark" ((PVar "log") (PVar "m")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "m") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "nested" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mark"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "nested" ((PVar "log") (PVar "depth")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "forever") (ELit LUnit)) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "mark") (EVar "log")) (EApp (EVar "Open") (EVar "depth")))) (ELam (PWild) (EApp (EApp (EVar "mark") (EVar "log")) (EApp (EVar "Close") (EVar "depth"))))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "nested") (EVar "log")) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))))))))
(DTypeSig false "wellNested" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mark")) (TyCon "Bool"))))
(DFunDef false "wellNested" ((PVar "open") (PList)) (EApp (EVar "isEmpty") (EVar "open")))
(DFunDef false "wellNested" ((PVar "open") (PCons (PCon "Open" (PVar "depth")) (PVar "rest"))) (EApp (EApp (EVar "wellNested") (EBinOp "::" (EVar "depth") (EVar "open"))) (EVar "rest")))
(DFunDef false "wellNested" ((PList) (PCons (PCon "Close" PWild) PWild)) (EVar "False"))
(DFunDef false "wellNested" ((PCons (PVar "top") (PVar "open")) (PCons (PCon "Close" (PVar "depth")) (PVar "rest"))) (EBinOp "&&" (EBinOp "==" (EVar "depth") (EVar "top")) (EApp (EApp (EVar "wellNested") (EVar "open")) (EVar "rest"))))
(DTypeSig false "unwoundAfter" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "unwoundAfter" ((PVar "n")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (EVar "n")) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "nested") (EVar "log")) (ELit (LInt 4)))))))))) (DoExpr (EBinOp "&&" (EApp (EVar "isNone") (EVar "answer")) (EApp (EApp (EVar "wellNested") (EListLit)) (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "wherever nested brackets are cancelled, each one opened is released, the last opened first" (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (EVar "unwoundAfter")) (ERangeList (ELit (LInt 0)) (ELit (LInt 24)) true))))
(DTypeSig false "holding" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "holding" ((PVar "log") (PVar "release")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A holds the permit")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A gives it back"))))))))
(DTest false "a task cancelled while it waits for a permit is passed over when the permit comes back" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "release") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "holding") (EVar "log")) (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B inside: must not happen")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "C inside"))))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "A holds the permit")) (ELit (LString "A gives it back")) (ELit (LString "C inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a permit that comes back passes over a task cancelled in the line, to the tasks behind it" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "release") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "holding") (EVar "log")) (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B inside: must not happen"))))))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "C inside")))))) (ELam ((PVar "third")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "D inside")))))) (ELam ((PVar "fourth")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "first"))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "third"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "fourth"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "A holds the permit")) (ELit (LString "A gives it back")) (ELit (LString "C inside")) (ELit (LString "D inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a task cancelled while it holds a permit gives it back" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "afterWait") (EVar "log"))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the next holder is inside"))))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the next holder is inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "permitIsFree" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "permitIsFree" ((PTuple (PVar "hold") (PVar "cut"))) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "giveUp") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EVar "isSome") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "idle") (EVar "hold"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "deferPure") (ELit LUnit))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 30))) (EVar "giveUp"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "giveUp"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "deferPure") (ELit LUnit)))))))))))))))))))))
(DTest false "a permit passed to a task as it is cancelled is not lost, whichever step each happens in" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "filter") (ELam ((PVar "at")) (EApp (EVar "not") (EApp (EVar "permitIsFree") (EVar "at"))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "hold")) (EApp (EApp (EVar "map") (ELam ((PVar "cut")) (ETuple (EVar "hold") (EVar "cut")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 14)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 14)) true)))))
(DTypeSig false "insideAfterCut" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "insideAfterCut" ((PTuple (PVar "cut") (PVar "wait"))) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "giveUp") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A")))) (ELam (PWild) (EApp (EVar "forever") (ELit LUnit))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (EVar "wait"))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B")))))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 30))) (EVar "giveUp"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "giveUp"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "C")))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))))))))))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))
(DTest false "a task waiting for a permit is not let in by the cancellation that takes the permit from its holder, and the permit goes on" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "filter") (ELam ((PVar "at")) (EBinOp "/=" (EApp (EVar "insideAfterCut") (EVar "at")) (EListLit (ELit (LString "A")) (ELit (LString "C")))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EVar "map") (ELam ((PVar "wait")) (ETuple (EVar "cut") (EVar "wait")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 12)) true)))) (ERangeList (ELit (LInt 20)) (ELit (LInt 40)) true)))))
(DTypeSig false "cutBehindAnother" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cutBehindAnother" ((PTuple (PVar "cut") (PVar "wait"))) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A in")))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 60)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A out")))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "C in")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "wait"))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B in")))))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))))))))))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))
(DTest false "a task cancelled while it waits behind another for a permit lets no task in beside the holder" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "filter") (ELam ((PVar "at")) (EBinOp "/=" (EApp (EVar "cutBehindAnother") (EVar "at")) (EListLit (ELit (LString "A in")) (ELit (LString "A out")) (ELit (LString "C in")))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EVar "map") (ELam ((PVar "wait")) (ETuple (EVar "cut") (EVar "wait")))) (ERangeList (ELit (LInt 8)) (ELit (LInt 14)) true)))) (ERangeList (ELit (LInt 18)) (ELit (LInt 40)) true)))))
(DTypeSig false "passedToTheNext" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "passedToTheNext" ((PTuple (PVar "cut") (PVar "wait"))) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "giveUp") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 200)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "giveUp")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "giveUp"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EBinOp "+" (EVar "wait") (ELit (LInt 6))))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "D")))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A")))) (ELam (PWild) (EApp (EVar "forever") (ELit LUnit))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (EVar "wait"))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B")))))))))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))))))))))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))
(DTest false "a permit passed to a task cancelled in the line reaches the task that waits behind it" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "filter") (ELam ((PVar "at")) (EBinOp "/=" (EApp (EVar "passedToTheNext") (EVar "at")) (EListLit (ELit (LString "A")) (ELit (LString "D")))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EVar "map") (ELam ((PVar "wait")) (ETuple (EVar "cut") (EVar "wait")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 12)) true)))) (ERangeList (ELit (LInt 30)) (ELit (LInt 50)) true)))))
(DTypeSig false "receiving" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "receiving" ((PVar "ch")) (EApp (EApp (EVar "deferMap") (EVar "optionToList")) (EApp (EVar "Channel.recv") (EVar "ch"))))
(DTypeSig false "optionToList" (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "optionToList" ((PCon "Some" (PVar "a"))) (EListLit (EVar "a")))
(DFunDef false "optionToList" ((PCon "None")) (EListLit))
(DTypeSig false "sending" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "sending" ((PVar "ch")) (EApp (EApp (EVar "deferMap") (EVar "sentValue")) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 7)))))
(DTypeSig false "sentValue" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "sentValue" ((PCon "Ok" PWild)) (EListLit (ELit (LInt 7))))
(DFunDef false "sentValue" ((PCon "Err" PWild)) (EListLit))
(DTypeSig false "cuttable" (TyFun (TyCon "Bool") (TyFun (TyCon "Event") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "cuttable" ((PCon "False") PWild (PVar "task")) (EVar "task"))
(DFunDef false "cuttable" ((PCon "True") (PVar "stop") (PVar "task")) (EApp (EApp (EVar "deferMap") (EApp (EVar "optionOr") (EListLit))) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EVar "task"))))
(DTypeSig false "fill" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "fill" ((PVar "ch") (PVar "values")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "queued") (PVar "v")) (EApp (EApp (EVar "deferThen") (EVar "queued")) (ELam (PWild) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "v"))))))) (EApp (EVar "deferPure") (ELit LUnit))) (EVar "values")))
(DTypeSig false "drainInto" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "drainInto" ((PVar "seen") (PVar "ch")) (EApp (EApp (EVar "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (EApp (EApp (EVar "more") (EVar "seen")) (EVar "ch"))))
(DTypeSig false "more" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "more" ((PVar "seen") PWild (PCon "None")) (EApp (EVar "deferPure") (EVar "seen")))
(DFunDef false "more" ((PVar "seen") (PVar "ch") (PCon "Some" (PVar "v"))) (EApp (EApp (EVar "drainInto") (EBinOp "::" (EVar "v") (EVar "seen"))) (EVar "ch")))
(DTypeSig false "exchange" (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "exchange" ((PVar "cutReceiver") (PTuple (PVar "cap") (PVar "startR") (PVar "startS") (PVar "cut"))) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "filled") (EIf (EVar "cutReceiver") (EListLit) (ERangeList (ELit (LInt 1)) (EVar "cap") true))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (EVar "cap"))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "fill") (EVar "ch")) (EVar "filled"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "startR"))) (ELam (PWild) (EApp (EApp (EApp (EVar "cuttable") (EVar "cutReceiver")) (EVar "stop")) (EApp (EVar "receiving") (EVar "ch"))))))) (ELam ((PVar "r")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "startS"))) (ELam (PWild) (EApp (EApp (EApp (EVar "cuttable") (EApp (EVar "not") (EVar "cutReceiver"))) (EVar "stop")) (EApp (EVar "sending") (EVar "ch"))))))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (EVar "cut")) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EIf (EVar "cutReceiver") (EVar "r") (EVar "s")))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 16)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EIf (EVar "cutReceiver") (EVar "s") (EVar "r")))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "drainInto") (EListLit)) (EVar "ch"))) (ELam ((PVar "left")) (EApp (EVar "deferPure") (EIf (EVar "cutReceiver") (ETuple (EVar "second") (EApp (EVar "sort") (EBinOp "++" (EVar "first") (EVar "left")))) (ETuple (EApp (EVar "sort") (EBinOp "++" (EVar "filled") (EVar "first"))) (EApp (EVar "sort") (EBinOp "++" (EVar "second") (EVar "left"))))))))))))))))))))))))))))))))
(DTypeSig false "exchanges" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "exchanges" () (EApp (EApp (EVar "flatMap") (ELam ((PVar "cap")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EVar "cap") (EVar "a") (EVar "b") (EVar "c")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 15)) true)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))
(DTypeSig false "lost" (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lost" ((PVar "cutReceiver")) (EApp (EApp (EVar "filter") (ELam ((PVar "at")) (EMatch (EApp (EApp (EVar "exchange") (EVar "cutReceiver")) (EVar "at")) (arm (PTuple (PVar "sent") (PVar "arrived")) () (EBinOp "/=" (EVar "sent") (EVar "arrived")))))) (EVar "exchanges")))
(DTest false "whenever a receiver is cancelled, a value is sent exactly when it arrives" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "lost") (EVar "True"))))
(DTest false "whenever a sender is cancelled, a value is sent exactly when it arrives" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "lost") (EVar "False"))))
(DTest false "a receiver cancelled while it waits leaves the line, and the next value goes to the receiver after it" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "cancelled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "waiting")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 7)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "waiting"))) (ELam ((PVar "got")) (EApp (EVar "deferPure") (ETuple (EVar "cancelled") (EVar "got"))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))))) (EVar "seen")))))
(DTest false "a sender cancelled while it waits on a full channel leaves no value behind" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2))))) (ELam ((PVar "cancelled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "second")) (EApp (EVar "deferPure") (ETuple (EVar "cancelled") (EVar "first") (EVar "second"))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None"))) (EVar "seen")))))
(DTypeSig false "sentAround" (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "sentAround" ((PVar "n")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 8))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 7)))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 48)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "kept")) (EApp (EVar "deferPure") (ETuple (EVar "got") (EVar "kept")))))))))))))))))))))))
(DTypeSig false "deliveredOnce" (TyFun (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int"))) (TyCon "Bool")))
(DFunDef false "deliveredOnce" ((PTuple (PCon "Some" (PCon "Some" (PLit (LInt 7)))) (PCon "None"))) (EVar "True"))
(DFunDef false "deliveredOnce" ((PTuple (PCon "None") (PCon "Some" (PLit (LInt 7))))) (EVar "True"))
(DFunDef false "deliveredOnce" (PWild) (EVar "False"))
(DTest false "a value sent as its receiver is cancelled is delivered once, whichever step it is sent in" (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "map") (EVar "sentAround")) (ERangeList (ELit (LInt 0)) (ELit (LInt 48)) true))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (EVar "deliveredOnce")) (EVar "seen"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))))))) (EVar "seen"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 7)))) (EVar "None"))))) (EVar "seen"))))))))
(DTypeSig false "handsOver" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "handsOver" ((PVar "ch") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "Some") (ELit (LInt 0)))))))))
(DTest false "a receiver that a sender has served is not cancelled at that wait: it has the value" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "handsOver") (EVar "ch")) (EVar "stop"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EVar "deferPure") (EVar "got")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 5))))) (EVar "seen")))))
(DTypeSig false "spinning" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "spinning" (PWild) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spinning") (ELit LUnit)))))
(DTypeSig false "askedAsClosed" (TyFun (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "askedAsClosed" ((PVar "build") (PTuple (PVar "cut") (PVar "n") (PVar "m"))) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "build") (EVar "inner"))) (ELam ((PVar "pair")) (ELet false (PTuple (PVar "op") (PVar "fin")) (EVar "pair") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "m"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "spinning") (ELit LUnit))) (EVar "fin")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "op")) (ELam ((PVar "answer")) (EApp (EApp (EVar "note") (EVar "log")) (EVar "answer")))))))))))))))))))) (DoExpr (EUnOp "!" (EVar "log")))))
(DTypeSig false "turns" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "turns" () (EApp (EApp (EVar "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EVar "cut") (EVar "n") (EVar "m")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 14)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 24)) true)))
(DTypeSig false "answered" (TyFun (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "answered" ((PVar "build")) (EApp (EApp (EVar "filter") (ELam ((PVar "at")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "askedAsClosed") (EVar "build")) (EVar "at")))))) (EVar "turns")))
(DTypeSig false "fullThenClosed" (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "fullThenClosed" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 0)))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EApp (EApp (EVar "deferMap") (EVar "debug")) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (EApp (EVar "Channel.close") (EVar "ch")))))))))
(DTypeSig false "emptyThenClosed" (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "emptyThenClosed" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (ELet false (PVar "asked") (EAnnot (EApp (EVar "Channel.recv") (EVar "ch")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "Int")))) (EApp (EVar "deferPure") (ETuple (EApp (EApp (EVar "deferMap") (EVar "debug")) (EVar "asked")) (EApp (EVar "Channel.close") (EVar "ch"))))))))
(DTypeSig false "emptyThenLimitReached" (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "emptyThenLimitReached" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "limit")) (ELet false (PVar "asked") (EAnnot (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "limit"))) (EApp (EVar "Channel.recv") (EVar "ch"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))))) (EApp (EVar "deferPure") (ETuple (EApp (EApp (EVar "deferMap") (EVar "debug")) (EVar "asked")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "limit"))))))))))))
(DTypeSig false "joinedThenCancelled" (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "joinedThenCancelled" ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "spinning") (ELit LUnit)))) (ELam ((PVar "task")) (EApp (EVar "deferPure") (ETuple (EApp (EApp (EVar "deferMap") (EVar "debug")) (EApp (EVar "join") (EVar "task"))) (EApp (EVar "deferPure") (ELit LUnit)))))))
(DTest false "a send cancelled with the task that closes its channel does not answer that the channel closed" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "answered") (EVar "fullThenClosed"))))
(DTest false "a receive cancelled with the task that closes its channel does not answer the end of the stream" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "answered") (EVar "emptyThenClosed"))))
(DTest false "a receive cancelled with the task whose finalizer reaches its limit does not answer that the limit was reached" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "answered") (EVar "emptyThenLimitReached"))))
(DTest false "a join cancelled with the task it waits for does not answer that the task was cancelled" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "answered") (EVar "joinedThenCancelled"))))
(DTypeSig false "commitsAtEnd" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "commitsAtEnd" ((PVar "log") (PVar "ch")) (ELetGroup ((lgb "go" (clause (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Some" PWild) () (EApp (EVar "go") (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "committed")))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "produces" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "produces" ((PVar "ch") (PVar "k")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "k"))) (ELam (PWild) (EApp (EApp (EVar "produces") (EVar "ch")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))))
(DTypeSig false "stream" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stream" ((PTuple (PVar "cut") (PVar "n"))) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EApp (EVar "commitsAtEnd") (EVar "log")) (EVar "ch")))))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EApp (EVar "produces") (EVar "ch")) (ELit (LInt 0)))) (EApp (EVar "Channel.close") (EVar "ch")))))))))))))))) (DoExpr (EUnOp "!" (EVar "log")))))
(DTypeSig false "streams" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "streams" () (EApp (EApp (EVar "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "cut") (EVar "n")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 14)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 40)) true)))
(DTest false "a consumer cancelled with its producer does not commit: the close of a cancelled producer is not the end of the stream" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "filter") (ELam ((PVar "at")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EVar "stream") (EVar "at")))))) (EVar "streams"))))
(DTypeSig false "flagAfterWake" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "flagAfterWake" ((PTuple (PVar "cut") (PVar "k") (PVar "m"))) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "woken") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "closed") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "k"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "woken")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "m"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "spinning") (ELit LUnit))) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "closed")) (EVar "True"))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "woken"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "attempt") (ELam (PWild) (EUnOp "!" (EVar "closed"))))) (ELam ((PVar "seen")) (EApp (EApp (EVar "note") (EVar "log")) (EApp (EVar "debug") (EVar "seen")))))))))))))))))))) (DoExpr (EUnOp "!" (EVar "log")))))
(DTypeSig false "closedAfterWake" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "closedAfterWake" ((PTuple (PVar "cut") (PVar "k") (PVar "m"))) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "limit") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "k"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "limit")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "m"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "spinning") (ELit LUnit))) (EApp (EVar "Channel.close") (EVar "ch"))))))) (ELam (PWild) (ELet false (PVar "asked") (EAnnot (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "limit"))) (EApp (EVar "Channel.recv") (EVar "ch"))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))))) (EApp (EApp (EVar "$core.deferThen") (EVar "asked")) (ELam ((PVar "answer")) (EApp (EApp (EVar "note") (EVar "log")) (EApp (EVar "debug") (EVar "answer"))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyCon "Unit"))))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EUnOp "!" (EVar "log")))))
(DTypeSig false "wakes" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "wakes" () (EApp (EApp (EVar "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "k")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EVar "cut") (EVar "k") (EVar "m")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 3)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 16)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 16)) true)))
(DTest false "an attempt after a wake does not read what a finalizer of the task's own cancellation wrote" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "filter") (ELam ((PVar "at")) (EBinOp "==" (EApp (EVar "flagAfterWake") (EVar "at")) (EListLit (ELit (LString "True")))))) (EVar "wakes"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "any") (ELam ((PVar "at")) (EBinOp "==" (EApp (EVar "flagAfterWake") (EVar "at")) (EListLit (ELit (LString "False")))))) (EVar "wakes"))))))
(DTypeSig false "sawClosed" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "sawClosed" () (EListLit (EApp (EVar "debug") (EApp (EVar "Some") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DTypeSig false "sawLimit" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "sawLimit" () (EListLit (EApp (EVar "debug") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DTest false "a receive woken by its limit as its task is cancelled does not answer that the channel closed" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "filter") (ELam ((PVar "at")) (EBinOp "==" (EApp (EVar "closedAfterWake") (EVar "at")) (EVar "sawClosed")))) (EVar "wakes"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "any") (ELam ((PVar "at")) (EBinOp "==" (EApp (EVar "closedAfterWake") (EVar "at")) (EVar "sawLimit")))) (EVar "wakes"))))))
(DTypeSig false "awaitedLate" (TyFun (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyCon "Int")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "awaitedLate" ((PVar "limited")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EVar "limited") (EApp (EVar "await") (EVar "task"))))))))))
(DTypeSig false "underSetEvent" (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "underSetEvent" ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "reached")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "reached"))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "reached"))) (EVar "task")))))))
(DTest false "an await on a task that has finished answers under a limit reached before it began" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 7))))) (ETuple (EApp (EVar "run") (EApp (EVar "awaitedLate") (EApp (EVar "timeout") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000))))))) (EApp (EVar "run") (EApp (EVar "awaitedLate") (EVar "underSetEvent"))))))
(DTypeSig false "reachAndAnswer" (TyFun (TyCon "Event") (TyCon "Int")))
(DFunDef false "reachAndAnswer" ((PVar "limit")) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "limit"))) (DoExpr (ELit (LInt 7)))))
(DTest false "an await whose task ends in the step its limit is reached is cut, and the value is there for the next await" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "limit")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yields") (ELit (LInt 12)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "reachAndAnswer") (EVar "limit")))))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "limit"))) (EApp (EVar "await") (EVar "task")))) (ELam ((PVar "cut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam ((PVar "again")) (EApp (EVar "deferPure") (ETuple (EVar "cut") (EApp (EVar "finished") (EVar "task")) (EVar "again"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))) (ELit (LInt 7)))) (EApp (EVar "run") (EVar "prog"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "Task" false) (mem "await" false) (mem "attempt" false) (mem "awaitAny" false) (mem "awaitHandOff" false) (mem "bracket" false) (mem "checkpoint" false) (mem "concurrent" false) (mem "concurrentAtMost" false) (mem "finally" false) (mem "finished" false) (mem "liftIO" false) (mem "newEvent" false) (mem "newSemaphore" false) (mem "onCancel" false) (mem "run" false) (mem "setEventInPlace" false) (mem "shield" false) (mem "sleep" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false) (mem "wasCancelled" false) (mem "withPermit" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "channel") ((mem "Channel" false))))
(DUse false (UseAlias ("async" "channel") "Channel"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("async" "task") ((mem "join" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false) (mem "take" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("time" "duration") ((mem "hours" false) (mem "millis" false))))
(DTypeSig false "note" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "note" ((PVar "log") (PVar "s")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "s") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EMethodRef "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "yields" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yields" ((PVar "n")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "done") PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "done")) (ELam (PWild) (EVar "yield"))))) (EApp (EMethodRef "deferPure") (ELit LUnit))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTypeSig false "setAfter" (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "setAfter" ((PVar "owner") (PVar "n") (PVar "event")) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EBinOp "*" (ELit (LInt 2)) (EVar "n")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "event"))))))))
(DTypeSig false "forever" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "forever" (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never")))))))
(DTypeSig false "afterWait" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "afterWait" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the wait")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))))))
(DTypeSig false "guarded" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))
(DFunDef false "guarded" ((PVar "name") (PVar "log") (PVar "use")) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "open ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "close ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (ELam (PWild) (EVar "use"))))
(DTest false "until answers Some when the task finishes before the trigger" (EBlock (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7)))))))))))
(DTest false "a cancelled task ends at its wait: the finalizer runs and the code after the wait does not" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "A"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open A")) (ELit (LString "close A"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "innerRegion" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "innerRegion" ((PVar "log") (PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "B"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log"))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the inner region answered")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "answer"))))))))
(DTest false "cancelling the outer of two regions unwinds both, innermost first, and the inner one does not answer" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 8))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "A"))) (EVar "log")) (EApp (EApp (EVar "innerRegion") (EVar "log")) (EVar "never")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open A")) (ELit (LString "open B")) (ELit (LString "close B")) (ELit (LString "close A"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "outerGoesOn" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "outerGoesOn" ((PVar "owner") (PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "afterWait") (EVar "log")))) (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the outer region goes on")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "inner")))))))))
(DTest false "cancelling the inner of two regions leaves the outer one running" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EVar "outerGoesOn") (EVar "owner")) (EVar "log")) (EVar "stop"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EVar "None")) (EListLit (ELit (LString "the outer region goes on"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "goesOn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "goesOn" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "a")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "b")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "c")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 3))))))))))))))
(DTest false "a task that is running when it is cancelled goes on to its next wait" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "goesOn") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "a")) (ELit (LString "b"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "plainWait" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "plainWait" ((PVar "log") (PVar "ready")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "woke for what it waited for")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 4))))))))
(DTypeSig false "bothAfter" (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "bothAfter" ((PVar "owner") (PVar "n") (PVar "stop") (PVar "ready")) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EBinOp "*" (ELit (LInt 2)) (EVar "n")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "ready"))))))))))
(DTest false "a task whose wait is satisfied in the step it is cancelled in ends at that wait all the same" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "ready") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "bothAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop")) (EVar "ready"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "plainWait") (EVar "log")) (EVar "ready"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "throughSetEvent" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "throughSetEvent" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "ready")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "through the wait")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 4))))))))))))))))
(DTest false "a cancelled task does not get past a wait for an event that is already set" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "throughSetEvent") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "takeTicket" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "takeTicket" ((PVar "slot") (PVar "turn")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EVar "awaitHandOff") (ELam (PWild) (EApp (EVar "isSome") (EUnOp "!" (EVar "slot"))))) (EListLit (EApp (EVar "waitEvent") (EVar "turn")))) (ELam (PWild) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EUnOp "!" (EVar "slot")))))))
(DTypeSig false "ticketThenWait" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))
(DFunDef false "ticketThenWait" ((PVar "log") (PVar "slot") (PVar "turn")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "takeTicket") (EVar "slot")) (EVar "turn"))) (ELam ((PVar "n")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "took ticket ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "n")))) (ELit (LString ""))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the next wait")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "n")))))))))))
(DTypeSig false "wakeAndCancel" (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))))
(DFunDef false "wakeAndCancel" ((PVar "owner") (PVar "n") (PVar "served") (PVar "slot") (PVar "turn") (PVar "stop")) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EBinOp "*" (ELit (LInt 2)) (EVar "n")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EIf (EVar "served") (EApp (EVar "Some") (ELit (LInt 7))) (EVar "None")))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "turn"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop"))))))))))
(DTypeSig false "handOff" (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "handOff" ((PVar "served")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "turn") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "slot") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wakeAndCancel") (EVar "owner")) (ELit (LInt 5))) (EVar "served")) (EVar "slot")) (EVar "turn")) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "ticketThenWait") (EVar "log")) (EVar "slot")) (EVar "turn"))))))))) (DoExpr (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))
(DTest false "a task served in the step it is cancelled in takes what it was handed, and ends at its next operation" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "took ticket 7"))))) (EApp (EVar "handOff") (EVar "True"))))
(DTest false "a task woken in the step it is cancelled in with nothing handed to it ends at that wait" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (EApp (EVar "handOff") (EVar "False"))))
(DTypeSig false "ticks" (TyFun (TyCon "Event") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "ticks" ((PVar "quit") (PVar "n")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 1000))) (EApp (EMethodRef "deferPure") (EVar "n")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "quit"))))) (ELam (PWild) (EApp (EApp (EVar "ticks") (EVar "quit")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))
(DTest false "a task that waits in a loop on the event that cancels it is cancelled all the same" (EBlock (DoLet false false (PVar "quit") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 3))) (EVar "quit"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "quit"))) (EApp (EApp (EVar "ticks") (EVar "quit")) (ELit (LInt 0)))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "answer")))))
(DTypeSig false "spin" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "spin" (PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spin") (ELit LUnit)))))
(DTest false "a task that only yields ends at a yield once it is cancelled" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "spin") (ELit LUnit))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "answer")))))
(DTypeSig false "produce" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "produce" ((PVar "ch") (PVar "most")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">" (EVar "k") (EVar "most")) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "k"))) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))))) (EApp (EVar "go") (ELit (LInt 1)))))
(DTypeSig false "consume" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "consume" ((PVar "ch") (PVar "most")) (ELetGroup ((lgb "go" (clause ((PVar "taken")) (EIf (EBinOp ">=" (EVar "taken") (EVar "most")) (EApp (EMethodRef "deferPure") (EVar "taken")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "taken") (ELit (LInt 1)))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "pipeline" (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "pipeline" ((PVar "owner") (PVar "most")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "produce") (EVar "ch")) (EVar "most")))) (ELam (PWild) (EApp (EApp (EVar "consume") (EVar "ch")) (EVar "most")))))))
(DTypeSig false "repeated" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "repeated" ((PVar "most") (PVar "step")) (ELetGroup ((lgb "go" (clause ((PVar "ran")) (EIf (EBinOp ">=" (EVar "ran") (EVar "most")) (EApp (EMethodRef "deferPure") (EVar "ran")) (EApp (EApp (EMethodRef "deferThen") (EVar "step")) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "ran") (ELit (LInt 1)))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "cutLoop" (TyFun (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "cutLoop" ((PVar "loop")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 20))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EVar "loop"))))))))))
(DTest false "two cancelled tasks that serve each other's waits both end" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "cutLoop") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "pipeline") (EVar "owner")) (ELit (LInt 20000))))))))
(DTest false "a cancelled task whose waits are served at once ends at the next one all the same" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EVar "None") (EVar "None"))) (EListLit (EApp (EVar "cutLoop") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))) (EVar "await")))))) (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EVar "concurrent") (EListLit (EApp (EMethodRef "deferPure") (ELit (LInt 1))) (EApp (EMethodRef "deferPure") (ELit (LInt 2))))))) (EApp (EVar "cutLoop") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EMethodRef "deferPure") (ELit (LInt 1)))))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTest false "an operation begun by a cancelled task does not start: nothing is taken, sent or entered" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "full")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "fill") (EVar "full")) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "roomy")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "Channel.recv") (EVar "full")))) (ELam ((PVar "received")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "Channel.send") (EVar "roomy")) (ELit (LInt 9))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inside the permit")))))) (ELam ((PVar "entered")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "await") (EVar "done")))) (ELam ((PVar "awaited")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "join") (EVar "done")))) (ELam ((PVar "joined")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "checkpoint") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "past the checkpoint")))))) (ELam ((PVar "checked")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "full"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "roomy"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "drainInto") (EListLit)) (EVar "full"))) (ELam ((PVar "kept")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "drainInto") (EListLit)) (EVar "roomy"))) (ELam ((PVar "arrived")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the permit is free"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EListLit (EApp (EVar "isSome") (EVar "received")) (EApp (EVar "isSome") (EVar "sent")) (EApp (EVar "isSome") (EVar "entered")) (EApp (EVar "isSome") (EVar "awaited")) (EApp (EVar "isSome") (EVar "joined")) (EApp (EVar "isSome") (EVar "checked"))) (EApp (EVar "finished") (EVar "done")) (EApp (EVar "sort") (EVar "kept")) (EVar "arrived"))))))))))))))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EListLit (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False")) (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit)) (EListLit (ELit (LString "the permit is free"))))) (ETuple (EVar "seen") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "visitor" (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "visitor" ((PVar "gate") (PVar "slot") (PVar "back")) (EApp (EApp (EApp (EVar "awaitHandOff") (ELam (PWild) (EApp (EVar "isSome") (EUnOp "!" (EVar "slot"))))) (EListLit (EApp (EVar "waitEvent") (EVar "gate")))) (ELam (PWild) (EMatch (EUnOp "!" (EVar "slot")) (arm (PCon "Some" (PVar "n")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EVar "None"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "back")) (EBinOp "+" (EUnOp "!" (EVar "back")) (EVar "n")))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "openAndCancel" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int")))) (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyCon "Unit")))))
(DFunDef false "openAndCancel" ((PVar "slots") (PVar "gate") (PVar "stop")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "slot")) (EApp (EApp (EVar "$setRef") (EVar "slot")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EVar "slots"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "gate"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop")))))
(DTest false "every task served through one event goes on, though all are cancelled in the step that serves them" (EBlock (DoLet false false (PVar "gate") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "back") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "slots") (EListLit (EApp (EVar "Ref") (EVar "None")) (EApp (EVar "Ref") (EVar "None")) (EApp (EVar "Ref") (EVar "None")))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 20)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EApp (EVar "openAndCancel") (EVar "slots")) (EVar "gate")) (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "concurrent") (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (EApp (EApp (EApp (EVar "visitor") (EVar "gate")) (EVar "slot")) (EVar "back")))) (EVar "slots")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (ELit (LInt 3)))) (ETuple (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EVar "answer")) (EUnOp "!" (EVar "back")))))))
(DTypeSig false "taker" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "taker" ((PVar "log") (PVar "t") (PVar "name")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "await") (EVar "t"))) (ELam ((PVar "v")) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " took "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "v")))) (ELit (LString "")))))))
(DTypeSig false "answering" (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "answering" ((PVar "gate") (PVar "stop")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "gate"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop"))) (DoExpr (ELit (LInt 42)))))))))
(DTypeSig false "awaitedByAll" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "awaitedByAll" ((PVar "owner") (PVar "log") (PVar "gate") (PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "a"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "b"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "c"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 10)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "gate"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "the region's task"))))))))))))))
(DTest false "tasks that await a task that finishes as they are cancelled end at the wait, and its value stays with it" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "gate") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "answering") (EVar "gate")) (EVar "stop")))) (ELam ((PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EApp (EApp (EVar "awaitedByAll") (EVar "inner")) (EVar "log")) (EVar "gate")) (EVar "t")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "t"))) (ELam ((PVar "kept")) (EApp (EMethodRef "deferPure") (ETuple (EVar "answer") (EVar "kept"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (ELit (LInt 42))) (EListLit))) (ETuple (EVar "seen") (EApp (EVar "sort") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "closesAtEnd" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "closesAtEnd" ((PVar "ch")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EVar "Channel.close") (EVar "ch"))))
(DTypeSig false "untilClosed" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "untilClosed" ((PVar "log") (PVar "ch")) (ELetGroup ((lgb "go" (clause (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Some" PWild) () (EApp (EVar "go") (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "end of stream")))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "sendsAndTells" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "sendsAndTells" ((PVar "log") (PVar "ch")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 9)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the send answered"))))))
(DTypeSig false "closedUnder" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "Option") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "closedUnder" ((PVar "sender") (PVar "closerFirst")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "fill") (EVar "ch")) (EIf (EVar "sender") (EListLit (ELit (LInt 1))) (EListLit)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EMethodRef "deferPure") (EIf (EVar "sender") (EApp (EApp (EVar "sendsAndTells") (EVar "log")) (EVar "ch")) (EApp (EApp (EVar "untilClosed") (EVar "log")) (EVar "ch"))))) (ELam ((PVar "waiter")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 20))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EIf (EVar "closerFirst") (EApp (EVar "closesAtEnd") (EVar "ch")) (EVar "waiter")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EIf (EVar "closerFirst") (EVar "waiter") (EApp (EVar "closesAtEnd") (EVar "ch"))))) (ELam (PWild) (EApp (EVar "forever") (ELit LUnit))))))))))))))))))))) (DoExpr (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))
(DTest false "a channel closed by the finalizer of a cancelled task is not the end of the stream for a receiver cancelled with it" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "None") (EListLit)) (ETuple (EVar "None") (EListLit)))) (EListLit (EApp (EApp (EVar "closedUnder") (EVar "False")) (EVar "True")) (EApp (EApp (EVar "closedUnder") (EVar "False")) (EVar "False")))))
(DTest false "a channel closed by the finalizer of a cancelled task does not answer the send of a sender cancelled with it" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "None") (EListLit)) (ETuple (EVar "None") (EListLit)))) (EListLit (EApp (EApp (EVar "closedUnder") (EVar "True")) (EVar "True")) (EApp (EApp (EVar "closedUnder") (EVar "True")) (EVar "False")))))
(DTypeSig false "joinsAndTells" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "joinsAndTells" ((PVar "log") (PVar "t")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "join") (EVar "t"))) (ELam ((PVar "seen")) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "join answered ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "seen")))) (ELit (LString "")))))))
(DTypeSig false "joinedWithCaller" (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "Option") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "joinedWithCaller" ((PVar "joinInRegionTask")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 20))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "inner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))))) (ELam ((PVar "t")) (EIf (EVar "joinInRegionTask") (EApp (EApp (EVar "joinsAndTells") (EVar "log")) (EVar "t")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "joinsAndTells") (EVar "log")) (EVar "t")))) (ELam (PWild) (EApp (EVar "forever") (ELit LUnit)))))))))))))))) (DoExpr (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))
(DTest false "join on a task cancelled with its caller ends the caller there, and answers nothing" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "None") (EListLit)) (ETuple (EVar "None") (EListLit)))) (EListLit (EApp (EVar "joinedWithCaller") (EVar "True")) (EApp (EVar "joinedWithCaller") (EVar "False")))))
(DTypeSig false "slowly" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "slowly" ((PVar "step")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EVar "step"))))
(DTypeSig false "oneSided" (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "oneSided" ((PVar "cutSender")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EIf (EVar "cutSender") (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "consume") (EVar "ch")) (ELit (LInt 30000)))) (EApp (EApp (EVar "produce") (EVar "ch")) (ELit (LInt 30000)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 20))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EIf (EVar "cutSender") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EVar "slowly") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1))))) (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EVar "slowly") (EApp (EVar "Channel.recv") (EVar "ch"))))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer"))))))))))))))))))
(DTest false "a cancelled sender whose sends never wait ends at the next one, and so does a cancelled receiver" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EVar "None"))) (EListLit (EApp (EVar "oneSided") (EVar "True")) (EApp (EVar "oneSided") (EVar "False")))))
(DTest false "a region begun by a cancelled task does not start, and a cancelled task that loops over regions ends" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inside the region")))))) (ELam ((PVar "entered")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "timeout") (EApp (EVar "hours") (ELit (LInt 1)))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inside the timeout")))))) (ELam ((PVar "timed")) (EApp (EMethodRef "deferPure") (ETuple (EApp (EVar "isSome") (EVar "entered")) (EApp (EVar "isSome") (EVar "timed")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "False") (EVar "False")) (EListLit) (EListLit (EVar "None") (EVar "None") (EVar "None")))) (ETuple (EVar "seen") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EListLit (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EMethodRef "deferPure") (ELit (LInt 1)))))) (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))) (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "shield") (EApp (EVar "yields") (ELit (LInt 1))))))))))))))))
(DTest false "concurrent and concurrentAtMost begun by a cancelled task start nothing, and loops over empty ones end" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "concurrent") (EListLit (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "a job of concurrent"))))))) (ELam ((PVar "all")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EListLit (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "a job of the pool"))))))) (ELam ((PVar "pooled")) (EApp (EMethodRef "deferPure") (ETuple (EApp (EVar "isSome") (EDictApp "all")) (EApp (EVar "isSome") (EVar "pooled")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "False") (EVar "False")) (EListLit) (EListLit (EVar "None") (EVar "None")))) (ETuple (EVar "seen") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EListLit (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EVar "concurrent") (EApp (EApp (EVar "take") (ELit (LInt 0))) (EListLit (EApp (EMethodRef "deferPure") (ELit (LInt 1)))))))) (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EApp (EApp (EVar "take") (ELit (LInt 0))) (EListLit (EApp (EMethodRef "deferPure") (ELit (LInt 1))))))))))))))
(DTypeSig false "shieldedJob" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "shieldedJob" ((PVar "ran")) (EApp (EVar "shield") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 3)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "ran")) (EBinOp "+" (EUnOp "!" (EVar "ran")) (ELit (LInt 1))))))))))
(DTest false "the workers of concurrentAtMost take no job once they are cancelled, though no job can be cancelled" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "ran") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 20))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EVar "shieldedJob") (EVar "ran")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true)))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "True"))) (ETuple (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EVar "answer")) (EBinOp "<" (EUnOp "!" (EVar "ran")) (ELit (LInt 60))))))))
(DTypeSig false "twoStepFinalizers" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "twoStepFinalizers" ((PVar "log")) (EApp (EApp (EVar "finally") (EApp (EApp (EVar "finally") (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inner 1")))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inner 2"))))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "outer")))))
(DTypeSig false "cancelsAndGoesOn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "cancelsAndGoesOn" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 12)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other")))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other"))))))))))))
(DTest false "a finalizer of several steps lets other tasks run between them, and the one around it follows its last" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "cancelsAndGoesOn") (EVar "log")) (EVar "stop")))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "twoStepFinalizers") (EVar "log"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "other")) (ELit (LString "inner 1")) (ELit (LString "other")) (ELit (LString "inner 2")) (ELit (LString "outer")) (ELit (LString "other"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "timeout answers None once the time has run out, and Some before, without waiting the time out" (EBlock (DoLet false false (PVar "late") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "hours") (ELit (LInt 1))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1)))))))) (DoLet false false (PVar "early") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "hours") (ELit (LInt 1)))) (EApp (EMethodRef "deferPure") (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 2))))) (ETuple (EVar "late") (EVar "early"))))))
(DTypeSig false "leavesBare" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "leavesBare" ((PVar "owner") (PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "afterWait") (EVar "log"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 5))))))
(DTypeSig false "outlivesBare" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))
(DFunDef false "outlivesBare" ((PVar "owner") (PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "afterWait") (EVar "log"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 20)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 6))))))))))))
(DTest false "a region answers None when a task spawned inside was cut short, though its own task finished" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "waited") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "leavesBare") (EVar "inner")) (EVar "log"))))))))))) (DoLet false false (PVar "ranOn") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EVar "outlivesBare") (EVar "owner")) (EVar "log")) (EVar "stop"))))))) (DoLet false false (PVar "timed") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "sleep") (EApp (EVar "hours") (ELit (LInt 1)))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7)))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "None") (EVar "None")) (EListLit))) (ETuple (ETuple (EVar "waited") (EVar "ranOn") (EVar "timed")) (EUnOp "!" (EVar "log")))))))
(DTest false "a region whose trigger fires answers Some when its task and those it spawned still ran to their end" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 12)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the child finished"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 8)))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 8))) (EListLit (ELit (LString "the child finished"))))) (ETuple (EVar "answer") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "leavesChild" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "leavesChild" ((PVar "owner") (PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "child"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log")))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 5))))))
(DTest false "a task spawned inside a region is cancelled with it, and the region answers after that task has unwound" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "leavesChild") (EVar "inner")) (EVar "log")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open child")) (ELit (LString "close child")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "slowChild" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "slowChild" ((PVar "owner") (PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "open child")))) (ELam (PWild) (EApp (EVar "slowClose") (EVar "log")))) (ELam (PWild) (EApp (EVar "afterWait") (EVar "log"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 5))))))))
(DTest false "a cancelled region answers only after a task spawned inside has finished unwinding, however long that takes" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "slowChild") (EVar "inner")) (EVar "log")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open child")) (ELit (LString "close, three yields later")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "quickChild" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "quickChild" ((PVar "owner") (PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the child finished"))))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 6))))))
(DTest false "a region whose task has finished waits for the tasks spawned inside, and then answers Some" (EBlock (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "quickChild") (EVar "owner")) (EVar "log")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 6))) (EListLit (ELit (LString "the child finished")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "leavesTwo" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "leavesTwo" ((PVar "owner") (PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 10)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the short task ended"))))))) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 50)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the long task ended")))))))))
(DTest false "a region answers after the last of the tasks spawned inside has ended, not the first" (EBlock (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "leavesTwo") (EVar "owner")) (EVar "log")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit LUnit)) (EListLit (ELit (LString "the short task ended")) (ELit (LString "the long task ended")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "keepsHandle" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "Task") (TyCon "Int")))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "keepsHandle" ((PVar "owner") (PVar "cell")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "task")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 2))))))))))
(DTest false "join answers None for a task cancelled with its region, and Some for one that finished" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "keepsHandle") (EVar "inner")) (EVar "cell")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "the handle of the spawned task"))) (EUnOp "!" (EVar "cell")))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "join") (EVar "task"))) (ELam ((PVar "cancelled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EMethodRef "deferPure") (ELit (LInt 9))))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "join") (EVar "done"))) (ELam ((PVar "kept")) (EApp (EMethodRef "deferPure") (ETuple (ETuple (EVar "cancelled") (EApp (EVar "wasCancelled") (EVar "task")) (EApp (EVar "finished") (EVar "task"))) (ETuple (EVar "kept") (EApp (EVar "wasCancelled") (EVar "done"))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "True") (EVar "None")) (ETuple (EApp (EVar "Some") (ELit (LInt 9))) (EVar "False")))) (EVar "seen")))))
(DTest false "a task that awaits tasks cancelled with it ends there, and each of them unwinds" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "both") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "concurrent") (EListLit (EApp (EApp (EApp (EVar "guarded") (ELit (LString "a"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "b"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log"))))))) (ELam ((PVar "all")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EListLit (EApp (EVar "afterWait") (EVar "log")) (EApp (EVar "afterWait") (EVar "log")) (EApp (EVar "afterWait") (EVar "log")))))) (ELam ((PVar "pooled")) (EApp (EMethodRef "deferPure") (ETuple (EDictApp "all") (EVar "pooled"))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "None")) (EListLit (ELit (LString "open a")) (ELit (LString "open b")) (ELit (LString "close a")) (ELit (LString "close b"))))) (ETuple (EVar "both") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "closesBoth" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "closesBoth" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "concurrent") (EListLit (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "closed one"))))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yields") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "closed two")))))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "closed both"))))))
(DTest false "a finalizer may run tasks of its own, which are not cancelled either" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "open")))) (ELam (PWild) (EApp (EVar "closesBoth") (EVar "log")))) (ELam (PWild) (EApp (EVar "afterWait") (EVar "log"))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open")) (ELit (LString "closed one")) (ELit (LString "closed two")) (ELit (LString "closed both"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "shieldsChildren" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "shieldsChildren" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "shield") (EApp (EVar "concurrent") (EListLit (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yields") (ELit (LInt 3)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yields") (ELit (LInt 5)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 2))))))))) (ELam ((PVar "both")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "the shielded tasks answered ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "both")))) (ELit (LString ""))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 0))))))))))))
(DTest false "tasks spawned under a shield are shielded with it, and the region waits for them" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "shieldsChildren") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the shielded tasks answered [1, 2]"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "the tasks of a scope that a finalizer opens run to their end, and the region answers after them" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "work") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yields") (ELit (LInt 12)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the finalizer's task ended")))))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EVar "scope") (ELam ((PVar "own")) (EApp (EApp (EVar "Scope.spawn") (EVar "own")) (EVar "work"))))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the finalizer's task ended")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "slowClose" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "slowClose" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "close, three yields later"))))))
(DTest false "a finalizer may yield and wait, and is not cancelled itself" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "open")))) (ELam (PWild) (EApp (EVar "slowClose") (EVar "log")))) (ELam (PWild) (EApp (EVar "afterWait") (EVar "log"))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open")) (ELit (LString "close, three yields later"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a release is applied when it runs, so it sees what the use wrote" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false PWild (EApp (EVar "run") (EApp (EApp (EApp (EVar "bracket") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (ELit (LInt 0)))))) (ELam ((PVar "cell")) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "release sees ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EUnOp "!" (EVar "cell"))))) (ELit (LString "")))))) (ELam ((PVar "cell")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "cell")) (ELit (LInt 5))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "release sees 5")))) (EUnOp "!" (EVar "log"))))))
(DTypeSig false "threeDeep" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "threeDeep" ((PVar "log")) (EApp (EApp (EVar "finally") (EApp (EApp (EVar "onCancel") (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inner"))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "middle"))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "outer")))))
(DTypeSig false "slowRelease" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "slowRelease" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the release ran to its end"))))))))
(DTest false "a release that follows a finished task is not cancelled, though its region is by then" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EMethodRef "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "slowRelease") (EVar "log")) (EVar "stop")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LString "the release ran to its end"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "the finalizers of a cancelled task follow one another with no other task in between" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other 1")))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other 2"))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "threeDeep") (EVar "log"))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "inner")) (ELit (LString "middle")) (ELit (LString "outer"))))) (ETuple (EVar "answer") (EApp (EApp (EVar "take") (ELit (LInt 3))) (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))))
(DTest false "a bracket cancelled while it acquires does not release" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "acquired")))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "released"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1)))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "bracket releases once when its task finishes, after the task" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EApp (EVar "guarded") (ELit (LString "A"))) (EVar "log")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "use")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EListLit (ELit (LString "open A")) (ELit (LString "use")) (ELit (LString "close A"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "finally runs its cleanup on both ways out" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answers") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "finally") (EApp (EMethodRef "deferPure") (ELit (LInt 1)))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after a finished task"))))) (ELam ((PVar "finished")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "finally") (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after a cancelled task")))))) (ELam ((PVar "cancelled")) (EApp (EMethodRef "deferPure") (ETuple (EVar "finished") (EVar "cancelled"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LInt 1)) (EVar "None")) (EListLit (ELit (LString "after a finished task")) (ELit (LString "after a cancelled task"))))) (ETuple (EVar "answers") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "onCancel runs its cleanup for a cancelled task and not for a finished one" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answers") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "onCancel") (EApp (EMethodRef "deferPure") (ELit (LInt 1)))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "undone: must not happen"))))) (ELam ((PVar "finished")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "onCancel") (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "undone")))))) (ELam ((PVar "cancelled")) (EApp (EMethodRef "deferPure") (ETuple (EVar "finished") (EVar "cancelled"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LInt 1)) (EVar "None")) (EListLit (ELit (LString "undone"))))) (ETuple (EVar "answers") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "mustFinish" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "mustFinish" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the shielded task finished"))))))))
(DTypeSig false "shieldThenWait" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "shieldThenWait" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "shield") (EApp (EApp (EVar "mustFinish") (EVar "log")) (EVar "stop")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "still running after the shield")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the wait")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))))))))))
(DTest false "a shielded task runs to its end, and the cancellation takes the task at its next wait" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "shieldThenWait") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the shielded task finished")) (ELit (LString "still running after the shield"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DData Private "Mark" () ((variant "Open" (ConPos (TyCon "Int"))) (variant "Close" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Mark")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Open" (PVar "$der$a0")) (PCon "Open" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Close" (PVar "$der$a0")) (PCon "Close" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Mark")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Open" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Open ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Close" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Close ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "mark" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mark"))) (TyFun (TyCon "Mark") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "mark" ((PVar "log") (PVar "m")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "m") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "nested" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mark"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "nested" ((PVar "log") (PVar "depth")) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "forever") (ELit LUnit)) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "mark") (EVar "log")) (EApp (EVar "Open") (EVar "depth")))) (ELam (PWild) (EApp (EApp (EVar "mark") (EVar "log")) (EApp (EVar "Close") (EVar "depth"))))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "nested") (EVar "log")) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))))))))
(DTypeSig false "wellNested" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mark")) (TyCon "Bool"))))
(DFunDef false "wellNested" ((PVar "open") (PList)) (EApp (EMethodRef "isEmpty") (EVar "open")))
(DFunDef false "wellNested" ((PVar "open") (PCons (PCon "Open" (PVar "depth")) (PVar "rest"))) (EApp (EApp (EVar "wellNested") (EBinOp "::" (EVar "depth") (EVar "open"))) (EVar "rest")))
(DFunDef false "wellNested" ((PList) (PCons (PCon "Close" PWild) PWild)) (EVar "False"))
(DFunDef false "wellNested" ((PCons (PVar "top") (PVar "open")) (PCons (PCon "Close" (PVar "depth")) (PVar "rest"))) (EBinOp "&&" (EBinOp "==" (EVar "depth") (EVar "top")) (EApp (EApp (EVar "wellNested") (EVar "open")) (EVar "rest"))))
(DTypeSig false "unwoundAfter" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "unwoundAfter" ((PVar "n")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (EVar "n")) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "nested") (EVar "log")) (ELit (LInt 4)))))))))) (DoExpr (EBinOp "&&" (EApp (EVar "isNone") (EVar "answer")) (EApp (EApp (EVar "wellNested") (EListLit)) (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "wherever nested brackets are cancelled, each one opened is released, the last opened first" (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (EVar "unwoundAfter")) (ERangeList (ELit (LInt 0)) (ELit (LInt 24)) true))))
(DTypeSig false "holding" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "holding" ((PVar "log") (PVar "release")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A holds the permit")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A gives it back"))))))))
(DTest false "a task cancelled while it waits for a permit is passed over when the permit comes back" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "release") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "holding") (EVar "log")) (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B inside: must not happen")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "C inside"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "A holds the permit")) (ELit (LString "A gives it back")) (ELit (LString "C inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a permit that comes back passes over a task cancelled in the line, to the tasks behind it" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "release") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "holding") (EVar "log")) (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B inside: must not happen"))))))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "C inside")))))) (ELam ((PVar "third")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "D inside")))))) (ELam ((PVar "fourth")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "first"))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "third"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "fourth"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "A holds the permit")) (ELit (LString "A gives it back")) (ELit (LString "C inside")) (ELit (LString "D inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a task cancelled while it holds a permit gives it back" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "afterWait") (EVar "log"))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the next holder is inside"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the next holder is inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "permitIsFree" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "permitIsFree" ((PTuple (PVar "hold") (PVar "cut"))) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "giveUp") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EVar "isSome") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "idle") (EVar "hold"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EMethodRef "deferPure") (ELit LUnit))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 30))) (EVar "giveUp"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "giveUp"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))))))))))))))))
(DTest false "a permit passed to a task as it is cancelled is not lost, whichever step each happens in" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "at")) (EApp (EVar "not") (EApp (EVar "permitIsFree") (EVar "at"))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "hold")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "cut")) (ETuple (EVar "hold") (EVar "cut")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 14)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 14)) true)))))
(DTypeSig false "insideAfterCut" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "insideAfterCut" ((PTuple (PVar "cut") (PVar "wait"))) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "giveUp") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A")))) (ELam (PWild) (EApp (EVar "forever") (ELit LUnit))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (EVar "wait"))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B")))))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 30))) (EVar "giveUp"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "giveUp"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "C")))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))))))))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))
(DTest false "a task waiting for a permit is not let in by the cancellation that takes the permit from its holder, and the permit goes on" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "at")) (EBinOp "/=" (EApp (EVar "insideAfterCut") (EVar "at")) (EListLit (ELit (LString "A")) (ELit (LString "C")))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "wait")) (ETuple (EVar "cut") (EVar "wait")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 12)) true)))) (ERangeList (ELit (LInt 20)) (ELit (LInt 40)) true)))))
(DTypeSig false "cutBehindAnother" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cutBehindAnother" ((PTuple (PVar "cut") (PVar "wait"))) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A in")))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 60)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A out")))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "C in")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "wait"))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B in")))))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))))))))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))
(DTest false "a task cancelled while it waits behind another for a permit lets no task in beside the holder" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "at")) (EBinOp "/=" (EApp (EVar "cutBehindAnother") (EVar "at")) (EListLit (ELit (LString "A in")) (ELit (LString "A out")) (ELit (LString "C in")))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "wait")) (ETuple (EVar "cut") (EVar "wait")))) (ERangeList (ELit (LInt 8)) (ELit (LInt 14)) true)))) (ERangeList (ELit (LInt 18)) (ELit (LInt 40)) true)))))
(DTypeSig false "passedToTheNext" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "passedToTheNext" ((PTuple (PVar "cut") (PVar "wait"))) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "giveUp") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 200)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "giveUp")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "giveUp"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EBinOp "+" (EVar "wait") (ELit (LInt 6))))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "D")))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A")))) (ELam (PWild) (EApp (EVar "forever") (ELit LUnit))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (EVar "wait"))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B")))))))))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))))))))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))
(DTest false "a permit passed to a task cancelled in the line reaches the task that waits behind it" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "at")) (EBinOp "/=" (EApp (EVar "passedToTheNext") (EVar "at")) (EListLit (ELit (LString "A")) (ELit (LString "D")))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "wait")) (ETuple (EVar "cut") (EVar "wait")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 12)) true)))) (ERangeList (ELit (LInt 30)) (ELit (LInt 50)) true)))))
(DTypeSig false "receiving" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "receiving" ((PVar "ch")) (EApp (EApp (EMethodRef "deferMap") (EVar "optionToList")) (EApp (EVar "Channel.recv") (EVar "ch"))))
(DTypeSig false "optionToList" (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "optionToList" ((PCon "Some" (PVar "a"))) (EListLit (EVar "a")))
(DFunDef false "optionToList" ((PCon "None")) (EListLit))
(DTypeSig false "sending" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "sending" ((PVar "ch")) (EApp (EApp (EMethodRef "deferMap") (EVar "sentValue")) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 7)))))
(DTypeSig false "sentValue" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "sentValue" ((PCon "Ok" PWild)) (EListLit (ELit (LInt 7))))
(DFunDef false "sentValue" ((PCon "Err" PWild)) (EListLit))
(DTypeSig false "cuttable" (TyFun (TyCon "Bool") (TyFun (TyCon "Event") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "cuttable" ((PCon "False") PWild (PVar "task")) (EVar "task"))
(DFunDef false "cuttable" ((PCon "True") (PVar "stop") (PVar "task")) (EApp (EApp (EMethodRef "deferMap") (EApp (EVar "optionOr") (EListLit))) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EVar "task"))))
(DTypeSig false "fill" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "fill" ((PVar "ch") (PVar "values")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "queued") (PVar "v")) (EApp (EApp (EMethodRef "deferThen") (EVar "queued")) (ELam (PWild) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "v"))))))) (EApp (EMethodRef "deferPure") (ELit LUnit))) (EVar "values")))
(DTypeSig false "drainInto" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "drainInto" ((PVar "seen") (PVar "ch")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (EApp (EApp (EVar "more") (EVar "seen")) (EVar "ch"))))
(DTypeSig false "more" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "more" ((PVar "seen") PWild (PCon "None")) (EApp (EMethodRef "deferPure") (EVar "seen")))
(DFunDef false "more" ((PVar "seen") (PVar "ch") (PCon "Some" (PVar "v"))) (EApp (EApp (EVar "drainInto") (EBinOp "::" (EVar "v") (EVar "seen"))) (EVar "ch")))
(DTypeSig false "exchange" (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "exchange" ((PVar "cutReceiver") (PTuple (PVar "cap") (PVar "startR") (PVar "startS") (PVar "cut"))) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "filled") (EIf (EVar "cutReceiver") (EListLit) (ERangeList (ELit (LInt 1)) (EVar "cap") true))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (EVar "cap"))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "fill") (EVar "ch")) (EVar "filled"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "startR"))) (ELam (PWild) (EApp (EApp (EApp (EVar "cuttable") (EVar "cutReceiver")) (EVar "stop")) (EApp (EVar "receiving") (EVar "ch"))))))) (ELam ((PVar "r")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "startS"))) (ELam (PWild) (EApp (EApp (EApp (EVar "cuttable") (EApp (EVar "not") (EVar "cutReceiver"))) (EVar "stop")) (EApp (EVar "sending") (EVar "ch"))))))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (EVar "cut")) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EIf (EVar "cutReceiver") (EVar "r") (EVar "s")))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 16)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EIf (EVar "cutReceiver") (EVar "s") (EVar "r")))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "drainInto") (EListLit)) (EVar "ch"))) (ELam ((PVar "left")) (EApp (EMethodRef "deferPure") (EIf (EVar "cutReceiver") (ETuple (EVar "second") (EApp (EVar "sort") (EBinOp "++" (EVar "first") (EVar "left")))) (ETuple (EApp (EVar "sort") (EBinOp "++" (EVar "filled") (EVar "first"))) (EApp (EVar "sort") (EBinOp "++" (EVar "second") (EVar "left"))))))))))))))))))))))))))))))))
(DTypeSig false "exchanges" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "exchanges" () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cap")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EVar "cap") (EVar "a") (EVar "b") (EVar "c")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 15)) true)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))
(DTypeSig false "lost" (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lost" ((PVar "cutReceiver")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "at")) (EMatch (EApp (EApp (EVar "exchange") (EVar "cutReceiver")) (EVar "at")) (arm (PTuple (PVar "sent") (PVar "arrived")) () (EBinOp "/=" (EVar "sent") (EVar "arrived")))))) (EVar "exchanges")))
(DTest false "whenever a receiver is cancelled, a value is sent exactly when it arrives" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "lost") (EVar "True"))))
(DTest false "whenever a sender is cancelled, a value is sent exactly when it arrives" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "lost") (EVar "False"))))
(DTest false "a receiver cancelled while it waits leaves the line, and the next value goes to the receiver after it" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "cancelled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "waiting")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 7)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "waiting"))) (ELam ((PVar "got")) (EApp (EMethodRef "deferPure") (ETuple (EVar "cancelled") (EVar "got"))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))))) (EVar "seen")))))
(DTest false "a sender cancelled while it waits on a full channel leaves no value behind" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2))))) (ELam ((PVar "cancelled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "second")) (EApp (EMethodRef "deferPure") (ETuple (EVar "cancelled") (EVar "first") (EVar "second"))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None"))) (EVar "seen")))))
(DTypeSig false "sentAround" (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "sentAround" ((PVar "n")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "setAfter") (EVar "owner")) (ELit (LInt 8))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 7)))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 48)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "kept")) (EApp (EMethodRef "deferPure") (ETuple (EVar "got") (EVar "kept")))))))))))))))))))))))
(DTypeSig false "deliveredOnce" (TyFun (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int"))) (TyCon "Bool")))
(DFunDef false "deliveredOnce" ((PTuple (PCon "Some" (PCon "Some" (PLit (LInt 7)))) (PCon "None"))) (EVar "True"))
(DFunDef false "deliveredOnce" ((PTuple (PCon "None") (PCon "Some" (PLit (LInt 7))))) (EVar "True"))
(DFunDef false "deliveredOnce" (PWild) (EVar "False"))
(DTest false "a value sent as its receiver is cancelled is delivered once, whichever step it is sent in" (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EMethodRef "map") (EVar "sentAround")) (ERangeList (ELit (LInt 0)) (ELit (LInt 48)) true))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (EVar "deliveredOnce")) (EVar "seen"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))))))) (EVar "seen"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 7)))) (EVar "None"))))) (EVar "seen"))))))))
(DTypeSig false "handsOver" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "handsOver" ((PVar "ch") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "Some") (ELit (LInt 0)))))))))
(DTest false "a receiver that a sender has served is not cancelled at that wait: it has the value" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "handsOver") (EVar "ch")) (EVar "stop"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EMethodRef "deferPure") (EVar "got")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 5))))) (EVar "seen")))))
(DTypeSig false "spinning" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "spinning" (PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spinning") (ELit LUnit)))))
(DTypeSig false "askedAsClosed" (TyFun (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "askedAsClosed" ((PVar "build") (PTuple (PVar "cut") (PVar "n") (PVar "m"))) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "build") (EVar "inner"))) (ELam ((PVar "pair")) (ELet false (PTuple (PVar "op") (PVar "fin")) (EVar "pair") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "m"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "spinning") (ELit LUnit))) (EVar "fin")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "op")) (ELam ((PVar "answer")) (EApp (EApp (EVar "note") (EVar "log")) (EVar "answer")))))))))))))))))))) (DoExpr (EUnOp "!" (EVar "log")))))
(DTypeSig false "turns" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "turns" () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EVar "cut") (EVar "n") (EVar "m")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 14)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 24)) true)))
(DTypeSig false "answered" (TyFun (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "answered" ((PVar "build")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "at")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "askedAsClosed") (EVar "build")) (EVar "at")))))) (EVar "turns")))
(DTypeSig false "fullThenClosed" (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "fullThenClosed" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 0)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EApp (EApp (EMethodRef "deferMap") (EMethodRef "debug")) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (EApp (EVar "Channel.close") (EVar "ch")))))))))
(DTypeSig false "emptyThenClosed" (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "emptyThenClosed" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (ELet false (PVar "asked") (EAnnot (EApp (EVar "Channel.recv") (EVar "ch")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "Int")))) (EApp (EMethodRef "deferPure") (ETuple (EApp (EApp (EMethodRef "deferMap") (EMethodRef "debug")) (EVar "asked")) (EApp (EVar "Channel.close") (EVar "ch"))))))))
(DTypeSig false "emptyThenLimitReached" (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "emptyThenLimitReached" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "limit")) (ELet false (PVar "asked") (EAnnot (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "limit"))) (EApp (EVar "Channel.recv") (EVar "ch"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))))) (EApp (EMethodRef "deferPure") (ETuple (EApp (EApp (EMethodRef "deferMap") (EMethodRef "debug")) (EVar "asked")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "limit"))))))))))))
(DTypeSig false "joinedThenCancelled" (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "joinedThenCancelled" ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "spinning") (ELit LUnit)))) (ELam ((PVar "task")) (EApp (EMethodRef "deferPure") (ETuple (EApp (EApp (EMethodRef "deferMap") (EMethodRef "debug")) (EApp (EVar "join") (EVar "task"))) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))
(DTest false "a send cancelled with the task that closes its channel does not answer that the channel closed" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "answered") (EVar "fullThenClosed"))))
(DTest false "a receive cancelled with the task that closes its channel does not answer the end of the stream" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "answered") (EVar "emptyThenClosed"))))
(DTest false "a receive cancelled with the task whose finalizer reaches its limit does not answer that the limit was reached" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "answered") (EVar "emptyThenLimitReached"))))
(DTest false "a join cancelled with the task it waits for does not answer that the task was cancelled" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "answered") (EVar "joinedThenCancelled"))))
(DTypeSig false "commitsAtEnd" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "commitsAtEnd" ((PVar "log") (PVar "ch")) (ELetGroup ((lgb "go" (clause (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Some" PWild) () (EApp (EVar "go") (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "committed")))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "produces" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "produces" ((PVar "ch") (PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "k"))) (ELam (PWild) (EApp (EApp (EVar "produces") (EVar "ch")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))))
(DTypeSig false "stream" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stream" ((PTuple (PVar "cut") (PVar "n"))) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EApp (EVar "commitsAtEnd") (EVar "log")) (EVar "ch")))))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EApp (EVar "produces") (EVar "ch")) (ELit (LInt 0)))) (EApp (EVar "Channel.close") (EVar "ch")))))))))))))))) (DoExpr (EUnOp "!" (EVar "log")))))
(DTypeSig false "streams" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "streams" () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "cut") (EVar "n")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 14)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 40)) true)))
(DTest false "a consumer cancelled with its producer does not commit: the close of a cancelled producer is not the end of the stream" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "at")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EVar "stream") (EVar "at")))))) (EVar "streams"))))
(DTypeSig false "flagAfterWake" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "flagAfterWake" ((PTuple (PVar "cut") (PVar "k") (PVar "m"))) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "woken") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "closed") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "k"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "woken")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "m"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "spinning") (ELit LUnit))) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "closed")) (EVar "True"))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "woken"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "attempt") (ELam (PWild) (EUnOp "!" (EVar "closed"))))) (ELam ((PVar "seen")) (EApp (EApp (EVar "note") (EVar "log")) (EApp (EMethodRef "debug") (EVar "seen")))))))))))))))))))) (DoExpr (EUnOp "!" (EVar "log")))))
(DTypeSig false "closedAfterWake" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "closedAfterWake" ((PTuple (PVar "cut") (PVar "k") (PVar "m"))) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "limit") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "k"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "limit")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "m"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "spinning") (ELit LUnit))) (EApp (EVar "Channel.close") (EVar "ch"))))))) (ELam (PWild) (ELet false (PVar "asked") (EAnnot (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "limit"))) (EApp (EVar "Channel.recv") (EVar "ch"))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))))) (EApp (EApp (EVar "$core.deferThen") (EVar "asked")) (ELam ((PVar "answer")) (EApp (EApp (EVar "note") (EVar "log")) (EApp (EMethodRef "debug") (EVar "answer"))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyCon "Unit"))))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EUnOp "!" (EVar "log")))))
(DTypeSig false "wakes" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "wakes" () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EVar "cut") (EVar "k") (EVar "m")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 3)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 16)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 16)) true)))
(DTest false "an attempt after a wake does not read what a finalizer of the task's own cancellation wrote" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "at")) (EBinOp "==" (EApp (EVar "flagAfterWake") (EVar "at")) (EListLit (ELit (LString "True")))))) (EVar "wakes"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "any") (ELam ((PVar "at")) (EBinOp "==" (EApp (EVar "flagAfterWake") (EVar "at")) (EListLit (ELit (LString "False")))))) (EVar "wakes"))))))
(DTypeSig false "sawClosed" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "sawClosed" () (EListLit (EApp (EMethodRef "debug") (EApp (EVar "Some") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DTypeSig false "sawLimit" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "sawLimit" () (EListLit (EApp (EMethodRef "debug") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DTest false "a receive woken by its limit as its task is cancelled does not answer that the channel closed" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "at")) (EBinOp "==" (EApp (EVar "closedAfterWake") (EVar "at")) (EVar "sawClosed")))) (EVar "wakes"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "any") (ELam ((PVar "at")) (EBinOp "==" (EApp (EVar "closedAfterWake") (EVar "at")) (EVar "sawLimit")))) (EVar "wakes"))))))
(DTypeSig false "awaitedLate" (TyFun (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyCon "Int")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "awaitedLate" ((PVar "limited")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EVar "limited") (EApp (EVar "await") (EVar "task"))))))))))
(DTypeSig false "underSetEvent" (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "underSetEvent" ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "reached")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "reached"))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "reached"))) (EVar "task")))))))
(DTest false "an await on a task that has finished answers under a limit reached before it began" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 7))))) (ETuple (EApp (EVar "run") (EApp (EVar "awaitedLate") (EApp (EVar "timeout") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000))))))) (EApp (EVar "run") (EApp (EVar "awaitedLate") (EVar "underSetEvent"))))))
(DTypeSig false "reachAndAnswer" (TyFun (TyCon "Event") (TyCon "Int")))
(DFunDef false "reachAndAnswer" ((PVar "limit")) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "limit"))) (DoExpr (ELit (LInt 7)))))
(DTest false "an await whose task ends in the step its limit is reached is cut, and the value is there for the next await" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "limit")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yields") (ELit (LInt 12)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "reachAndAnswer") (EVar "limit")))))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "limit"))) (EApp (EVar "await") (EVar "task")))) (ELam ((PVar "cut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam ((PVar "again")) (EApp (EMethodRef "deferPure") (ETuple (EVar "cut") (EApp (EVar "finished") (EVar "task")) (EVar "again"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))) (ELit (LInt 7)))) (EApp (EVar "run") (EVar "prog"))))))
