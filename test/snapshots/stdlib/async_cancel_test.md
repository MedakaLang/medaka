# META
source_lines=554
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
import list.{reverse}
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

throughSetEvent : Ref (List String) -> Event -> Async e Int
throughSetEvent log stop = defer
  ready <- liftIO (_ => newEvent ())
  liftIO (_ => setEventInPlace ready)
  liftIO (_ => setEventInPlace stop)
  awaitAny [waitEvent ready]
  note log "through the wait that was already satisfied"
  forever ()
  note log "after the wait"
  deferPure 4

test "a cancelled task passes through a wait for an event that is already set" =
  let stop = newEvent ()
  let log = Ref []
  let answer = run (until (waitEvent stop) (throughSetEvent log stop))
  expectEqual
    (None, ["through the wait that was already satisfied"])
    (answer, reverse !log)

spin : Unit -> Async e Int
spin _ = deferThen yield (_ => spin ())

test "a task that only yields ends at a yield once it is cancelled" =
  let stop = newEvent ()
  let answer = run (defer
    setAfter 6 stop
    until (waitEvent stop) (spin ()))
  expectEqual None answer

test "timeout answers None once the time has run out, and Some before, without waiting the time out" =
  let late =
    run (timeout (millis 5) (deferThen (sleep (hours 1)) (_ => deferPure 1)))
  let early = run (timeout (hours 1) (deferPure 2))
  expectEqual (None, Some 2) (late, early)

-- ── tasks spawned inside a region ──────────────────────────────────────────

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
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "Task" false) (mem "await" false) (mem "awaitAny" false) (mem "bracket" false) (mem "concurrent" false) (mem "concurrentAtMost" false) (mem "finally" false) (mem "finished" false) (mem "liftIO" false) (mem "newEvent" false) (mem "newSemaphore" false) (mem "onCancel" false) (mem "run" false) (mem "setEventInPlace" false) (mem "shield" false) (mem "sleep" false) (mem "spawn" false) (mem "spawnTask" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false) (mem "wasCancelled" false) (mem "withPermit" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "channel") ((mem "Channel" false))))
(DUse false (UseAlias ("async" "channel") "Channel"))
(DUse false (UseGroup ("async" "task") ((mem "join" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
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
(DTypeSig false "throughSetEvent" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "throughSetEvent" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "ready")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "through the wait that was already satisfied")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the wait")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 4))))))))))))))))))
(DTest false "a cancelled task passes through a wait for an event that is already set" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "throughSetEvent") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "through the wait that was already satisfied"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "spin" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "spin" (PWild) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spin") (ELit LUnit)))))
(DTest false "a task that only yields ends at a yield once it is cancelled" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "spin") (ELit LUnit))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "answer")))))
(DTest false "timeout answers None once the time has run out, and Some before, without waiting the time out" (EBlock (DoLet false false (PVar "late") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "hours") (ELit (LInt 1))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1)))))))) (DoLet false false (PVar "early") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "hours") (ELit (LInt 1)))) (EApp (EVar "deferPure") (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 2))))) (ETuple (EVar "late") (EVar "early"))))))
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
(DTest false "a task cancelled while it holds a permit gives it back" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "afterWait") (EVar "log"))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the next holder is inside"))))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "answer")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the next holder is inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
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
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "Task" false) (mem "await" false) (mem "awaitAny" false) (mem "bracket" false) (mem "concurrent" false) (mem "concurrentAtMost" false) (mem "finally" false) (mem "finished" false) (mem "liftIO" false) (mem "newEvent" false) (mem "newSemaphore" false) (mem "onCancel" false) (mem "run" false) (mem "setEventInPlace" false) (mem "shield" false) (mem "sleep" false) (mem "spawn" false) (mem "spawnTask" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false) (mem "wasCancelled" false) (mem "withPermit" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "channel") ((mem "Channel" false))))
(DUse false (UseAlias ("async" "channel") "Channel"))
(DUse false (UseGroup ("async" "task") ((mem "join" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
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
(DTypeSig false "throughSetEvent" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "throughSetEvent" ((PVar "log") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "ready")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "ready"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "through the wait that was already satisfied")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the wait")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 4))))))))))))))))))
(DTest false "a cancelled task passes through a wait for an event that is already set" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "throughSetEvent") (EVar "log")) (EVar "stop"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "through the wait that was already satisfied"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "spin" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "spin" (PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spin") (ELit LUnit)))))
(DTest false "a task that only yields ends at a yield once it is cancelled" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 6))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "spin") (ELit LUnit))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "answer")))))
(DTest false "timeout answers None once the time has run out, and Some before, without waiting the time out" (EBlock (DoLet false false (PVar "late") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "hours") (ELit (LInt 1))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1)))))))) (DoLet false false (PVar "early") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "hours") (ELit (LInt 1)))) (EApp (EMethodRef "deferPure") (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 2))))) (ETuple (EVar "late") (EVar "early"))))))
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
(DTest false "a task cancelled while it holds a permit gives it back" (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "answer") (EApp (EVar "run") (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "setAfter") (ELit (LInt 4))) (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "afterWait") (EVar "log"))))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "the next holder is inside"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "answer")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "the next holder is inside"))))) (ETuple (EVar "answer") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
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
