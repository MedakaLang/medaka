# META
source_lines=977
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
  awaitAny,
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
  spawn,
  spawnTask,
  timeout,
  until,
  waitEvent,
  wasCancelled,
  withPermit,
  yield,
}
import async.channel.{Channel}
import async.task.{join}
import list.{reverse, sort, take}
import test.{expectAll, expectEqual, expectTrue}
import time.duration.{hours, millis}

note : Ref (List String) -> String -> Async e Unit
note log s = liftIO (_ => log := s :: !log)

-- `n` steps that do nothing.  A bind is one step, where a `yield` and the
-- bind after it are two, so counting in these reaches every round of the
-- scheduler.  None of them is a place where a task is cancelled.
idle : Int -> Async e Unit
idle n =
  if n <= 0 then deferPure () else deferThen (deferPure ()) (_ => idle (n - 1))

-- `n` yields.  Each is a place where a cancelled task ends, so a task that
-- gets through them was not cancelled.
yields : Int -> Async e Unit
yields n = fold (done _ => deferThen done (_ => yield)) (deferPure ()) [1..=n]

-- Starts a task that sets `event` once the others have had `n` turns, two
-- steps each.
setAfter : Int -> Event -> Async e Unit
setAfter n event =
  spawn (deferThen (idle (2 * n)) (_ => liftIO (_ => setEventInPlace event)))

-- Parks on an event nothing sets.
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
  let answer = run (defer
    setAfter 5 stop
    until (waitEvent stop) (guarded "A" log (afterWait log)))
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
  let answer = run (defer
    setAfter 8 stop
    until (waitEvent stop) (guarded "A" log (innerRegion log never)))
  expectEqual
    (None, ["open A", "open B", "close B", "close A"])
    (answer, reverse !log)

outerGoesOn : Ref (List String) -> Event -> Async e (Option Int)
outerGoesOn log stop = defer
  setAfter 4 stop
  inner <- until (waitEvent stop) (afterWait log)
  note log "the outer region goes on"
  deferPure inner

test "cancelling the inner of two regions leaves the outer one running" =
  let stop = newEvent ()
  let never = newEvent ()
  let log = Ref []
  let answer = run (until (waitEvent never) (outerGoesOn log stop))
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

handedOver : Ref (List String) -> Event -> Async e Int
handedOver log ready = defer
  awaitAny [waitEvent ready]
  note log "woke for what it waited for"
  forever ()
  note log "after the next wait"
  deferPure 4

-- Cancels the region and sets `ready` in one step, after `n` turns.
bothAfter : Int -> Event -> Event -> Async e Unit
bothAfter n stop ready =
  spawn
    (deferThen (idle (2 * n)) (_ => liftIO (_ =>
      setEventInPlace stop
      setEventInPlace ready)))

test "a task handed what it waits for in the turn it is cancelled takes it, and ends at the wait after" =
  let stop = newEvent ()
  let ready = newEvent ()
  let log = Ref []
  let answer = run (defer
    bothAfter 5 stop ready
    until (waitEvent stop) (handedOver log ready))
  expectEqual (None, ["woke for what it waited for"]) (answer, reverse !log)

throughSetEvent : Ref (List String) -> Event -> Async e Int
throughSetEvent log stop = defer
  ready <- liftIO (_ => newEvent ())
  liftIO (_ => setEventInPlace ready)
  liftIO (_ => setEventInPlace stop)
  idle 6
  awaitAny [waitEvent ready]
  note log "through the wait once"
  awaitAny [waitEvent ready]
  note log "through it a second time"
  deferPure 4

test "a cancelled task goes on past a wait for an event that is set once, and ends at its second" =
  let stop = newEvent ()
  let log = Ref []
  let answer = run (until (waitEvent stop) (throughSetEvent log stop))
  expectEqual (None, ["through the wait once"]) (answer, reverse !log)

-- Waits on `quit` over and over, which is set for good once it is set.
ticks : Event -> Int -> Async e Int
ticks quit n =
  if n > 1000 then
    deferPure n
  else
    deferThen (awaitAny [waitEvent quit]) (_ => ticks quit (n + 1))

test "a task that waits in a loop on the event that cancels it is cancelled all the same" =
  let quit = newEvent ()
  let answer = run (defer
    setAfter 3 quit
    until (waitEvent quit) (ticks quit 0))
  expectEqual None answer

spin : Unit -> Async e Int
spin _ = deferThen yield (_ => spin ())

test "a task that only yields ends at a yield once it is cancelled" =
  let stop = newEvent ()
  let answer = run (defer
    setAfter 6 stop
    until (waitEvent stop) (spin ()))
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
pipeline : Int -> Async e Int
pipeline most = defer
  ch <- Channel.new 2
  spawn (produce ch most)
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
  run (defer
    setAfter 20 stop
    until (waitEvent stop) loop)

test "two cancelled tasks that serve each other's waits both end" =
  expectEqual None (cutLoop (pipeline 20000))

test "a cancelled task whose waits are served at once ends at the next one all the same" =
  expectEqual
    [None, None, None]
    [
      cutLoop (repeated 20000 (deferThen (spawnTask (deferPure 1)) await)),
      cutLoop (repeated 20000 (concurrent [deferPure 1, deferPure 2])),
      cutLoop
        (deferThen (newSemaphore 1) (sem =>
          repeated 20000 (withPermit sem (deferPure 1)))),
    ]

-- `operation` begun by a task that is already cancelled: the task cancels its
-- own region and takes steps enough for that to arrive, none of them a wait.
cancelledBefore : Async e a -> Async e (Option a)
cancelledBefore operation = defer
  stop <- liftIO (_ => newEvent ())
  until (waitEvent stop) (defer
    liftIO (_ => setEventInPlace stop)
    idle 6
    operation)

test "an operation begun by a cancelled task does not start: nothing is taken, sent or entered" =
  let log = Ref []
  let seen = run (defer
    full <- Channel.new 2
    fill full [1, 2]
    roomy <- Channel.new 2
    sem <- newSemaphore 1
    done <- spawnTask (deferPure 1)
    yields 2
    received <- cancelledBefore (Channel.recv full)
    sent <- cancelledBefore (Channel.send roomy 9)
    entered <- cancelledBefore (withPermit sem (note log "inside the permit"))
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
    ))
  expectEqual
    (
      ([False, False, False, False, False, False], Some 1, [1, 2], []),
      ["the permit is free"],
    )
    (seen, reverse !log)

-- Waits for `gate`, then puts back the ticket it finds in its slot.
visitor : Event -> Ref (Option Int) -> Ref Int -> Async e Unit
visitor gate slot back = defer
  awaitAny [waitEvent gate]
  liftIO (_ => match !slot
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

test "every task that waits on one event goes on when it is set as they are cancelled" =
  let gate = newEvent ()
  let stop = newEvent ()
  let back = Ref 0
  let slots = [Ref None, Ref None, Ref None]
  let answer = run (defer
    spawn
      (deferThen (idle 20) (_ => liftIO (_ => openAndCancel slots gate stop)))
    until
      (waitEvent stop)
      (concurrent (map (slot => visitor gate slot back) slots)))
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
-- the region is cancelled.
awaitedByAll : Ref (List String) -> Event -> Task Int -> Async e Unit
awaitedByAll log gate t = defer
  spawn (taker log t "a")
  spawn (taker log t "b")
  spawn (taker log t "c")
  idle 10
  liftIO (_ => setEventInPlace gate)
  taker log t "the region's task"

test "tasks that await one task all take its value when it finishes as they are cancelled" =
  let log = Ref []
  let stop = newEvent ()
  let gate = newEvent ()
  let answer = run (defer
    t <- spawnTask (answering gate stop)
    until (waitEvent stop) (awaitedByAll log gate t))
  expectEqual
    (
      Some (),
      ["a took 42", "b took 42", "c took 42", "the region's task took 42"],
    )
    (answer, sort !log)

test "timeout answers None once the time has run out, and Some before, without waiting the time out" =
  let late =
    run (timeout (millis 5) (deferThen (sleep (hours 1)) (_ => deferPure 1)))
  let early = run (timeout (hours 1) (deferPure 2))
  expectEqual (None, Some 2) (late, early)

-- ── tasks spawned inside a region ──────────────────────────────────────────

-- Finishes with 5 and leaves a task parked for good that has no finalizer, so
-- that task ends in the step it is cancelled in.
leavesBare : Ref (List String) -> Async e Int
leavesBare log = defer
  spawn (deferMap (_ => ()) (afterWait log))
  deferPure 5

-- The same, and the body runs on after the task it left was cancelled.
outlivesBare : Ref (List String) -> Event -> Async e Int
outlivesBare log stop = defer
  spawn (deferMap (_ => ()) (afterWait log))
  idle 3
  liftIO (_ => setEventInPlace stop)
  idle 20
  deferPure 6

test "a region answers None when a task spawned inside was cut short, though its own task finished" =
  let stop = newEvent ()
  let log = Ref []
  let waited = run (defer
    setAfter 6 stop
    until (waitEvent stop) (leavesBare log))
  let ranOn = run (until (waitEvent stop) (outlivesBare log stop))
  let timed =
    run
      (timeout
        (millis 5)
        (deferThen (spawn (sleep (hours 1))) (_ => deferPure 7)))
  expectEqual ((None, None, None), []) ((waited, ranOn, timed), !log)

test "a region whose trigger fires answers Some when its task and those it spawned still ran to their end" =
  let stop = newEvent ()
  let log = Ref []
  let answer =
    run
      (until (waitEvent stop) (defer
        spawn (deferThen (idle 12) (_ => note log "the child finished"))
        liftIO (_ => setEventInPlace stop)
        idle 6
        deferPure 8))
  expectEqual (Some 8, ["the child finished"]) (answer, !log)

leavesChild : Ref (List String) -> Async e Int
leavesChild log = defer
  spawn (deferMap (_ => ()) (guarded "child" log (afterWait log)))
  deferPure 5

test "a task spawned inside a region is cancelled with it, and the region answers after that task has unwound" =
  let stop = newEvent ()
  let log = Ref []
  let answer = run (defer
    setAfter 6 stop
    answer <- until (waitEvent stop) (leavesChild log)
    note log "the region answered"
    deferPure answer)
  expectEqual
    (None, ["open child", "close child", "the region answered"])
    (answer, reverse !log)

slowChild : Ref (List String) -> Async e Int
slowChild log = defer
  spawn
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
  let answer = run (defer
    setAfter 6 stop
    answer <- until (waitEvent stop) (slowChild log)
    note log "the region answered"
    deferPure answer)
  expectEqual
    (None, ["open child", "close, three yields later", "the region answered"])
    (answer, reverse !log)

quickChild : Ref (List String) -> Async e Int
quickChild log = defer
  spawn (deferThen (idle 6) (_ => note log "the child finished"))
  deferPure 6

test "a region whose task has finished waits for the tasks spawned inside, and then answers Some" =
  let never = newEvent ()
  let log = Ref []
  let answer = run (defer
    answer <- until (waitEvent never) (quickChild log)
    note log "the region answered"
    deferPure answer)
  expectEqual
    (Some 6, ["the child finished", "the region answered"])
    (answer, reverse !log)

keepsHandle : Ref (Option (Task Int)) -> Async e Int
keepsHandle cell = defer
  task <- spawnTask (deferThen (forever ()) (_ => deferPure 1))
  liftIO (_ => cell := Some task)
  forever ()
  deferPure 2

test "join answers None for a task cancelled with its region, and Some for one that finished" =
  let stop = newEvent ()
  let cell = Ref None
  let seen = run (defer
    setAfter 6 stop
    _ <- until (waitEvent stop) (keepsHandle cell)
    task <- liftIO (_ => optionOrPanic "the handle of the spawned task" !cell)
    cancelled <- join task
    done <- spawnTask (deferPure 9)
    kept <- join done
    deferPure (
      (cancelled, wasCancelled task, finished task),
      (kept, wasCancelled done),
    ))
  expectEqual ((None, True, None), (Some 9, False)) seen

test "a task that awaits tasks cancelled with it ends there, and each of them unwinds" =
  let stop = newEvent ()
  let log = Ref []
  let both = run (defer
    setAfter 6 stop
    all <- until
      (waitEvent stop)
      (concurrent [
        guarded "a" log (afterWait log),
        guarded "b" log (afterWait log),
      ])
    setAfter 6 stop
    pooled <- until
      (waitEvent stop)
      (concurrentAtMost 2 [afterWait log, afterWait log, afterWait log])
    deferPure (all, pooled))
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
  let answer = run (defer
    setAfter 5 stop
    until
      (waitEvent stop)
      (bracket (note log "open") (_ => closesBoth log) (_ => afterWait log)))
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

slowClose : Ref (List String) -> Async e Unit
slowClose log = defer
  yields 3
  note log "close, three yields later"

test "a finalizer may yield and wait, and is not cancelled itself" =
  let stop = newEvent ()
  let log = Ref []
  let answer = run (defer
    setAfter 5 stop
    until
      (waitEvent stop)
      (bracket (note log "open") (_ => slowClose log) (_ => afterWait log)))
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
  let answer = run (defer
    spawn
      (deferThen (awaitAny [waitEvent stop]) (_ => deferThen (note
        log
        "other 1") (_ =>
        note log "other 2")))
    setAfter 5 stop
    until (waitEvent stop) (threeDeep log))
  expectEqual
    (None, ["inner", "middle", "outer"])
    (answer, take 3 (reverse !log))

test "a bracket cancelled while it acquires does not release" =
  let stop = newEvent ()
  let log = Ref []
  let answer = run (defer
    setAfter 5 stop
    until
      (waitEvent stop)
      (bracket
        (deferThen (forever ()) (_ => note log "acquired"))
        (_ => note log "released")
        (_ => deferPure 1)))
  expectEqual (None, []) (answer, reverse !log)

test "bracket releases once when its task finishes, after the task" =
  let log = Ref []
  let answer =
    run (guarded "A" log (deferThen (note log "use") (_ => deferPure 1)))
  expectEqual (1, ["open A", "use", "close A"]) (answer, reverse !log)

test "finally runs its cleanup on both ways out" =
  let stop = newEvent ()
  let log = Ref []
  let answers = run (defer
    finished <- finally (deferPure 1) (note log "after a finished task")
    setAfter 5 stop
    cancelled <- until
      (waitEvent stop)
      (finally (afterWait log) (note log "after a cancelled task"))
    deferPure (finished, cancelled))
  expectEqual
    ((1, None), ["after a finished task", "after a cancelled task"])
    (answers, reverse !log)

test "onCancel runs its cleanup for a cancelled task and not for a finished one" =
  let stop = newEvent ()
  let log = Ref []
  let answers = run (defer
    finished <- onCancel (deferPure 1) (note log "undone: must not happen")
    setAfter 5 stop
    cancelled <- until
      (waitEvent stop)
      (onCancel (afterWait log) (note log "undone"))
    deferPure (finished, cancelled))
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
  let answer = run (defer
    setAfter n stop
    until (waitEvent stop) (nested log 4))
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
  let answer = run (defer
    sem <- newSemaphore 1
    spawn (withPermit sem (holding log release))
    idle 6
    setAfter 4 stop
    answer <- until
      (waitEvent stop)
      (withPermit sem (note log "B inside: must not happen"))
    liftIO (_ => setEventInPlace release)
    withPermit sem (note log "C inside")
    deferPure answer)
  expectEqual
    (None, ["A holds the permit", "A gives it back", "C inside"])
    (answer, reverse !log)

test "a permit that comes back passes over a task cancelled in the line, to the tasks behind it" =
  let stop = newEvent ()
  let release = newEvent ()
  let log = Ref []
  let answer = run (defer
    sem <- newSemaphore 1
    spawn (withPermit sem (holding log release))
    yields 2
    first <- spawnTask
      (until
        (waitEvent stop)
        (withPermit sem (note log "B inside: must not happen")))
    yields 2
    third <- spawnTask (withPermit sem (note log "C inside"))
    fourth <- spawnTask (withPermit sem (note log "D inside"))
    yields 2
    liftIO (_ => setEventInPlace stop)
    answer <- await first
    liftIO (_ => setEventInPlace release)
    await third
    await fourth
    deferPure answer)
  expectEqual
    (None, ["A holds the permit", "A gives it back", "C inside", "D inside"])
    (answer, reverse !log)

test "a task cancelled while it holds a permit gives it back" =
  let stop = newEvent ()
  let log = Ref []
  let answer = run (defer
    sem <- newSemaphore 1
    setAfter 4 stop
    answer <- until (waitEvent stop) (withPermit sem (afterWait log))
    withPermit sem (note log "the next holder is inside")
    deferPure answer)
  expectEqual (None, ["the next holder is inside"]) (answer, reverse !log)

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
  run (defer
    ch <- Channel.new cap
    fill ch filled
    r <- spawnTask
      (deferThen (idle startR) (_ => cuttable cutReceiver stop (receiving ch)))
    s <- spawnTask
      (deferThen (idle startS) (_ =>
        cuttable (not cutReceiver) stop (sending ch)))
    setAfter cut stop
    first <- await (if cutReceiver then r else s)
    Channel.close ch
    second <- await (if cutReceiver then s else r)
    left <- drainInto [] ch
    deferPure (if cutReceiver then
      (second, sort (first ++ left))
    else
      (sort (filled ++ first), sort (second ++ left))))

-- Every capacity, start and cut up to 7 steps: the steps between a task's
-- joining a line and its wait, and the turn it is served in, are among them.
exchanges : List (Int, Int, Int, Int)
exchanges =
  flatMap
    (cap =>
      flatMap
        (a => flatMap (b => map (c => (cap, a, b, c)) [0..=7]) [0..=7])
        [0..=7])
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
  let seen = run (defer
    ch <- Channel.new 1
    setAfter 4 stop
    cancelled <- until (waitEvent stop) (Channel.recv ch)
    waiting <- spawnTask (Channel.recv ch)
    idle 6
    _ <- Channel.send ch 7
    got <- await waiting
    deferPure (cancelled, got))
  expectEqual (None, Some 7) seen

test "a sender cancelled while it waits on a full channel leaves no value behind" =
  let stop = newEvent ()
  let seen = run (defer
    ch <- Channel.new 1
    _ <- Channel.send ch 1
    setAfter 4 stop
    cancelled <- until (waitEvent stop) (Channel.send ch 2)
    first <- Channel.recv ch
    Channel.close ch
    second <- Channel.recv ch
    deferPure (cancelled, first, second))
  expectEqual (None, Some 1, None) seen

-- A receiver is cancelled after 8 turns, and a sender sends 7 after `n`
-- steps.  Answers what the cancelled receiver got and what was left in the
-- channel.
sentAround : Int -> (Option (Option Int), Option Int)
sentAround n =
  let stop = newEvent ()
  run (defer
    ch <- Channel.new 1
    setAfter 8 stop
    spawn (deferThen (idle n) (_ => deferMap (_ => ()) (Channel.send ch 7)))
    got <- until (waitEvent stop) (Channel.recv ch)
    idle 48
    Channel.close ch
    kept <- Channel.recv ch
    deferPure (got, kept))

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
  let seen = run (defer
    ch <- Channel.new 1
    spawn (deferMap (_ => ()) (deferThen (idle 6) (_ => handsOver ch stop)))
    got <- until (waitEvent stop) (Channel.recv ch)
    deferPure got)
  expectEqual (Some (Some 5)) seen
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "Task" false) (mem "await" false) (mem "awaitAny" false) (mem "bracket" false) (mem "checkpoint" false) (mem "concurrent" false) (mem "concurrentAtMost" false) (mem "finally" false) (mem "finished" false) (mem "liftIO" false) (mem "newEvent" false) (mem "newSemaphore" false) (mem "onCancel" false) (mem "run" false) (mem "setEventInPlace" false) (mem "shield" false) (mem "sleep" false) (mem "spawn" false) (mem "spawnTask" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false) (mem "wasCancelled" false) (mem "withPermit" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "channel") ((mem "Channel" false))))
(DUse false (UseAlias ("async" "channel") "Channel"))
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
(DTypeSig false "setAfter" (TyFun (TyCon "Int") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "setAfter" ((PVar "n") (PVar "event")) (EApp (EVar "spawn") (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EBinOp "*" (ELit (LInt 2)) (EVar "n")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "event"))))))))
(DTypeSig false "forever" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "forever" (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never")))))))
(DTypeSig false "afterWait" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "afterWait" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the wait")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))))))
(DTypeSig false "guarded" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))
(DFunDef false "guarded" ((PVar "name") (PVar "log") (PVar "use")) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "open ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "close ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (ELam (PWild) (EVar "use"))))
(DTest false "until answers Some when the task finishes before the trigger" (EBlock (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7)))))))))))
(DTest false "a cancelled task ends at its wait: the finalizer runs and the code after the wait does not" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "A"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open A")) (ELit (LString "close A"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "innerRegion" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "innerRegion" ((PVar "log") (PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "B"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log"))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the inner region answered")))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "answer"))))))))
(DTest false "cancelling the outer of two regions unwinds both, innermost first, and the inner one does not answer" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 8))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "A"))) (EVar "log")) (EApp (EApp (EVar "innerRegion") (EVar "log")) (EVar "never")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open A")) (ELit (LString "open B")) (ELit (LString "close B")) (ELit (LString "close A"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "outerGoesOn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "outerGoesOn" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "afterWait") (EVar "log")))) (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the outer region goes on")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "inner")))))))))
(DTest false "cancelling the inner of two regions leaves the outer one running" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EApp (EVar "outerGoesOn") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EVar "None")) (EListLit (ELit (LString "the outer region goes on"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "goesOn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "goesOn" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "a")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "b")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "c")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 3))))))))))))))
(DTest false "a task that is running when it is cancelled goes on to its next wait" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "goesOn") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "a")) (ELit (LString "b"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "handedOver" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "handedOver" ((PVar "log") (PVar "ready")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "woke for what it waited for")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the next wait")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 4))))))))))))
(DTypeSig false "bothAfter" (TyFun (TyCon "Int") (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "bothAfter" ((PVar "n") (PVar "stop") (PVar "ready")) (EApp (EVar "spawn") (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EBinOp "*" (ELit (LInt 2)) (EVar "n")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "ready"))))))))))
(DTest false "a task handed what it waits for in the turn it is cancelled takes it, and ends at the wait after" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "ready") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "bothAfter") (ELit (LInt 5))) (EVar "stop")) (EVar "ready"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "handedOver") (EVar "log")) (EVar "ready"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "woke for what it waited for"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "throughSetEvent" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "throughSetEvent" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "ready")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "through the wait once")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "through it a second time")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 4))))))))))))))))))))
(DTest false "a cancelled task goes on past a wait for an event that is set once, and ends at its second" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "throughSetEvent") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "through the wait once"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "ticks" (TyFun (TyCon "Event") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "ticks" ((PVar "quit") (PVar "n")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 1000))) (EApp (EVar "deferPure") (EVar "n")) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "quit"))))) (ELam (PWild) (EApp (EApp (EVar "ticks") (EVar "quit")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))
(DTest false "a task that waits in a loop on the event that cancels it is cancelled all the same" (EBlock (DoLet false false (PVar "quit") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 3))) (EVar "quit"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "quit"))) (EApp (EApp (EVar "ticks") (EVar "quit")) (ELit (LInt 0)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "answer")))))
(DTypeSig false "spin" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "spin" (PWild) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spin") (ELit LUnit)))))
(DTest false "a task that only yields ends at a yield once it is cancelled" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "spin") (ELit LUnit))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "answer")))))
(DTypeSig false "produce" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "produce" ((PVar "ch") (PVar "most")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">" (EVar "k") (EVar "most")) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "k"))) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))))) (EApp (EVar "go") (ELit (LInt 1)))))
(DTypeSig false "consume" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "consume" ((PVar "ch") (PVar "most")) (ELetGroup ((lgb "go" (clause ((PVar "taken")) (EIf (EBinOp ">=" (EVar "taken") (EVar "most")) (EApp (EVar "deferPure") (EVar "taken")) (EApp (EApp (EVar "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "taken") (ELit (LInt 1)))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "pipeline" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "pipeline" ((PVar "most")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "produce") (EVar "ch")) (EVar "most")))) (ELam (PWild) (EApp (EApp (EVar "consume") (EVar "ch")) (EVar "most")))))))
(DTypeSig false "repeated" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "repeated" ((PVar "most") (PVar "step")) (ELetGroup ((lgb "go" (clause ((PVar "ran")) (EIf (EBinOp ">=" (EVar "ran") (EVar "most")) (EApp (EVar "deferPure") (EVar "ran")) (EApp (EApp (EVar "deferThen") (EVar "step")) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "ran") (ELit (LInt 1)))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "cutLoop" (TyFun (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "cutLoop" ((PVar "loop")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 20))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EVar "loop"))))))))
(DTest false "two cancelled tasks that serve each other's waits both end" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "cutLoop") (EApp (EVar "pipeline") (ELit (LInt 20000))))))
(DTest false "a cancelled task whose waits are served at once ends at the next one all the same" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EVar "None") (EVar "None"))) (EListLit (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "deferThen") (EApp (EVar "spawnTask") (EApp (EVar "deferPure") (ELit (LInt 1))))) (EVar "await")))) (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EVar "concurrent") (EListLit (EApp (EVar "deferPure") (ELit (LInt 1))) (EApp (EVar "deferPure") (ELit (LInt 2))))))) (EApp (EVar "cutLoop") (EApp (EApp (EVar "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "deferPure") (ELit (LInt 1)))))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTest false "an operation begun by a cancelled task does not start: nothing is taken, sent or entered" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "full")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "fill") (EVar "full")) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "roomy")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EVar "deferPure") (ELit (LInt 1))))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "Channel.recv") (EVar "full")))) (ELam ((PVar "received")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "Channel.send") (EVar "roomy")) (ELit (LInt 9))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inside the permit")))))) (ELam ((PVar "entered")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "await") (EVar "done")))) (ELam ((PVar "awaited")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "join") (EVar "done")))) (ELam ((PVar "joined")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "checkpoint") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "past the checkpoint")))))) (ELam ((PVar "checked")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "full"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "roomy"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "drainInto") (EListLit)) (EVar "full"))) (ELam ((PVar "kept")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "drainInto") (EListLit)) (EVar "roomy"))) (ELam ((PVar "arrived")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the permit is free"))))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EListLit (EApp (EVar "isSome") (EVar "received")) (EApp (EVar "isSome") (EVar "sent")) (EApp (EVar "isSome") (EVar "entered")) (EApp (EVar "isSome") (EVar "awaited")) (EApp (EVar "isSome") (EVar "joined")) (EApp (EVar "isSome") (EVar "checked"))) (EApp (EVar "finished") (EVar "done")) (EApp (EVar "sort") (EVar "kept")) (EVar "arrived"))))))))))))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EListLit (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False")) (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit)) (EListLit (ELit (LString "the permit is free"))))) (ETuple (EVar "seen") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "visitor" (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "visitor" ((PVar "gate") (PVar "slot") (PVar "back")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "gate"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EUnOp "!" (EVar "slot")) (arm (PCon "Some" (PVar "n")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EVar "None"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "back")) (EBinOp "+" (EUnOp "!" (EVar "back")) (EVar "n")))))) (arm (PCon "None") () (ELit LUnit))))))))
(DTypeSig false "openAndCancel" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int")))) (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyCon "Unit")))))
(DFunDef false "openAndCancel" ((PVar "slots") (PVar "gate") (PVar "stop")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "slot")) (EApp (EApp (EVar "$setRef") (EVar "slot")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EVar "slots"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "gate"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop")))))
(DTest false "every task that waits on one event goes on when it is set as they are cancelled" (EBlock (DoLet false false (PVar "gate") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "back") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "slots") (EListLit (EApp (EVar "Ref") (EVar "None")) (EApp (EVar "Ref") (EVar "None")) (EApp (EVar "Ref") (EVar "None")))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 20)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EApp (EVar "openAndCancel") (EVar "slots")) (EVar "gate")) (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "concurrent") (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (EApp (EApp (EApp (EVar "visitor") (EVar "gate")) (EVar "slot")) (EVar "back")))) (EVar "slots")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (ELit (LInt 3)))) (ETuple (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EVar "answer")) (EUnOp "!" (EVar "back")))))))
(DTypeSig false "taker" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "taker" ((PVar "log") (PVar "t") (PVar "name")) (EApp (EApp (EVar "deferThen") (EApp (EVar "await") (EVar "t"))) (ELam ((PVar "v")) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " took "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "v")))) (ELit (LString "")))))))
(DTypeSig false "answering" (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "answering" ((PVar "gate") (PVar "stop")) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "gate"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop"))) (DoExpr (ELit (LInt 42)))))))))
(DTypeSig false "awaitedByAll" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "awaitedByAll" ((PVar "log") (PVar "gate") (PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "a"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "b"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "c"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 10)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "gate"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "the region's task"))))))))))))))
(DTest false "tasks that await one task all take its value when it finishes as they are cancelled" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "gate") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EVar "answering") (EVar "gate")) (EVar "stop")))) (ELam ((PVar "t")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "awaitedByAll") (EVar "log")) (EVar "gate")) (EVar "t"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit LUnit)) (EListLit (ELit (LString "a took 42")) (ELit (LString "b took 42")) (ELit (LString "c took 42")) (ELit (LString "the region's task took 42"))))) (ETuple (EVar "answer") (EApp (EVar "sort") (EUnOp "!" (EVar "log"))))))))
(DTest false "timeout answers None once the time has run out, and Some before, without waiting the time out" (EBlock (DoLet false false (PVar "late") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "hours") (ELit (LInt 1))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1)))))))) (DoLet false false (PVar "early") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "hours") (ELit (LInt 1)))) (EApp (EVar "deferPure") (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 2))))) (ETuple (EVar "late") (EVar "early"))))))
(DTypeSig false "leavesBare" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "leavesBare" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "afterWait") (EVar "log"))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 5))))))
(DTypeSig false "outlivesBare" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "outlivesBare" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "afterWait") (EVar "log"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 20)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 6))))))))))))
(DTest false "a region answers None when a task spawned inside was cut short, though its own task finished" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "waited") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "leavesBare") (EVar "log"))))))) (DoLet false false (PVar "ranOn") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "outlivesBare") (EVar "log")) (EVar "stop"))))) (DoLet false false (PVar "timed") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EApp (EVar "deferThen") (EApp (EVar "spawn") (EApp (EVar "sleep") (EApp (EVar "hours") (ELit (LInt 1)))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "None") (EVar "None")) (EListLit))) (ETuple (ETuple (EVar "waited") (EVar "ranOn") (EVar "timed")) (EUnOp "!" (EVar "log")))))))
(DTest false "a region whose trigger fires answers Some when its task and those it spawned still ran to their end" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 12)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the child finished"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 8)))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 8))) (EListLit (ELit (LString "the child finished"))))) (ETuple (EVar "answer") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "leavesChild" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "leavesChild" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "child"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log")))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 5))))))
(DTest false "a task spawned inside a region is cancelled with it, and the region answers after that task has unwound" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "leavesChild") (EVar "log")))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open child")) (ELit (LString "close child")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "slowChild" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "slowChild" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "open child")))) (ELam (PWild) (EApp (EVar "slowClose") (EVar "log")))) (ELam (PWild) (EApp (EVar "afterWait") (EVar "log"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 5))))))))
(DTest false "a cancelled region answers only after a task spawned inside has finished unwinding, however long that takes" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "slowChild") (EVar "log")))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open child")) (ELit (LString "close, three yields later")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "quickChild" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "quickChild" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the child finished"))))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 6))))))
(DTest false "a region whose task has finished waits for the tasks spawned inside, and then answers Some" (EBlock (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EVar "quickChild") (EVar "log")))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 6))) (EListLit (ELit (LString "the child finished")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "keepsHandle" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "Task") (TyCon "Int")))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "keepsHandle" ((PVar "cell")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EVar "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "task")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 2))))))))))
(DTest false "join answers None for a task cancelled with its region, and Some for one that finished" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "keepsHandle") (EVar "cell")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "the handle of the spawned task"))) (EUnOp "!" (EVar "cell")))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "join") (EVar "task"))) (ELam ((PVar "cancelled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EVar "deferPure") (ELit (LInt 9))))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "join") (EVar "done"))) (ELam ((PVar "kept")) (EApp (EVar "deferPure") (ETuple (ETuple (EVar "cancelled") (EApp (EVar "wasCancelled") (EVar "task")) (EApp (EVar "finished") (EVar "task"))) (ETuple (EVar "kept") (EApp (EVar "wasCancelled") (EVar "done"))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "True") (EVar "None")) (ETuple (EApp (EVar "Some") (ELit (LInt 9))) (EVar "False")))) (EVar "seen")))))
(DTest false "a task that awaits tasks cancelled with it ends there, and each of them unwinds" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "both") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "concurrent") (EListLit (EApp (EApp (EApp (EVar "guarded") (ELit (LString "a"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "b"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log"))))))) (ELam ((PVar "all")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EListLit (EApp (EVar "afterWait") (EVar "log")) (EApp (EVar "afterWait") (EVar "log")) (EApp (EVar "afterWait") (EVar "log")))))) (ELam ((PVar "pooled")) (EApp (EVar "deferPure") (ETuple (EVar "all") (EVar "pooled"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "None")) (EListLit (ELit (LString "open a")) (ELit (LString "open b")) (ELit (LString "close a")) (ELit (LString "close b"))))) (ETuple (EVar "both") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "closesBoth" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "closesBoth" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "concurrent") (EListLit (EApp (EApp (EVar "deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "closed one"))))) (EApp (EApp (EVar "deferThen") (EApp (EVar "yields") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "closed two")))))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "closed both"))))))
(DTest false "a finalizer may run tasks of its own, which are not cancelled either" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "open")))) (ELam (PWild) (EApp (EVar "closesBoth") (EVar "log")))) (ELam (PWild) (EApp (EVar "afterWait") (EVar "log"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open")) (ELit (LString "closed one")) (ELit (LString "closed two")) (ELit (LString "closed both"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "shieldsChildren" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "shieldsChildren" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "shield") (EApp (EVar "concurrent") (EListLit (EApp (EApp (EVar "deferThen") (EApp (EVar "yields") (ELit (LInt 3)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))) (EApp (EApp (EVar "deferThen") (EApp (EVar "yields") (ELit (LInt 5)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 2))))))))) (ELam ((PVar "both")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "the shielded tasks answered ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "both")))) (ELit (LString ""))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 0))))))))))))
(DTest false "tasks spawned under a shield are shielded with it, and the region waits for them" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "shieldsChildren") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the shielded tasks answered [1, 2]"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "slowClose" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "slowClose" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "close, three yields later"))))))
(DTest false "a finalizer may yield and wait, and is not cancelled itself" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "open")))) (ELam (PWild) (EApp (EVar "slowClose") (EVar "log")))) (ELam (PWild) (EApp (EVar "afterWait") (EVar "log"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open")) (ELit (LString "close, three yields later"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a release is applied when it runs, so it sees what the use wrote" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false PWild (EApp (EVar "run") (EApp (EApp (EApp (EVar "bracket") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (ELit (LInt 0)))))) (ELam ((PVar "cell")) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "release sees ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EUnOp "!" (EVar "cell"))))) (ELit (LString "")))))) (ELam ((PVar "cell")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "cell")) (ELit (LInt 5))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "release sees 5")))) (EUnOp "!" (EVar "log"))))))
(DTypeSig false "threeDeep" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "threeDeep" ((PVar "log")) (EApp (EApp (EVar "finally") (EApp (EApp (EVar "onCancel") (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inner"))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "middle"))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "outer")))))
(DTypeSig false "slowRelease" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "slowRelease" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the release ran to its end"))))))))
(DTest false "a release that follows a finished task is not cancelled, though its region is by then" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EVar "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "slowRelease") (EVar "log")) (EVar "stop")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LString "the release ran to its end"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "the finalizers of a cancelled task follow one another with no other task in between" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other 1")))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other 2"))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "threeDeep") (EVar "log"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "inner")) (ELit (LString "middle")) (ELit (LString "outer"))))) (ETuple (EVar "answer") (EApp (EApp (EVar "take") (ELit (LInt 3))) (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))))
(DTest false "a bracket cancelled while it acquires does not release" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "acquired")))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "released"))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1)))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "bracket releases once when its task finishes, after the task" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EApp (EVar "guarded") (ELit (LString "A"))) (EVar "log")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "use")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EListLit (ELit (LString "open A")) (ELit (LString "use")) (ELit (LString "close A"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "finally runs its cleanup on both ways out" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answers") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "finally") (EApp (EVar "deferPure") (ELit (LInt 1)))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after a finished task"))))) (ELam ((PVar "finished")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "finally") (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after a cancelled task")))))) (ELam ((PVar "cancelled")) (EApp (EVar "deferPure") (ETuple (EVar "finished") (EVar "cancelled"))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LInt 1)) (EVar "None")) (EListLit (ELit (LString "after a finished task")) (ELit (LString "after a cancelled task"))))) (ETuple (EVar "answers") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "onCancel runs its cleanup for a cancelled task and not for a finished one" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answers") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "onCancel") (EApp (EVar "deferPure") (ELit (LInt 1)))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "undone: must not happen"))))) (ELam ((PVar "finished")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "onCancel") (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "undone")))))) (ELam ((PVar "cancelled")) (EApp (EVar "deferPure") (ETuple (EVar "finished") (EVar "cancelled"))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LInt 1)) (EVar "None")) (EListLit (ELit (LString "undone"))))) (ETuple (EVar "answers") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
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
(DFunDef false "unwoundAfter" ((PVar "n")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (EVar "n")) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "nested") (EVar "log")) (ELit (LInt 4)))))))) (DoExpr (EBinOp "&&" (EApp (EVar "isNone") (EVar "answer")) (EApp (EApp (EVar "wellNested") (EListLit)) (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "wherever nested brackets are cancelled, each one opened is released, the last opened first" (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (EVar "unwoundAfter")) (ERangeList (ELit (LInt 0)) (ELit (LInt 24)) true))))
(DTypeSig false "holding" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "holding" ((PVar "log") (PVar "release")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A holds the permit")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A gives it back"))))))))
(DTest false "a task cancelled while it waits for a permit is passed over when the permit comes back" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "release") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "holding") (EVar "log")) (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B inside: must not happen")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "C inside"))))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "A holds the permit")) (ELit (LString "A gives it back")) (ELit (LString "C inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a permit that comes back passes over a task cancelled in the line, to the tasks behind it" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "release") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "holding") (EVar "log")) (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B inside: must not happen"))))))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "C inside")))))) (ELam ((PVar "third")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "D inside")))))) (ELam ((PVar "fourth")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "first"))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "third"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "fourth"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "A holds the permit")) (ELit (LString "A gives it back")) (ELit (LString "C inside")) (ELit (LString "D inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a task cancelled while it holds a permit gives it back" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "afterWait") (EVar "log"))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the next holder is inside"))))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the next holder is inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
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
(DFunDef false "exchange" ((PVar "cutReceiver") (PTuple (PVar "cap") (PVar "startR") (PVar "startS") (PVar "cut"))) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "filled") (EIf (EVar "cutReceiver") (EListLit) (ERangeList (ELit (LInt 1)) (EVar "cap") true))) (DoExpr (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (EVar "cap"))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "fill") (EVar "ch")) (EVar "filled"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "startR"))) (ELam (PWild) (EApp (EApp (EApp (EVar "cuttable") (EVar "cutReceiver")) (EVar "stop")) (EApp (EVar "receiving") (EVar "ch"))))))) (ELam ((PVar "r")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "startS"))) (ELam (PWild) (EApp (EApp (EApp (EVar "cuttable") (EApp (EVar "not") (EVar "cutReceiver"))) (EVar "stop")) (EApp (EVar "sending") (EVar "ch"))))))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (EVar "cut")) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EIf (EVar "cutReceiver") (EVar "r") (EVar "s")))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EIf (EVar "cutReceiver") (EVar "s") (EVar "r")))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "drainInto") (EListLit)) (EVar "ch"))) (ELam ((PVar "left")) (EApp (EVar "deferPure") (EIf (EVar "cutReceiver") (ETuple (EVar "second") (EApp (EVar "sort") (EBinOp "++" (EVar "first") (EVar "left")))) (ETuple (EApp (EVar "sort") (EBinOp "++" (EVar "filled") (EVar "first"))) (EApp (EVar "sort") (EBinOp "++" (EVar "second") (EVar "left"))))))))))))))))))))))))))))
(DTypeSig false "exchanges" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "exchanges" () (EApp (EApp (EVar "flatMap") (ELam ((PVar "cap")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EVar "cap") (EVar "a") (EVar "b") (EVar "c")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))
(DTypeSig false "lost" (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lost" ((PVar "cutReceiver")) (EApp (EApp (EVar "filter") (ELam ((PVar "at")) (EMatch (EApp (EApp (EVar "exchange") (EVar "cutReceiver")) (EVar "at")) (arm (PTuple (PVar "sent") (PVar "arrived")) () (EBinOp "/=" (EVar "sent") (EVar "arrived")))))) (EVar "exchanges")))
(DTest false "whenever a receiver is cancelled, a value is sent exactly when it arrives" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "lost") (EVar "True"))))
(DTest false "whenever a sender is cancelled, a value is sent exactly when it arrives" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "lost") (EVar "False"))))
(DTest false "a receiver cancelled while it waits leaves the line, and the next value goes to the receiver after it" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "cancelled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "waiting")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 7)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "waiting"))) (ELam ((PVar "got")) (EApp (EVar "deferPure") (ETuple (EVar "cancelled") (EVar "got"))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))))) (EVar "seen")))))
(DTest false "a sender cancelled while it waits on a full channel leaves no value behind" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2))))) (ELam ((PVar "cancelled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "second")) (EApp (EVar "deferPure") (ETuple (EVar "cancelled") (EVar "first") (EVar "second"))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None"))) (EVar "seen")))))
(DTypeSig false "sentAround" (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "sentAround" ((PVar "n")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 8))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 7)))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 48)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "kept")) (EApp (EVar "deferPure") (ETuple (EVar "got") (EVar "kept")))))))))))))))))))))
(DTypeSig false "deliveredOnce" (TyFun (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int"))) (TyCon "Bool")))
(DFunDef false "deliveredOnce" ((PTuple (PCon "Some" (PCon "Some" (PLit (LInt 7)))) (PCon "None"))) (EVar "True"))
(DFunDef false "deliveredOnce" ((PTuple (PCon "None") (PCon "Some" (PLit (LInt 7))))) (EVar "True"))
(DFunDef false "deliveredOnce" (PWild) (EVar "False"))
(DTest false "a value sent as its receiver is cancelled is delivered once, whichever step it is sent in" (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "map") (EVar "sentAround")) (ERangeList (ELit (LInt 0)) (ELit (LInt 48)) true))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (EVar "deliveredOnce")) (EVar "seen"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))))))) (EVar "seen"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 7)))) (EVar "None"))))) (EVar "seen"))))))))
(DTypeSig false "handsOver" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "handsOver" ((PVar "ch") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "Some") (ELit (LInt 0)))))))))
(DTest false "a receiver that a sender has served is not cancelled at that wait: it has the value" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "handsOver") (EVar "ch")) (EVar "stop"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EVar "deferPure") (EVar "got")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 5))))) (EVar "seen")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "Task" false) (mem "await" false) (mem "awaitAny" false) (mem "bracket" false) (mem "checkpoint" false) (mem "concurrent" false) (mem "concurrentAtMost" false) (mem "finally" false) (mem "finished" false) (mem "liftIO" false) (mem "newEvent" false) (mem "newSemaphore" false) (mem "onCancel" false) (mem "run" false) (mem "setEventInPlace" false) (mem "shield" false) (mem "sleep" false) (mem "spawn" false) (mem "spawnTask" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false) (mem "wasCancelled" false) (mem "withPermit" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "channel") ((mem "Channel" false))))
(DUse false (UseAlias ("async" "channel") "Channel"))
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
(DTypeSig false "setAfter" (TyFun (TyCon "Int") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "setAfter" ((PVar "n") (PVar "event")) (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EBinOp "*" (ELit (LInt 2)) (EVar "n")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "event"))))))))
(DTypeSig false "forever" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "forever" (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never")))))))
(DTypeSig false "afterWait" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "afterWait" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the wait")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))))))
(DTypeSig false "guarded" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))
(DFunDef false "guarded" ((PVar "name") (PVar "log") (PVar "use")) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "open ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "close ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (ELam (PWild) (EVar "use"))))
(DTest false "until answers Some when the task finishes before the trigger" (EBlock (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7)))))))))))
(DTest false "a cancelled task ends at its wait: the finalizer runs and the code after the wait does not" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "A"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open A")) (ELit (LString "close A"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "innerRegion" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "innerRegion" ((PVar "log") (PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "B"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log"))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the inner region answered")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "answer"))))))))
(DTest false "cancelling the outer of two regions unwinds both, innermost first, and the inner one does not answer" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 8))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "A"))) (EVar "log")) (EApp (EApp (EVar "innerRegion") (EVar "log")) (EVar "never")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open A")) (ELit (LString "open B")) (ELit (LString "close B")) (ELit (LString "close A"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "outerGoesOn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "outerGoesOn" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "afterWait") (EVar "log")))) (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the outer region goes on")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "inner")))))))))
(DTest false "cancelling the inner of two regions leaves the outer one running" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EApp (EVar "outerGoesOn") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EVar "None")) (EListLit (ELit (LString "the outer region goes on"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "goesOn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "goesOn" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "a")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "b")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "c")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 3))))))))))))))
(DTest false "a task that is running when it is cancelled goes on to its next wait" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "goesOn") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "a")) (ELit (LString "b"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "handedOver" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "handedOver" ((PVar "log") (PVar "ready")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "woke for what it waited for")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the next wait")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 4))))))))))))
(DTypeSig false "bothAfter" (TyFun (TyCon "Int") (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "bothAfter" ((PVar "n") (PVar "stop") (PVar "ready")) (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EBinOp "*" (ELit (LInt 2)) (EVar "n")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "ready"))))))))))
(DTest false "a task handed what it waits for in the turn it is cancelled takes it, and ends at the wait after" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "ready") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "bothAfter") (ELit (LInt 5))) (EVar "stop")) (EVar "ready"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "handedOver") (EVar "log")) (EVar "ready"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "woke for what it waited for"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "throughSetEvent" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "throughSetEvent" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "ready")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "through the wait once")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "through it a second time")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 4))))))))))))))))))))
(DTest false "a cancelled task goes on past a wait for an event that is set once, and ends at its second" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "throughSetEvent") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "through the wait once"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "ticks" (TyFun (TyCon "Event") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "ticks" ((PVar "quit") (PVar "n")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 1000))) (EApp (EMethodRef "deferPure") (EVar "n")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "quit"))))) (ELam (PWild) (EApp (EApp (EVar "ticks") (EVar "quit")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))
(DTest false "a task that waits in a loop on the event that cancels it is cancelled all the same" (EBlock (DoLet false false (PVar "quit") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 3))) (EVar "quit"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "quit"))) (EApp (EApp (EVar "ticks") (EVar "quit")) (ELit (LInt 0)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "answer")))))
(DTypeSig false "spin" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "spin" (PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spin") (ELit LUnit)))))
(DTest false "a task that only yields ends at a yield once it is cancelled" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "spin") (ELit LUnit))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "answer")))))
(DTypeSig false "produce" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "produce" ((PVar "ch") (PVar "most")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">" (EVar "k") (EVar "most")) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "k"))) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))))) (EApp (EVar "go") (ELit (LInt 1)))))
(DTypeSig false "consume" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "consume" ((PVar "ch") (PVar "most")) (ELetGroup ((lgb "go" (clause ((PVar "taken")) (EIf (EBinOp ">=" (EVar "taken") (EVar "most")) (EApp (EMethodRef "deferPure") (EVar "taken")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "taken") (ELit (LInt 1)))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "pipeline" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "pipeline" ((PVar "most")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "produce") (EVar "ch")) (EVar "most")))) (ELam (PWild) (EApp (EApp (EVar "consume") (EVar "ch")) (EVar "most")))))))
(DTypeSig false "repeated" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "repeated" ((PVar "most") (PVar "step")) (ELetGroup ((lgb "go" (clause ((PVar "ran")) (EIf (EBinOp ">=" (EVar "ran") (EVar "most")) (EApp (EMethodRef "deferPure") (EVar "ran")) (EApp (EApp (EMethodRef "deferThen") (EVar "step")) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "ran") (ELit (LInt 1)))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "cutLoop" (TyFun (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "cutLoop" ((PVar "loop")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 20))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EVar "loop"))))))))
(DTest false "two cancelled tasks that serve each other's waits both end" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "cutLoop") (EApp (EVar "pipeline") (ELit (LInt 20000))))))
(DTest false "a cancelled task whose waits are served at once ends at the next one all the same" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EVar "None") (EVar "None"))) (EListLit (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "spawnTask") (EApp (EMethodRef "deferPure") (ELit (LInt 1))))) (EVar "await")))) (EApp (EVar "cutLoop") (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EVar "concurrent") (EListLit (EApp (EMethodRef "deferPure") (ELit (LInt 1))) (EApp (EMethodRef "deferPure") (ELit (LInt 2))))))) (EApp (EVar "cutLoop") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "repeated") (ELit (LInt 20000))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EMethodRef "deferPure") (ELit (LInt 1)))))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTest false "an operation begun by a cancelled task does not start: nothing is taken, sent or entered" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "full")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "fill") (EVar "full")) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "roomy")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EMethodRef "deferPure") (ELit (LInt 1))))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "Channel.recv") (EVar "full")))) (ELam ((PVar "received")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "Channel.send") (EVar "roomy")) (ELit (LInt 9))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inside the permit")))))) (ELam ((PVar "entered")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "await") (EVar "done")))) (ELam ((PVar "awaited")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "join") (EVar "done")))) (ELam ((PVar "joined")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "checkpoint") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "past the checkpoint")))))) (ELam ((PVar "checked")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "full"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "roomy"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "drainInto") (EListLit)) (EVar "full"))) (ELam ((PVar "kept")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "drainInto") (EListLit)) (EVar "roomy"))) (ELam ((PVar "arrived")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the permit is free"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EListLit (EApp (EVar "isSome") (EVar "received")) (EApp (EVar "isSome") (EVar "sent")) (EApp (EVar "isSome") (EVar "entered")) (EApp (EVar "isSome") (EVar "awaited")) (EApp (EVar "isSome") (EVar "joined")) (EApp (EVar "isSome") (EVar "checked"))) (EApp (EVar "finished") (EVar "done")) (EApp (EVar "sort") (EVar "kept")) (EVar "arrived"))))))))))))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EListLit (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False")) (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit)) (EListLit (ELit (LString "the permit is free"))))) (ETuple (EVar "seen") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "visitor" (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "visitor" ((PVar "gate") (PVar "slot") (PVar "back")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "gate"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EUnOp "!" (EVar "slot")) (arm (PCon "Some" (PVar "n")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EVar "None"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "back")) (EBinOp "+" (EUnOp "!" (EVar "back")) (EVar "n")))))) (arm (PCon "None") () (ELit LUnit))))))))
(DTypeSig false "openAndCancel" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int")))) (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyCon "Unit")))))
(DFunDef false "openAndCancel" ((PVar "slots") (PVar "gate") (PVar "stop")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "slot")) (EApp (EApp (EVar "$setRef") (EVar "slot")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EVar "slots"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "gate"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop")))))
(DTest false "every task that waits on one event goes on when it is set as they are cancelled" (EBlock (DoLet false false (PVar "gate") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "back") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "slots") (EListLit (EApp (EVar "Ref") (EVar "None")) (EApp (EVar "Ref") (EVar "None")) (EApp (EVar "Ref") (EVar "None")))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 20)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EApp (EVar "openAndCancel") (EVar "slots")) (EVar "gate")) (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "concurrent") (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (EApp (EApp (EApp (EVar "visitor") (EVar "gate")) (EVar "slot")) (EVar "back")))) (EVar "slots")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (ELit (LInt 3)))) (ETuple (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EVar "answer")) (EUnOp "!" (EVar "back")))))))
(DTypeSig false "taker" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "taker" ((PVar "log") (PVar "t") (PVar "name")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "await") (EVar "t"))) (ELam ((PVar "v")) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " took "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "v")))) (ELit (LString "")))))))
(DTypeSig false "answering" (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "answering" ((PVar "gate") (PVar "stop")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "gate"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "stop"))) (DoExpr (ELit (LInt 42)))))))))
(DTypeSig false "awaitedByAll" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "awaitedByAll" ((PVar "log") (PVar "gate") (PVar "t")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "a"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "b"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "c"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 10)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "gate"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "taker") (EVar "log")) (EVar "t")) (ELit (LString "the region's task"))))))))))))))
(DTest false "tasks that await one task all take its value when it finishes as they are cancelled" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "gate") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EVar "answering") (EVar "gate")) (EVar "stop")))) (ELam ((PVar "t")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "awaitedByAll") (EVar "log")) (EVar "gate")) (EVar "t"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit LUnit)) (EListLit (ELit (LString "a took 42")) (ELit (LString "b took 42")) (ELit (LString "c took 42")) (ELit (LString "the region's task took 42"))))) (ETuple (EVar "answer") (EApp (EVar "sort") (EUnOp "!" (EVar "log"))))))))
(DTest false "timeout answers None once the time has run out, and Some before, without waiting the time out" (EBlock (DoLet false false (PVar "late") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "hours") (ELit (LInt 1))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1)))))))) (DoLet false false (PVar "early") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "hours") (ELit (LInt 1)))) (EApp (EMethodRef "deferPure") (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 2))))) (ETuple (EVar "late") (EVar "early"))))))
(DTypeSig false "leavesBare" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "leavesBare" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "afterWait") (EVar "log"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 5))))))
(DTypeSig false "outlivesBare" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "outlivesBare" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "afterWait") (EVar "log"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 20)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 6))))))))))))
(DTest false "a region answers None when a task spawned inside was cut short, though its own task finished" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "waited") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "leavesBare") (EVar "log"))))))) (DoLet false false (PVar "ranOn") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "outlivesBare") (EVar "log")) (EVar "stop"))))) (DoLet false false (PVar "timed") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "spawn") (EApp (EVar "sleep") (EApp (EVar "hours") (ELit (LInt 1)))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "None") (EVar "None")) (EListLit))) (ETuple (ETuple (EVar "waited") (EVar "ranOn") (EVar "timed")) (EUnOp "!" (EVar "log")))))))
(DTest false "a region whose trigger fires answers Some when its task and those it spawned still ran to their end" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 12)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the child finished"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 8)))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 8))) (EListLit (ELit (LString "the child finished"))))) (ETuple (EVar "answer") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "leavesChild" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "leavesChild" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "child"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log")))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 5))))))
(DTest false "a task spawned inside a region is cancelled with it, and the region answers after that task has unwound" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "leavesChild") (EVar "log")))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open child")) (ELit (LString "close child")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "slowChild" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "slowChild" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "open child")))) (ELam (PWild) (EApp (EVar "slowClose") (EVar "log")))) (ELam (PWild) (EApp (EVar "afterWait") (EVar "log"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 5))))))))
(DTest false "a cancelled region answers only after a task spawned inside has finished unwinding, however long that takes" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "slowChild") (EVar "log")))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open child")) (ELit (LString "close, three yields later")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "quickChild" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "quickChild" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the child finished"))))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 6))))))
(DTest false "a region whose task has finished waits for the tasks spawned inside, and then answers Some" (EBlock (DoLet false false (PVar "never") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "never"))) (EApp (EVar "quickChild") (EVar "log")))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the region answered")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 6))) (EListLit (ELit (LString "the child finished")) (ELit (LString "the region answered"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "keepsHandle" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "Task") (TyCon "Int")))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "keepsHandle" ((PVar "cell")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "task")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 2))))))))))
(DTest false "join answers None for a task cancelled with its region, and Some for one that finished" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "keepsHandle") (EVar "cell")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "the handle of the spawned task"))) (EUnOp "!" (EVar "cell")))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "join") (EVar "task"))) (ELam ((PVar "cancelled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EMethodRef "deferPure") (ELit (LInt 9))))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "join") (EVar "done"))) (ELam ((PVar "kept")) (EApp (EMethodRef "deferPure") (ETuple (ETuple (EVar "cancelled") (EApp (EVar "wasCancelled") (EVar "task")) (EApp (EVar "finished") (EVar "task"))) (ETuple (EVar "kept") (EApp (EVar "wasCancelled") (EVar "done"))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "True") (EVar "None")) (ETuple (EApp (EVar "Some") (ELit (LInt 9))) (EVar "False")))) (EVar "seen")))))
(DTest false "a task that awaits tasks cancelled with it ends there, and each of them unwinds" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "both") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "concurrent") (EListLit (EApp (EApp (EApp (EVar "guarded") (ELit (LString "a"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EApp (EVar "guarded") (ELit (LString "b"))) (EVar "log")) (EApp (EVar "afterWait") (EVar "log"))))))) (ELam ((PVar "all")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EListLit (EApp (EVar "afterWait") (EVar "log")) (EApp (EVar "afterWait") (EVar "log")) (EApp (EVar "afterWait") (EVar "log")))))) (ELam ((PVar "pooled")) (EApp (EMethodRef "deferPure") (ETuple (EDictApp "all") (EVar "pooled"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "None")) (EListLit (ELit (LString "open a")) (ELit (LString "open b")) (ELit (LString "close a")) (ELit (LString "close b"))))) (ETuple (EVar "both") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "closesBoth" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "closesBoth" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "concurrent") (EListLit (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "closed one"))))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yields") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "closed two")))))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "closed both"))))))
(DTest false "a finalizer may run tasks of its own, which are not cancelled either" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "open")))) (ELam (PWild) (EApp (EVar "closesBoth") (EVar "log")))) (ELam (PWild) (EApp (EVar "afterWait") (EVar "log"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open")) (ELit (LString "closed one")) (ELit (LString "closed two")) (ELit (LString "closed both"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "shieldsChildren" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "shieldsChildren" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "shield") (EApp (EVar "concurrent") (EListLit (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yields") (ELit (LInt 3)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yields") (ELit (LInt 5)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 2))))))))) (ELam ((PVar "both")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "the shielded tasks answered ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "both")))) (ELit (LString ""))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 0))))))))))))
(DTest false "tasks spawned under a shield are shielded with it, and the region waits for them" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "shieldsChildren") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the shielded tasks answered [1, 2]"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "slowClose" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "slowClose" ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "close, three yields later"))))))
(DTest false "a finalizer may yield and wait, and is not cancelled itself" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "open")))) (ELam (PWild) (EApp (EVar "slowClose") (EVar "log")))) (ELam (PWild) (EApp (EVar "afterWait") (EVar "log"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "open")) (ELit (LString "close, three yields later"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a release is applied when it runs, so it sees what the use wrote" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false PWild (EApp (EVar "run") (EApp (EApp (EApp (EVar "bracket") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (ELit (LInt 0)))))) (ELam ((PVar "cell")) (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "release sees ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EUnOp "!" (EVar "cell"))))) (ELit (LString "")))))) (ELam ((PVar "cell")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "cell")) (ELit (LInt 5))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "release sees 5")))) (EUnOp "!" (EVar "log"))))))
(DTypeSig false "threeDeep" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "threeDeep" ((PVar "log")) (EApp (EApp (EVar "finally") (EApp (EApp (EVar "onCancel") (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inner"))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "middle"))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "outer")))))
(DTypeSig false "slowRelease" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "slowRelease" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the release ran to its end"))))))))
(DTest false "a release that follows a finished task is not cancelled, though its region is by then" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EMethodRef "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "slowRelease") (EVar "log")) (EVar "stop")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LString "the release ran to its end"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "the finalizers of a cancelled task follow one another with no other task in between" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other 1")))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "other 2"))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "threeDeep") (EVar "log"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "inner")) (ELit (LString "middle")) (ELit (LString "outer"))))) (ETuple (EVar "answer") (EApp (EApp (EVar "take") (ELit (LInt 3))) (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))))
(DTest false "a bracket cancelled while it acquires does not release" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "acquired")))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "released"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1)))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "bracket releases once when its task finishes, after the task" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EApp (EVar "guarded") (ELit (LString "A"))) (EVar "log")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "use")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1)))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EListLit (ELit (LString "open A")) (ELit (LString "use")) (ELit (LString "close A"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "finally runs its cleanup on both ways out" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answers") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "finally") (EApp (EMethodRef "deferPure") (ELit (LInt 1)))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after a finished task"))))) (ELam ((PVar "finished")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "finally") (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after a cancelled task")))))) (ELam ((PVar "cancelled")) (EApp (EMethodRef "deferPure") (ETuple (EVar "finished") (EVar "cancelled"))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LInt 1)) (EVar "None")) (EListLit (ELit (LString "after a finished task")) (ELit (LString "after a cancelled task"))))) (ETuple (EVar "answers") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "onCancel runs its cleanup for a cancelled task and not for a finished one" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answers") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "onCancel") (EApp (EMethodRef "deferPure") (ELit (LInt 1)))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "undone: must not happen"))))) (ELam ((PVar "finished")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 5))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "onCancel") (EApp (EVar "afterWait") (EVar "log"))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "undone")))))) (ELam ((PVar "cancelled")) (EApp (EMethodRef "deferPure") (ETuple (EVar "finished") (EVar "cancelled"))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LInt 1)) (EVar "None")) (EListLit (ELit (LString "undone"))))) (ETuple (EVar "answers") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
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
(DFunDef false "unwoundAfter" ((PVar "n")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (EVar "n")) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "nested") (EVar "log")) (ELit (LInt 4)))))))) (DoExpr (EBinOp "&&" (EApp (EVar "isNone") (EVar "answer")) (EApp (EApp (EVar "wellNested") (EListLit)) (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "wherever nested brackets are cancelled, each one opened is released, the last opened first" (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (EVar "unwoundAfter")) (ERangeList (ELit (LInt 0)) (ELit (LInt 24)) true))))
(DTypeSig false "holding" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "holding" ((PVar "log") (PVar "release")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A holds the permit")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "A gives it back"))))))))
(DTest false "a task cancelled while it waits for a permit is passed over when the permit comes back" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "release") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "holding") (EVar "log")) (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B inside: must not happen")))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "C inside"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "A holds the permit")) (ELit (LString "A gives it back")) (ELit (LString "C inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a permit that comes back passes over a task cancelled in the line, to the tasks behind it" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "release") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "holding") (EVar "log")) (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "B inside: must not happen"))))))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "C inside")))))) (ELam ((PVar "third")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "D inside")))))) (ELam ((PVar "fourth")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "first"))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "third"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "fourth"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "A holds the permit")) (ELit (LString "A gives it back")) (ELit (LString "C inside")) (ELit (LString "D inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a task cancelled while it holds a permit gives it back" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "afterWait") (EVar "log"))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the next holder is inside"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the next holder is inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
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
(DFunDef false "exchange" ((PVar "cutReceiver") (PTuple (PVar "cap") (PVar "startR") (PVar "startS") (PVar "cut"))) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "filled") (EIf (EVar "cutReceiver") (EListLit) (ERangeList (ELit (LInt 1)) (EVar "cap") true))) (DoExpr (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (EVar "cap"))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "fill") (EVar "ch")) (EVar "filled"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "startR"))) (ELam (PWild) (EApp (EApp (EApp (EVar "cuttable") (EVar "cutReceiver")) (EVar "stop")) (EApp (EVar "receiving") (EVar "ch"))))))) (ELam ((PVar "r")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "startS"))) (ELam (PWild) (EApp (EApp (EApp (EVar "cuttable") (EApp (EVar "not") (EVar "cutReceiver"))) (EVar "stop")) (EApp (EVar "sending") (EVar "ch"))))))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (EVar "cut")) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EIf (EVar "cutReceiver") (EVar "r") (EVar "s")))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EIf (EVar "cutReceiver") (EVar "s") (EVar "r")))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "drainInto") (EListLit)) (EVar "ch"))) (ELam ((PVar "left")) (EApp (EMethodRef "deferPure") (EIf (EVar "cutReceiver") (ETuple (EVar "second") (EApp (EVar "sort") (EBinOp "++" (EVar "first") (EVar "left")))) (ETuple (EApp (EVar "sort") (EBinOp "++" (EVar "filled") (EVar "first"))) (EApp (EVar "sort") (EBinOp "++" (EVar "second") (EVar "left"))))))))))))))))))))))))))))
(DTypeSig false "exchanges" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "exchanges" () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cap")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EVar "cap") (EVar "a") (EVar "b") (EVar "c")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))
(DTypeSig false "lost" (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lost" ((PVar "cutReceiver")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "at")) (EMatch (EApp (EApp (EVar "exchange") (EVar "cutReceiver")) (EVar "at")) (arm (PTuple (PVar "sent") (PVar "arrived")) () (EBinOp "/=" (EVar "sent") (EVar "arrived")))))) (EVar "exchanges")))
(DTest false "whenever a receiver is cancelled, a value is sent exactly when it arrives" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "lost") (EVar "True"))))
(DTest false "whenever a sender is cancelled, a value is sent exactly when it arrives" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "lost") (EVar "False"))))
(DTest false "a receiver cancelled while it waits leaves the line, and the next value goes to the receiver after it" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "cancelled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "waiting")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 7)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "waiting"))) (ELam ((PVar "got")) (EApp (EMethodRef "deferPure") (ETuple (EVar "cancelled") (EVar "got"))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))))) (EVar "seen")))))
(DTest false "a sender cancelled while it waits on a full channel leaves no value behind" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2))))) (ELam ((PVar "cancelled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "second")) (EApp (EMethodRef "deferPure") (ETuple (EVar "cancelled") (EVar "first") (EVar "second"))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None"))) (EVar "seen")))))
(DTypeSig false "sentAround" (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "sentAround" ((PVar "n")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 8))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 7)))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 48)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "kept")) (EApp (EMethodRef "deferPure") (ETuple (EVar "got") (EVar "kept")))))))))))))))))))))
(DTypeSig false "deliveredOnce" (TyFun (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int"))) (TyCon "Bool")))
(DFunDef false "deliveredOnce" ((PTuple (PCon "Some" (PCon "Some" (PLit (LInt 7)))) (PCon "None"))) (EVar "True"))
(DFunDef false "deliveredOnce" ((PTuple (PCon "None") (PCon "Some" (PLit (LInt 7))))) (EVar "True"))
(DFunDef false "deliveredOnce" (PWild) (EVar "False"))
(DTest false "a value sent as its receiver is cancelled is delivered once, whichever step it is sent in" (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EMethodRef "map") (EVar "sentAround")) (ERangeList (ELit (LInt 0)) (ELit (LInt 48)) true))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (EVar "deliveredOnce")) (EVar "seen"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))))))) (EVar "seen"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 7)))) (EVar "None"))))) (EVar "seen"))))))))
(DTypeSig false "handsOver" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "handsOver" ((PVar "ch") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "Some") (ELit (LInt 0)))))))))
(DTest false "a receiver that a sender has served is not cancelled at that wait: it has the value" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "handsOver") (EVar "ch")) (EVar "stop"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EMethodRef "deferPure") (EVar "got")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 5))))) (EVar "seen")))))
