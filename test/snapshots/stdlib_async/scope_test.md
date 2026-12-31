# META
source_lines=573
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/async/scope.mdk` and for `async.race`, which is built on
-- a scope.
--
-- A region is cut here by an event that a task sets after a number of steps,
-- so no test depends on the clock.

import async.{
  Async,
  awaitAny,
  bracket,
  finally,
  liftIO,
  newEvent,
  race,
  run,
  setEventInPlace,
  shield,
  until,
  waitEvent,
  yield,
}
import async.scope.{Scope, scope}
import async.task
import list.{head, last, reverse, sort}
import test.{expectEqual}

-- Held twice, for the reason `idle` below is.
-- lint-disable-next-line rule-duplicate-body
note : Ref (List String) -> String -> Async e Unit
note log s = liftIO (_ => log := s :: !log)

-- `n` steps that do nothing, none of them a place where a task is cancelled.
-- The cancellation tests of `async` hold this helper too: one shared copy
-- would need a new stdlib export, because no module both files import can
-- hold it.
-- lint-disable-next-line rule-duplicate-body
idle : Int -> Async e Unit
idle n =
  if n <= 0 then deferPure () else deferThen (deferPure ()) (_ => idle (n - 1))

-- `n` yields.  Each is a place where a cancelled task ends.
-- Held twice, for the reason `idle` is.
-- lint-disable-next-line rule-duplicate-body
yields : Int -> Async e Unit
yields n = fold (done _ => deferThen done (_ => yield)) (deferPure ()) [1..=n]

-- Parks on an event nothing sets.
-- Held twice, for the reason `idle` is.
-- lint-disable-next-line rule-duplicate-body
forever : Unit -> Async e Unit
forever _ =
  deferThen (liftIO (_ => newEvent ())) (never => awaitAny [waitEvent never])

-- `s` in the log after a few steps: a finalizer that takes its time.
slowly : Ref (List String) -> String -> Async e Unit
slowly log s = deferThen (idle 5) (_ => note log s)

-- `body` in a region that another task cuts after `n` steps.
cutAfter : Int -> Async e a -> Async e (Option a)
cutAfter n body = scope (owner => defer
  stop <- liftIO (_ => newEvent ())
  Scope.spawn
    owner
    (deferThen (idle n) (_ => liftIO (_ => setEventInPlace stop)))
  until (waitEvent stop) body)

-- `operation` begun by a task that is already cancelled.
-- Held twice, for the reason `idle` is.
-- lint-disable-next-line rule-duplicate-body
cancelledBefore : Async e a -> Async e (Option a)
cancelledBefore operation = defer
  stop <- liftIO (_ => newEvent ())
  until (waitEvent stop) (defer
    liftIO (_ => setEventInPlace stop)
    idle 6
    operation)

-- `task`, then `s` in the log, then the value of `task`.
thenNote : Ref (List String) -> String -> Async e a -> Async e a
thenNote log s task =
  deferThen task (a => deferThen (note log s) (_ => deferPure a))

test "a scope answers after the tasks spawned through it have ended, though its body finished first" =
  let log = Ref []
  let got =
    run
      (thenNote
        log
        "scope answered"
        (scope (owner => defer
          Scope.spawn owner (deferThen (idle 6) (_ => note log "task ended"))
          note log "body ended"
          deferPure 7)))
  expectEqual
    (7, ["body ended", "task ended", "scope answered"])
    (got, reverse !log)

test "a scope stays open for its tasks to spawn through after its body has finished" =
  let log = Ref []
  let second = deferThen (idle 6) (_ => note log "second ended")
  run
    (thenNote
      log
      "scope answered"
      (scope (owner => Scope.spawn owner (defer
        idle 3
        Scope.spawn owner second
        note log "first ended"))))
  expectEqual ["first ended", "second ended", "scope answered"] (reverse !log)

test "the tasks of a scope are cancelled with the task that opened it, and the scope does not answer" =
  let log = Ref []
  let got =
    run
      (thenNote
        log
        "region answered"
        (cutAfter
          6
          (scope (owner => defer
            Scope.spawn
              owner
              (finally (forever ()) (slowly log "task released"))
            forever ()
            note log "after the wait"
            deferPure 7))))
  expectEqual (None, ["task released", "region answered"]) (got, reverse !log)

test "a scope whose body had finished is cut with its tasks, and the region around it answers None" =
  let log = Ref []
  let got =
    run
      (cutAfter
        6
        (thenNote
          log
          "after the scope"
          (scope (owner => defer
            Scope.spawn
              owner
              (finally (forever ()) (slowly log "task released"))
            note log "body ended"
            deferPure 7))))
  expectEqual (None, ["body ended", "task released"]) (got, reverse !log)

test "Scope.cancel cancels the tasks and not the body, which goes on to its value" =
  let log = Ref []
  let got =
    run
      (thenNote
        log
        "scope answered"
        (scope (owner => defer
          Scope.spawn owner (finally (forever ()) (slowly log "task released"))
          idle 2
          Scope.cancel owner
          note log "body went on"
          deferPure 7)))
  expectEqual
    (
      7,
      Some "scope answered",
      ["body went on", "scope answered", "task released"],
    )
    (got, head !log, sort !log)

-- With the tasks of a scope in the region around it, the cancellation would
-- reach the body at its yields, and the region would answer `None`.
test "Scope.cancel in a region that goes on cancels the tasks of the scope and nothing around them" =
  let got =
    run
      (cutAfter
        200
        (scope (owner => defer
          Scope.spawn owner (forever ())
          Scope.cancel owner
          yields 2
          deferPure 7)))
  expectEqual (Some 7) got

test "a task spawned through a cancelled scope ends at its first wait" =
  let log = Ref []
  let got =
    run
      (scope (owner => defer
        Scope.cancel owner
        late <- Scope.spawnTask owner (defer
          note log "started"
          yield
          note log "went on"
          deferPure 1)
        Task.join late))
  expectEqual (None, ["started"]) (got, reverse !log)

test "Scope.join waits for the tasks, and the scope takes more afterwards" =
  let log = Ref []
  let work = s => deferThen (idle 5) (_ => note log s)
  run
    (thenNote
      log
      "scope answered"
      (scope (owner => defer
        Scope.spawn owner (work "first")
        Scope.join owner
        note log "joined"
        Scope.spawn owner (work "second")
        Scope.join owner
        note log "joined again"
        Scope.spawn owner (work "third"))))
  expectEqual
    ["first", "joined", "second", "joined again", "third", "scope answered"]
    (reverse !log)

test "a scope begun by a cancelled task does not start" =
  let log = Ref []
  let got = run (cancelledBefore (scope (_ => note log "body ran")))
  expectEqual (None, []) (got, !log)

-- No task of the scope is running, so the join would answer at once.
test "Scope.join begun by a cancelled task ends there" =
  let log = Ref []
  let stop = newEvent ()
  let got =
    run
      (until
        (waitEvent stop)
        (scope (owner => defer
          liftIO (_ => setEventInPlace stop)
          idle 6
          Scope.join owner
          note log "after the join")))
  expectEqual (None, []) (got, !log)

-- The scope's one task says `gone` and takes `k` more steps.  A task of the
-- scope around it spawns through it on hearing that.
outsideSpawn : Int -> List String
outsideSpawn k =
  let log = Ref []
  let gone = newEvent ()
  let late = deferThen (idle 9) (_ => note log "late task ended")
  run
    (scope (outer =>
      thenNote
        log
        "scope answered"
        (scope (owner => defer
          Scope.spawn
            owner
            (deferThen (liftIO (_ => setEventInPlace gone)) (_ => idle k))
          Scope.spawn
            outer
            (deferThen (awaitAny [waitEvent gone]) (_ =>
              Scope.spawn owner late))))))
  reverse !log

-- At the smallest `k` here the spawn falls between the end of the scope's
-- task, which wakes the scope, and the scope's look at what is left.  One step
-- earlier the scope has ended, and the spawn panics.
test "a task spawned through a scope from outside as its last task ends is waited for" =
  expectEqual
    []
    (filter
      (k => outsideSpawn k /= ["late task ended", "scope answered"])
      [3..=8])

-- The scope's one task takes six steps.  A task of the scope around it
-- spawns through it after `n`, and the body joins the scope.
joinedLate : Int -> List String
joinedLate n =
  let log = Ref []
  let late = deferThen (idle 9) (_ => note log "late task ended")
  run
    (scope (outer =>
      thenNote
        log
        "scope answered"
        (scope (owner => defer
          Scope.spawn owner (idle 6)
          Scope.spawn outer (deferThen (idle n) (_ => Scope.spawn owner late))
          Scope.join owner
          note log "joined"))))
  reverse !log

-- From the fourth `n` on, the scope's task has ended by the time of the spawn,
-- which woke the join, and the join has not yet looked again.
test "Scope.join waits for a task spawned from outside before the join has looked again" =
  expectEqual
    []
    (filter
      (n => joinedLate n /= ["late task ended", "joined", "scope answered"])
      [0..=6])

test "cancelling a scope cancels the tasks of a scope that one of its tasks opened" =
  let log = Ref []
  let inner = scope (owner => defer
    Scope.spawn owner (finally (forever ()) (note log "inner task released"))
    forever ()
    note log "inner body went on")
  let got =
    run
      (scope (owner => defer
        Scope.spawn owner inner
        idle 4
        Scope.cancel owner
        deferPure 7))
  expectEqual (7, ["inner task released"]) (got, !log)

test "a scope under shield keeps its tasks through the cancellation around it" =
  let log = Ref []
  let work =
    finally
      (deferThen (yields 12) (_ => note log "task finished"))
      (note log "task released")
  let got =
    run
      (cutAfter
        4
        (shield
          (scope (owner => defer
            Scope.spawn owner work
            deferPure 7))))
  expectEqual (Some 7, ["task finished", "task released"]) (got, reverse !log)

test "Scope.cancel ends the tasks of a scope under shield" =
  let log = Ref []
  let got =
    run
      (shield
        (scope (owner => defer
          Scope.spawn owner (finally (forever ()) (slowly log "task released"))
          idle 2
          Scope.cancel owner
          deferPure 7)))
  expectEqual (7, ["task released"]) (got, !log)

-- A task that takes its time, and says whether it finished or was cut short:
-- "outside released" alone is a task that was cancelled.
outsider : Ref (List String) -> Async e Unit
outsider log =
  finally
    (deferThen (yields 40) (_ => note log "outside finished"))
    (note log "outside released")

test "a task started inside an until through a scope from outside is not cut with the until" =
  let log = Ref []
  let got =
    run
      (scope (owner => defer
        got <- cutAfter 6 (defer
          Scope.spawn owner (outsider log)
          forever ()
          deferPure 7)
        note log "region answered"
        deferPure got))
  expectEqual
    (None, ["region answered", "outside finished", "outside released"])
    (got, reverse !log)

test "a task started under a shield through a scope from outside is cancelled with that scope" =
  let log = Ref []
  let got =
    run
      (scope (owner => defer
        shield (Scope.spawn owner (outsider log))
        idle 2
        Scope.cancel owner
        deferPure 7))
  expectEqual (7, ["outside released"]) (got, reverse !log)

test "a task started in a finalizer through a scope from outside is cancelled with that scope" =
  let log = Ref []
  let got =
    run
      (scope (owner => defer
        finally (deferPure ()) (Scope.spawn owner (outsider log))
        idle 2
        Scope.cancel owner
        deferPure 7))
  expectEqual (7, ["outside released"]) (got, reverse !log)

-- A task that takes something, holds it through `work`, and takes five
-- steps to give it back.
holder : Ref (List String) -> Int -> Async e Unit -> Async e Unit
holder log i work =
  bracket
    (note log "took \{debug i}")
    (_ => slowly log "gave \{debug i}")
    (_ => work)

-- A scope that starts four tasks, each holding something, three through some
-- yields and one for good, in a region cut after `cut` steps: the log, with
-- the answer of the region last.  Only the cut ends the fourth, and nothing
-- given back is given back in the turn of the cut.
held : Int -> Int -> List String
held cut pause =
  let log = Ref []
  run
    (deferThen
      (cutAfter
        cut
        (scope (owner => defer
          Scope.spawn owner (holder log 3 (forever ()))
          Scope.spawn owner (holder log 0 (yields pause))
          idle 3
          Scope.spawn owner (holder log 1 (yields (pause + 1)))
          yields pause
          Scope.spawn owner (holder log 2 (yields (pause + 2))))))
      (_ => note log "answered"))
  reverse !log

-- Whether everything taken in `log` was given back, once, before the answer.
settled : List String -> Bool
settled log =
  all
      (i =>
        count (== "took \{debug i}") log == count (== "gave \{debug i}") log)
      [0, 1, 2, 3]
    && last log == Some "answered"

test "a scope cut at any step gives back all its tasks took, before the region answers" =
  let turns = flatMap (cut => map (pause => (cut, pause)) [0..=6]) [0..=30]
  expectEqual [] (filter ((cut, pause) => not (settled (held cut pause))) turns)

test "race answers the first to finish, after the loser has been cancelled and released" =
  let log = Ref []
  let slow =
    finally
      (deferThen (forever ()) (_ =>
        thenNote log "slow went on" (deferPure "slow")))
      (slowly log "slow released")
  let fast = deferThen (idle 4) (_ => deferPure "fast")
  let got = run (thenNote log "race answered" (race [slow, fast]))
  expectEqual
    (Some "fast", ["slow released", "race answered"])
    (got, reverse !log)

-- The body cancels its task, which takes twelve steps to let go, and has its
-- value 1; the region around the scope is cut after `cut` steps.
dismissing : Int -> Option Int
dismissing cut =
  run
    (cutAfter
      cut
      (scope (owner => defer
        Scope.spawn owner (finally (forever ()) (idle 12))
        idle 2
        Scope.cancel owner
        deferPure 1)))

-- From the sixth step on the body has cancelled its task, and the cut finds
-- the scope waiting for it or gone: the task was the scope's to dismiss.
test "a scope that cancelled its tasks answers its value though its opener is cancelled while they end" =
  expectEqual
    (None, [])
    (dismissing 0, filter (cut => dismissing cut /= Some 1) [6..=30])

-- The body cancels its scope when the scope's first task has ended, and
-- then starts one more, which is cancelled from its start and takes twelve
-- steps to let go.
dismissingEmpty : Int -> Option Int
dismissingEmpty cut =
  run
    (cutAfter
      cut
      (scope (owner => defer
        Scope.spawn owner (idle 1)
        idle 4
        Scope.cancel owner
        Scope.spawn owner (finally (forever ()) (idle 12))
        deferPure 1)))

-- From the eighth step on the body has cancelled the scope.  A cut before
-- that reaches the scope first, and the task started afterwards is cut short
-- by it.
test "a scope cancelled while empty keeps its value when a task started afterwards is still ending at the cut" =
  expectEqual
    (None, [])
    (dismissingEmpty 0, filter (cut => dismissingEmpty cut /= Some 1) [8..=30])

-- The scope's one task cancels the scope after two steps, and then takes
-- twelve steps to let go.
dismissedByTask : Int -> Option Int
dismissedByTask cut =
  run
    (cutAfter
      cut
      (scope (owner => defer
        Scope.spawn
          owner
          (deferThen (idle 2) (_ => deferThen (Scope.cancel owner) (_ =>
            finally (forever ()) (idle 12))))
        deferPure 1)))

-- From the fourth step on the task has cancelled the scope.
test "a scope that its only task cancelled keeps its value though its opener is cancelled while the task ends" =
  expectEqual
    (None, [])
    (dismissedByTask 0, filter (cut => dismissedByTask cut /= Some 1) [4..=30])

test "a scope whose opener is cancelled answers its value when every task ran to its end" =
  let got =
    run
      (cutAfter
        6
        (scope (owner => defer
          Scope.spawn owner (shield (idle 40))
          deferPure 7)))
  expectEqual (Some 7) got

-- One racer has the value 1 after three steps; the other waits for good and
-- takes twelve steps to let go.  The region around the race is cut after
-- `cut` steps.  From the tenth on the race has cancelled the other racer; a
-- cut in the steps between the first value and that ends the race's own wait
-- for the value, and the race does not answer.
decided : Int -> Option (Option Int)
decided cut =
  run
    (cutAfter
      cut
      (race [
        deferThen (idle 3) (_ => deferPure 1),
        finally (deferThen (forever ()) (_ => deferPure 2)) (idle 12),
      ]))

test "a race that has cancelled its losers answers its first value though it is cut while they end" =
  expectEqual
    (None, [])
    (decided 0, filter (cut => decided cut /= Some (Some 1)) [10..=34])

-- The next number of a counter.
next : Ref Int -> Int
next n =
  n := !n + 1
  !n

test "one race run twice is two races" =
  let n = Ref 0
  let once = race [liftIO (_ => next n)]
  expectEqual
    (Some 1, Some 2)
    (run (deferThen once (a => deferMap (b => (a, b)) once)))

test "race of nothing is None, of one task its value, and of two that finish in one round the one listed first" =
  expectEqual
    (None, Some 7, Some 1)
    (
      run (race ([] : List (Async <> Int))),
      run (race [deferPure 7]),
      run (race [deferPure 1, deferPure 2]),
    )

test "a race of nothing begun by a cancelled task ends there" =
  let log = Ref []
  let nothing = race ([] : List (Async <> Int))
  let got = run (cancelledBefore (deferThen nothing (_ => note log "went on")))
  expectEqual (None, []) (got, !log)

test "a race cut from outside cancels every racer and does not answer" =
  let log = Ref []
  let racer =
    s => finally (deferThen (forever ()) (_ => deferPure s)) (note log s)
  let got =
    run
      (cutAfter
        6
        (thenNote
          log
          "race answered"
          (race [
            racer "a released",
            racer "b released",
          ])))
  expectEqual (None, ["a released", "b released"]) (got, sort !log)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "awaitAny" false) (mem "bracket" false) (mem "finally" false) (mem "liftIO" false) (mem "newEvent" false) (mem "race" false) (mem "run" false) (mem "setEventInPlace" false) (mem "shield" false) (mem "until" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseName ("async" "task")))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "last" false) (mem "reverse" false) (mem "sort" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTypeSig false "note" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "note" ((PVar "log") (PVar "s")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "s") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EVar "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "yields" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yields" ((PVar "n")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "done") PWild) (EApp (EApp (EVar "deferThen") (EVar "done")) (ELam (PWild) (EVar "yield"))))) (EApp (EVar "deferPure") (ELit LUnit))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTypeSig false "forever" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "forever" (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never")))))))
(DTypeSig false "slowly" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "slowly" ((PVar "log") (PVar "s")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (EVar "s")))))
(DTypeSig false "cutAfter" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "cutAfter" ((PVar "n") (PVar "body")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EVar "body")))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTypeSig false "thenNote" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))))
(DFunDef false "thenNote" ((PVar "log") (PVar "s") (PVar "task")) (EApp (EApp (EVar "deferThen") (EVar "task")) (ELam ((PVar "a")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (EVar "s"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "a")))))))
(DTest false "a scope answers after the tasks spawned through it have ended, though its body finished first" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "scope answered"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "task ended"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "body ended")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7)))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (EListLit (ELit (LString "body ended")) (ELit (LString "task ended")) (ELit (LString "scope answered"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a scope stays open for its tasks to spawn through after its body has finished" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "second") (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "second ended")))))) (DoExpr (EApp (EVar "run") (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "scope answered"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "second"))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "first ended"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "first ended")) (ELit (LString "second ended")) (ELit (LString "scope answered")))) (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))
(DTest false "the tasks of a scope are cancelled with the task that opened it, and the scope does not answer" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "region answered"))) (EApp (EApp (EVar "cutAfter") (ELit (LInt 6))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "slowly") (EVar "log")) (ELit (LString "task released")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the wait")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "task released")) (ELit (LString "region answered"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a scope whose body had finished is cut with its tasks, and the region around it answers None" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (ELit (LInt 6))) (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "after the scope"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "slowly") (EVar "log")) (ELit (LString "task released")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "body ended")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "body ended")) (ELit (LString "task released"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "Scope.cancel cancels the tasks and not the body, which goes on to its value" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "scope answered"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "slowly") (EVar "log")) (ELit (LString "task released")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "body went on")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7)))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (EApp (EVar "Some") (ELit (LString "scope answered"))) (EListLit (ELit (LString "body went on")) (ELit (LString "scope answered")) (ELit (LString "task released"))))) (ETuple (EVar "got") (EApp (EVar "head") (EUnOp "!" (EVar "log"))) (EApp (EVar "sort") (EUnOp "!" (EVar "log"))))))))
(DTest false "Scope.cancel in a region that goes on cancels the tasks of the scope and nothing around them" (EBlock (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (ELit (LInt 200))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "forever") (ELit LUnit)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7)))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EVar "got")))))
(DTest false "a task spawned through a cancelled scope ends at its first wait" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "started")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "went on")))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))))))))) (ELam ((PVar "late")) (EApp (EFieldAccess (EVar "Task") "join") (EVar "late")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "started"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "Scope.join waits for the tasks, and the scope takes more afterwards" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "work") (ELam ((PVar "s")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (EVar "s")))))) (DoExpr (EApp (EVar "run") (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "scope answered"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "work") (ELit (LString "first"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.join") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "joined")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "work") (ELit (LString "second"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.join") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "joined again")))) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "work") (ELit (LString "third"))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "first")) (ELit (LString "joined")) (ELit (LString "second")) (ELit (LString "joined again")) (ELit (LString "third")) (ELit (LString "scope answered")))) (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))
(DTest false "a scope begun by a cancelled task does not start" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EVar "scope") (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "body ran")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "got") (EUnOp "!" (EVar "log")))))))
(DTest false "Scope.join begun by a cancelled task ends there" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.join") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the join")))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "got") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "outsideSpawn" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "outsideSpawn" ((PVar "k")) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "gone") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "late") (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 9)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "late task ended")))))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "outer")) (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "scope answered"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "gone"))))) (ELam (PWild) (EApp (EVar "idle") (EVar "k")))))) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "outer")) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "gone"))))) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "late")))))))))))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))
(DTest false "a task spawned through a scope from outside as its last task ends is waited for" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "filter") (ELam ((PVar "k")) (EBinOp "/=" (EApp (EVar "outsideSpawn") (EVar "k")) (EListLit (ELit (LString "late task ended")) (ELit (LString "scope answered")))))) (ERangeList (ELit (LInt 3)) (ELit (LInt 8)) true))))
(DTypeSig false "joinedLate" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "joinedLate" ((PVar "n")) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "late") (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 9)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "late task ended")))))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "outer")) (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "scope answered"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "idle") (ELit (LInt 6))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "outer")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "late")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.join") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "joined")))))))))))))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))
(DTest false "Scope.join waits for a task spawned from outside before the join has looked again" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp "/=" (EApp (EVar "joinedLate") (EVar "n")) (EListLit (ELit (LString "late task ended")) (ELit (LString "joined")) (ELit (LString "scope answered")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 6)) true))))
(DTest false "cancelling a scope cancels the tasks of a scope that one of its tasks opened" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "inner") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inner task released")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inner body went on")))))))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "inner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (EListLit (ELit (LString "inner task released"))))) (ETuple (EVar "got") (EUnOp "!" (EVar "log")))))))
(DTest false "a scope under shield keeps its tasks through the cancellation around it" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "work") (EApp (EApp (EVar "finally") (EApp (EApp (EVar "deferThen") (EApp (EVar "yields") (ELit (LInt 12)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "task finished")))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "task released"))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (ELit (LInt 4))) (EApp (EVar "shield") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "work"))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 7))) (EListLit (ELit (LString "task finished")) (ELit (LString "task released"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "Scope.cancel ends the tasks of a scope under shield" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "shield") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "slowly") (EVar "log")) (ELit (LString "task released")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7)))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (EListLit (ELit (LString "task released"))))) (ETuple (EVar "got") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "outsider" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "outsider" ((PVar "log")) (EApp (EApp (EVar "finally") (EApp (EApp (EVar "deferThen") (EApp (EVar "yields") (ELit (LInt 40)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "outside finished")))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "outside released")))))
(DTest false "a task started inside an until through a scope from outside is not cut with the until" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "cutAfter") (ELit (LInt 6))) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "outsider") (EVar "log")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7))))))))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "region answered")))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "got")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "region answered")) (ELit (LString "outside finished")) (ELit (LString "outside released"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a task started under a shield through a scope from outside is cancelled with that scope" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "shield") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "outsider") (EVar "log"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (EListLit (ELit (LString "outside released"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a task started in a finalizer through a scope from outside is cancelled with that scope" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "finally") (EApp (EVar "deferPure") (ELit LUnit))) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "outsider") (EVar "log"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (EListLit (ELit (LString "outside released"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "holder" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "holder" ((PVar "log") (PVar "i") (PVar "work")) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "took ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "i")))) (ELit (LString ""))))) (ELam (PWild) (EApp (EApp (EVar "slowly") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "gave ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "i")))) (ELit (LString "")))))) (ELam (PWild) (EVar "work"))))
(DTypeSig false "held" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "held" ((PVar "cut") (PVar "pause")) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "run") (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "cutAfter") (EVar "cut")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "holder") (EVar "log")) (ELit (LInt 3))) (EApp (EVar "forever") (ELit LUnit))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "holder") (EVar "log")) (ELit (LInt 0))) (EApp (EVar "yields") (EVar "pause"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "holder") (EVar "log")) (ELit (LInt 1))) (EApp (EVar "yields") (EBinOp "+" (EVar "pause") (ELit (LInt 1))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (EVar "pause"))) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "holder") (EVar "log")) (ELit (LInt 2))) (EApp (EVar "yields") (EBinOp "+" (EVar "pause") (ELit (LInt 2)))))))))))))))))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "answered"))))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))
(DTypeSig false "settled" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "settled" ((PVar "log")) (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "i")) (EBinOp "==" (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EBinOp "++" (EBinOp "++" (ELit (LString "took ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "i")))) (ELit (LString "")))))) (EVar "log")) (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EBinOp "++" (EBinOp "++" (ELit (LString "gave ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "i")))) (ELit (LString "")))))) (EVar "log"))))) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EBinOp "==" (EApp (EVar "last") (EVar "log")) (EApp (EVar "Some") (ELit (LString "answered"))))))
(DTest false "a scope cut at any step gives back all its tasks took, before the region answers" (EBlock (DoLet false false (PVar "turns") (EApp (EApp (EVar "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EVar "map") (ELam ((PVar "pause")) (ETuple (EVar "cut") (EVar "pause")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 6)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 30)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "cut") (PVar "pause"))) (EApp (EVar "not") (EApp (EVar "settled") (EApp (EApp (EVar "held") (EVar "cut")) (EVar "pause")))))) (EVar "turns"))))))
(DTest false "race answers the first to finish, after the loser has been cancelled and released" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "slow") (EApp (EApp (EVar "finally") (EApp (EApp (EVar "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "slow went on"))) (EApp (EVar "deferPure") (ELit (LString "slow"))))))) (EApp (EApp (EVar "slowly") (EVar "log")) (ELit (LString "slow released"))))) (DoLet false false (PVar "fast") (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LString "fast")))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "race answered"))) (EApp (EVar "race") (EListLit (EVar "slow") (EVar "fast")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LString "fast"))) (EListLit (ELit (LString "slow released")) (ELit (LString "race answered"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "dismissing" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "dismissing" ((PVar "cut")) (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (EVar "cut")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EVar "idle") (ELit (LInt 12)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))))))))))))
(DTest false "a scope that cancelled its tasks answers its value though its opener is cancelled while they end" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EApp (EVar "dismissing") (ELit (LInt 0))) (EApp (EApp (EVar "filter") (ELam ((PVar "cut")) (EBinOp "/=" (EApp (EVar "dismissing") (EVar "cut")) (EApp (EVar "Some") (ELit (LInt 1)))))) (ERangeList (ELit (LInt 6)) (ELit (LInt 30)) true)))))
(DTypeSig false "dismissingEmpty" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "dismissingEmpty" ((PVar "cut")) (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (EVar "cut")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "idle") (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EVar "idle") (ELit (LInt 12)))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))))))))))))))
(DTest false "a scope cancelled while empty keeps its value when a task started afterwards is still ending at the cut" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EApp (EVar "dismissingEmpty") (ELit (LInt 0))) (EApp (EApp (EVar "filter") (ELam ((PVar "cut")) (EBinOp "/=" (EApp (EVar "dismissingEmpty") (EVar "cut")) (EApp (EVar "Some") (ELit (LInt 1)))))) (ERangeList (ELit (LInt 8)) (ELit (LInt 30)) true)))))
(DTypeSig false "dismissedByTask" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "dismissedByTask" ((PVar "cut")) (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (EVar "cut")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EVar "idle") (ELit (LInt 12)))))))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))))))))
(DTest false "a scope that its only task cancelled keeps its value though its opener is cancelled while the task ends" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EApp (EVar "dismissedByTask") (ELit (LInt 0))) (EApp (EApp (EVar "filter") (ELam ((PVar "cut")) (EBinOp "/=" (EApp (EVar "dismissedByTask") (EVar "cut")) (EApp (EVar "Some") (ELit (LInt 1)))))) (ERangeList (ELit (LInt 4)) (ELit (LInt 30)) true)))))
(DTest false "a scope whose opener is cancelled answers its value when every task ran to its end" (EBlock (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (ELit (LInt 6))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "shield") (EApp (EVar "idle") (ELit (LInt 40)))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7)))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EVar "got")))))
(DTypeSig false "decided" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "decided" ((PVar "cut")) (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (EVar "cut")) (EApp (EVar "race") (EListLit (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 3)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))) (EApp (EApp (EVar "finally") (EApp (EApp (EVar "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 2)))))) (EApp (EVar "idle") (ELit (LInt 12)))))))))
(DTest false "a race that has cancelled its losers answers its first value though it is cut while they end" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EApp (EVar "decided") (ELit (LInt 0))) (EApp (EApp (EVar "filter") (ELam ((PVar "cut")) (EBinOp "/=" (EApp (EVar "decided") (EVar "cut")) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 1))))))) (ERangeList (ELit (LInt 10)) (ELit (LInt 34)) true)))))
(DTypeSig false "next" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "next" ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "n")) (EBinOp "+" (EUnOp "!" (EVar "n")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EVar "n")))))
(DTest false "one race run twice is two races" (EBlock (DoLet false false (PVar "n") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "once") (EApp (EVar "race") (EListLit (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "next") (EVar "n"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2))))) (EApp (EVar "run") (EApp (EApp (EVar "deferThen") (EVar "once")) (ELam ((PVar "a")) (EApp (EApp (EVar "deferMap") (ELam ((PVar "b")) (ETuple (EVar "a") (EVar "b")))) (EVar "once")))))))))
(DTest false "race of nothing is None, of one task its value, and of two that finish in one round the one listed first" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 1))))) (ETuple (EApp (EVar "run") (EApp (EVar "race") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")))))) (EApp (EVar "run") (EApp (EVar "race") (EListLit (EApp (EVar "deferPure") (ELit (LInt 7)))))) (EApp (EVar "run") (EApp (EVar "race") (EListLit (EApp (EVar "deferPure") (ELit (LInt 1))) (EApp (EVar "deferPure") (ELit (LInt 2)))))))))
(DTest false "a race of nothing begun by a cancelled task ends there" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "nothing") (EApp (EVar "race") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "deferThen") (EVar "nothing")) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "went on")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "got") (EUnOp "!" (EVar "log")))))))
(DTest false "a race cut from outside cancels every racer and does not answer" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "racer") (ELam ((PVar "s")) (EApp (EApp (EVar "finally") (EApp (EApp (EVar "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "s"))))) (EApp (EApp (EVar "note") (EVar "log")) (EVar "s"))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (ELit (LInt 6))) (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "race answered"))) (EApp (EVar "race") (EListLit (EApp (EVar "racer") (ELit (LString "a released"))) (EApp (EVar "racer") (ELit (LString "b released"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "a released")) (ELit (LString "b released"))))) (ETuple (EVar "got") (EApp (EVar "sort") (EUnOp "!" (EVar "log"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "awaitAny" false) (mem "bracket" false) (mem "finally" false) (mem "liftIO" false) (mem "newEvent" false) (mem "race" false) (mem "run" false) (mem "setEventInPlace" false) (mem "shield" false) (mem "until" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseName ("async" "task")))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "last" false) (mem "reverse" false) (mem "sort" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTypeSig false "note" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "note" ((PVar "log") (PVar "s")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "s") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EMethodRef "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "yields" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yields" ((PVar "n")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "done") PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "done")) (ELam (PWild) (EVar "yield"))))) (EApp (EMethodRef "deferPure") (ELit LUnit))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTypeSig false "forever" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "forever" (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never")))))))
(DTypeSig false "slowly" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "slowly" ((PVar "log") (PVar "s")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (EVar "s")))))
(DTypeSig false "cutAfter" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "cutAfter" ((PVar "n") (PVar "body")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EVar "body")))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTypeSig false "thenNote" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))))
(DFunDef false "thenNote" ((PVar "log") (PVar "s") (PVar "task")) (EApp (EApp (EMethodRef "deferThen") (EVar "task")) (ELam ((PVar "a")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "note") (EVar "log")) (EVar "s"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "a")))))))
(DTest false "a scope answers after the tasks spawned through it have ended, though its body finished first" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "scope answered"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "task ended"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "body ended")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7)))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (EListLit (ELit (LString "body ended")) (ELit (LString "task ended")) (ELit (LString "scope answered"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a scope stays open for its tasks to spawn through after its body has finished" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "second") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "second ended")))))) (DoExpr (EApp (EVar "run") (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "scope answered"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "second"))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "first ended"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "first ended")) (ELit (LString "second ended")) (ELit (LString "scope answered")))) (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))
(DTest false "the tasks of a scope are cancelled with the task that opened it, and the scope does not answer" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "region answered"))) (EApp (EApp (EVar "cutAfter") (ELit (LInt 6))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "slowly") (EVar "log")) (ELit (LString "task released")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the wait")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "task released")) (ELit (LString "region answered"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a scope whose body had finished is cut with its tasks, and the region around it answers None" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (ELit (LInt 6))) (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "after the scope"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "slowly") (EVar "log")) (ELit (LString "task released")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "body ended")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "body ended")) (ELit (LString "task released"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "Scope.cancel cancels the tasks and not the body, which goes on to its value" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "scope answered"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "slowly") (EVar "log")) (ELit (LString "task released")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "body went on")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7)))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (EApp (EVar "Some") (ELit (LString "scope answered"))) (EListLit (ELit (LString "body went on")) (ELit (LString "scope answered")) (ELit (LString "task released"))))) (ETuple (EVar "got") (EApp (EVar "head") (EUnOp "!" (EVar "log"))) (EApp (EVar "sort") (EUnOp "!" (EVar "log"))))))))
(DTest false "Scope.cancel in a region that goes on cancels the tasks of the scope and nothing around them" (EBlock (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (ELit (LInt 200))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "forever") (ELit LUnit)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (ELit (LInt 2)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7)))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EVar "got")))))
(DTest false "a task spawned through a cancelled scope ends at its first wait" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "started")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "went on")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))))))))) (ELam ((PVar "late")) (EApp (EFieldAccess (EVar "Task") "join") (EVar "late")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "started"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "Scope.join waits for the tasks, and the scope takes more afterwards" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "work") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (EVar "s")))))) (DoExpr (EApp (EVar "run") (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "scope answered"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "work") (ELit (LString "first"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.join") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "joined")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "work") (ELit (LString "second"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.join") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "joined again")))) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "work") (ELit (LString "third"))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "first")) (ELit (LString "joined")) (ELit (LString "second")) (ELit (LString "joined again")) (ELit (LString "third")) (ELit (LString "scope answered")))) (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))
(DTest false "a scope begun by a cancelled task does not start" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EVar "scope") (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "body ran")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "got") (EUnOp "!" (EVar "log")))))))
(DTest false "Scope.join begun by a cancelled task ends there" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.join") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "after the join")))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "got") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "outsideSpawn" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "outsideSpawn" ((PVar "k")) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "gone") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "late") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 9)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "late task ended")))))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "outer")) (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "scope answered"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "gone"))))) (ELam (PWild) (EApp (EVar "idle") (EVar "k")))))) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "outer")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "gone"))))) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "late")))))))))))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))
(DTest false "a task spawned through a scope from outside as its last task ends is waited for" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "k")) (EBinOp "/=" (EApp (EVar "outsideSpawn") (EVar "k")) (EListLit (ELit (LString "late task ended")) (ELit (LString "scope answered")))))) (ERangeList (ELit (LInt 3)) (ELit (LInt 8)) true))))
(DTypeSig false "joinedLate" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "joinedLate" ((PVar "n")) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "late") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 9)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "late task ended")))))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "outer")) (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "scope answered"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "idle") (ELit (LInt 6))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "outer")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "late")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.join") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "joined")))))))))))))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))
(DTest false "Scope.join waits for a task spawned from outside before the join has looked again" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp "/=" (EApp (EVar "joinedLate") (EVar "n")) (EListLit (ELit (LString "late task ended")) (ELit (LString "joined")) (ELit (LString "scope answered")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 6)) true))))
(DTest false "cancelling a scope cancels the tasks of a scope that one of its tasks opened" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "inner") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inner task released")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "inner body went on")))))))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "inner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (EListLit (ELit (LString "inner task released"))))) (ETuple (EVar "got") (EUnOp "!" (EVar "log")))))))
(DTest false "a scope under shield keeps its tasks through the cancellation around it" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "work") (EApp (EApp (EVar "finally") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yields") (ELit (LInt 12)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "task finished")))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "task released"))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (ELit (LInt 4))) (EApp (EVar "shield") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "work"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 7))) (EListLit (ELit (LString "task finished")) (ELit (LString "task released"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "Scope.cancel ends the tasks of a scope under shield" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "shield") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EApp (EVar "slowly") (EVar "log")) (ELit (LString "task released")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7)))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (EListLit (ELit (LString "task released"))))) (ETuple (EVar "got") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "outsider" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "outsider" ((PVar "log")) (EApp (EApp (EVar "finally") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yields") (ELit (LInt 40)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "outside finished")))))) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "outside released")))))
(DTest false "a task started inside an until through a scope from outside is not cut with the until" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "cutAfter") (ELit (LInt 6))) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "outsider") (EVar "log")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))))))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "region answered")))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "got")))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "region answered")) (ELit (LString "outside finished")) (ELit (LString "outside released"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a task started under a shield through a scope from outside is cancelled with that scope" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "shield") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "outsider") (EVar "log"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (EListLit (ELit (LString "outside released"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "a task started in a finalizer through a scope from outside is cancelled with that scope" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "finally") (EApp (EMethodRef "deferPure") (ELit LUnit))) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "outsider") (EVar "log"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (EListLit (ELit (LString "outside released"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "holder" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "holder" ((PVar "log") (PVar "i") (PVar "work")) (EApp (EApp (EApp (EVar "bracket") (EApp (EApp (EVar "note") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "took ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "i")))) (ELit (LString ""))))) (ELam (PWild) (EApp (EApp (EVar "slowly") (EVar "log")) (EBinOp "++" (EBinOp "++" (ELit (LString "gave ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "i")))) (ELit (LString "")))))) (ELam (PWild) (EVar "work"))))
(DTypeSig false "held" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "held" ((PVar "cut") (PVar "pause")) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "run") (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "cutAfter") (EVar "cut")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "holder") (EVar "log")) (ELit (LInt 3))) (EApp (EVar "forever") (ELit LUnit))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "holder") (EVar "log")) (ELit (LInt 0))) (EApp (EVar "yields") (EVar "pause"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "holder") (EVar "log")) (ELit (LInt 1))) (EApp (EVar "yields") (EBinOp "+" (EVar "pause") (ELit (LInt 1))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yields") (EVar "pause"))) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "holder") (EVar "log")) (ELit (LInt 2))) (EApp (EVar "yields") (EBinOp "+" (EVar "pause") (ELit (LInt 2)))))))))))))))))))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "answered"))))))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))
(DTypeSig false "settled" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "settled" ((PVar "log")) (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "i")) (EBinOp "==" (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EBinOp "++" (EBinOp "++" (ELit (LString "took ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "i")))) (ELit (LString "")))))) (EVar "log")) (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EBinOp "++" (EBinOp "++" (ELit (LString "gave ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "i")))) (ELit (LString "")))))) (EVar "log"))))) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EBinOp "==" (EApp (EVar "last") (EVar "log")) (EApp (EVar "Some") (ELit (LString "answered"))))))
(DTest false "a scope cut at any step gives back all its tasks took, before the region answers" (EBlock (DoLet false false (PVar "turns") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "pause")) (ETuple (EVar "cut") (EVar "pause")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 6)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 30)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "cut") (PVar "pause"))) (EApp (EVar "not") (EApp (EVar "settled") (EApp (EApp (EVar "held") (EVar "cut")) (EVar "pause")))))) (EVar "turns"))))))
(DTest false "race answers the first to finish, after the loser has been cancelled and released" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "slow") (EApp (EApp (EVar "finally") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "slow went on"))) (EApp (EMethodRef "deferPure") (ELit (LString "slow"))))))) (EApp (EApp (EVar "slowly") (EVar "log")) (ELit (LString "slow released"))))) (DoLet false false (PVar "fast") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LString "fast")))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "race answered"))) (EApp (EVar "race") (EListLit (EVar "slow") (EVar "fast")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LString "fast"))) (EListLit (ELit (LString "slow released")) (ELit (LString "race answered"))))) (ETuple (EVar "got") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTypeSig false "dismissing" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "dismissing" ((PVar "cut")) (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (EVar "cut")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EVar "idle") (ELit (LInt 12)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))))))))))))
(DTest false "a scope that cancelled its tasks answers its value though its opener is cancelled while they end" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EApp (EVar "dismissing") (ELit (LInt 0))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "cut")) (EBinOp "/=" (EApp (EVar "dismissing") (EVar "cut")) (EApp (EVar "Some") (ELit (LInt 1)))))) (ERangeList (ELit (LInt 6)) (ELit (LInt 30)) true)))))
(DTypeSig false "dismissingEmpty" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "dismissingEmpty" ((PVar "cut")) (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (EVar "cut")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "idle") (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EVar "idle") (ELit (LInt 12)))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))))))))))))))
(DTest false "a scope cancelled while empty keeps its value when a task started afterwards is still ending at the cut" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EApp (EVar "dismissingEmpty") (ELit (LInt 0))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "cut")) (EBinOp "/=" (EApp (EVar "dismissingEmpty") (EVar "cut")) (EApp (EVar "Some") (ELit (LInt 1)))))) (ERangeList (ELit (LInt 8)) (ELit (LInt 30)) true)))))
(DTypeSig false "dismissedByTask" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "dismissedByTask" ((PVar "cut")) (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (EVar "cut")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "forever") (ELit LUnit))) (EApp (EVar "idle") (ELit (LInt 12)))))))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))))))))
(DTest false "a scope that its only task cancelled keeps its value though its opener is cancelled while the task ends" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EApp (EVar "dismissedByTask") (ELit (LInt 0))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "cut")) (EBinOp "/=" (EApp (EVar "dismissedByTask") (EVar "cut")) (EApp (EVar "Some") (ELit (LInt 1)))))) (ERangeList (ELit (LInt 4)) (ELit (LInt 30)) true)))))
(DTest false "a scope whose opener is cancelled answers its value when every task ran to its end" (EBlock (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (ELit (LInt 6))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "shield") (EApp (EVar "idle") (ELit (LInt 40)))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7)))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EVar "got")))))
(DTypeSig false "decided" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "decided" ((PVar "cut")) (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (EVar "cut")) (EApp (EVar "race") (EListLit (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 3)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))) (EApp (EApp (EVar "finally") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 2)))))) (EApp (EVar "idle") (ELit (LInt 12)))))))))
(DTest false "a race that has cancelled its losers answers its first value though it is cut while they end" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EApp (EVar "decided") (ELit (LInt 0))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "cut")) (EBinOp "/=" (EApp (EVar "decided") (EVar "cut")) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 1))))))) (ERangeList (ELit (LInt 10)) (ELit (LInt 34)) true)))))
(DTypeSig false "next" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "next" ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "n")) (EBinOp "+" (EUnOp "!" (EVar "n")) (ELit (LInt 1))))) (DoExpr (EUnOp "!" (EVar "n")))))
(DTest false "one race run twice is two races" (EBlock (DoLet false false (PVar "n") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "once") (EApp (EVar "race") (EListLit (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "next") (EVar "n"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2))))) (EApp (EVar "run") (EApp (EApp (EMethodRef "deferThen") (EVar "once")) (ELam ((PVar "a")) (EApp (EApp (EMethodRef "deferMap") (ELam ((PVar "b")) (ETuple (EVar "a") (EVar "b")))) (EVar "once")))))))))
(DTest false "race of nothing is None, of one task its value, and of two that finish in one round the one listed first" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 1))))) (ETuple (EApp (EVar "run") (EApp (EVar "race") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")))))) (EApp (EVar "run") (EApp (EVar "race") (EListLit (EApp (EMethodRef "deferPure") (ELit (LInt 7)))))) (EApp (EVar "run") (EApp (EVar "race") (EListLit (EApp (EMethodRef "deferPure") (ELit (LInt 1))) (EApp (EMethodRef "deferPure") (ELit (LInt 2)))))))))
(DTest false "a race of nothing begun by a cancelled task ends there" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "nothing") (EApp (EVar "race") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EMethodRef "deferThen") (EVar "nothing")) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LString "went on")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EVar "got") (EUnOp "!" (EVar "log")))))))
(DTest false "a race cut from outside cancels every racer and does not answer" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "racer") (ELam ((PVar "s")) (EApp (EApp (EVar "finally") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "forever") (ELit LUnit))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "s"))))) (EApp (EApp (EVar "note") (EVar "log")) (EVar "s"))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EApp (EApp (EVar "cutAfter") (ELit (LInt 6))) (EApp (EApp (EApp (EVar "thenNote") (EVar "log")) (ELit (LString "race answered"))) (EApp (EVar "race") (EListLit (EApp (EVar "racer") (ELit (LString "a released"))) (EApp (EVar "racer") (ELit (LString "b released"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "a released")) (ELit (LString "b released"))))) (ETuple (EVar "got") (EApp (EVar "sort") (EUnOp "!" (EVar "log"))))))))
