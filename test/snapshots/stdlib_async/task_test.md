# META
source_lines=177
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/async/task.mdk`.
--
-- The slow task sleeps 50 milliseconds against a timeout of 5, and the fast
-- one only yields, so a loaded machine does not swap their order.

import async.{
  Async, Event, Task, await, awaitAny, finally, finished, liftIO, newEvent, run,
  setEventInPlace, sleep, timeout, until, waitEvent, yield
}
import async.scope.{Scope, scope}
import async.task.{join}
import time.duration.{millis}
import test.{expectAll, expectEqual, expectFalse, expectTrue}

-- A task that sleeps 50 milliseconds, sets `done`, and answers 9.
slow : Ref Bool -> Async <Clock> Int
slow done = deferThen (sleep (millis 50)) (_ => liftIO (_ => markDone done))

markDone : Ref Bool -> Int
markDone done =
  done := True
  9

test "a join under a timeout answers the value of a task that ends in time" =
  let prog : Async <Clock> (Option (Option Int)) = scope (owner => defer
    task <- Scope.spawnTask
      owner
      (deferThen yield (_ => deferThen yield (_ => deferPure 7)))
    timeout (millis 10000) (join task))
  expectEqual (Some (Some 7)) (run prog)

test "a join under a timeout answers None against a slower task, which still finishes" =
  let done = Ref False
  let prog : Async <Clock> (Option (Option Int), Bool) = scope (owner => defer
    task <- Scope.spawnTask owner (slow done)
    result <- timeout (millis 5) (join task)
    deferPure (result, !done))
  let (result, doneThen) = run prog
  expectAll [
    expectEqual None result,
    expectFalse doneThen,
    expectTrue !done,
  ]

test "a join under a limit reached before it began answers the value of a task that has finished" =
  let past : Async <Clock> (Option (Option Int)) = scope (owner => defer
    task <- Scope.spawnTask owner (deferPure 7)
    _ <- await task
    timeout (millis (-1000)) (join task))
  let set : Async <> (Option (Option Int)) = scope (owner => defer
    task <- Scope.spawnTask owner (deferPure 7)
    _ <- await task
    stop <- liftIO (_ => newEvent ())
    liftIO (_ => setEventInPlace stop)
    until (waitEvent stop) (join task))
  expectEqual (Some (Some 7), Some (Some 7)) (run past, run set)

-- Takes `n` turns, then reaches `limit` and answers 7 in one step.
endsAtLimit : Int -> Event -> Async <> Int
endsAtLimit n limit =
  if n <= 0 then
    liftIO (_ => reachAndAnswer limit)
  else
    deferThen yield (_ => endsAtLimit (n - 1) limit)

reachAndAnswer : Event -> Int
reachAndAnswer limit =
  setEventInPlace limit
  7

test "a join whose task ends in the step its limit is reached answers None, and the value is still there" =
  let prog : Async <> (Option (Option Int), Option Int, Option Int) = scope
    (owner => defer
      limit <- liftIO (_ => newEvent ())
      task <- Scope.spawnTask owner (endsAtLimit 12 limit)
      cut <- until (waitEvent limit) (join task)
      again <- join task
      deferPure (cut, finished task, again))
  expectEqual (None, Some 7, Some 7) (run prog)

test "a join cut when another task ends its region answers None, and the task still finishes" =
  let done = Ref False
  let prog : Async <Clock> (Option (Option Int), Bool) = scope (owner => defer
    task <- Scope.spawnTask owner (slow done)
    stop <- liftIO (_ => newEvent ())
    _ <- Scope.spawn
      owner
      (deferThen yield (_ => liftIO (_ => setEventInPlace stop)))
    result <- until (waitEvent stop) (join task)
    deferPure (result, !done))
  let (result, doneThen) = run prog
  expectAll [
    expectEqual None result,
    expectFalse doneThen,
    expectTrue !done,
  ]

-- `n` steps that do nothing, none of them a place where a task is cancelled:
-- the steps a region's watcher takes to cancel it.  The helper of
-- stdlib/async_cancel_test.mdk again: one shared copy would need a new stdlib
-- export, because no module both test files import can hold it.
-- lint-disable-next-line rule-duplicate-body
idle : Int -> Async e Unit
idle n =
  if n <= 0 then deferPure () else deferThen (deferPure ()) (_ => idle (n - 1))

-- A task that waits on an event nothing sets.
parked : Unit -> Async e Int
parked _ = deferThen (liftIO (_ => newEvent ())) (never => deferThen (awaitAny [
  waitEvent never,
]) (_ =>
  deferPure 1))

tells : Ref (List (Option Int)) -> Task Int -> Async e Unit
tells log task =
  deferThen (join task) (seen => liftIO (_ => log := seen :: !log))

-- A task that waits for another with `join`, both cancelled together.  The
-- waiting task is the region's own or one spawned after the other, so that
-- either may end first.
cancelledTogether : Bool -> (Option Unit, List (Option Int))
cancelledTogether waitInRegionTask =
  let log = Ref []
  let prog : Async <> (Option Unit) = scope (owner => defer
    stop <- liftIO (_ => newEvent ())
    Scope.spawn
      owner
      (deferThen yield (_ => deferThen yield (_ => liftIO (_ =>
        setEventInPlace stop))))
    until
      (waitEvent stop)
      (scope (inner => defer
        task <- Scope.spawnTask inner (parked ())
        if waitInRegionTask then
          tells log task
        else
          deferThen (Scope.spawn inner (tells log task)) (_ =>
            deferMap (_ => ()) (parked ())))))
  (run prog, !log)

test "a join by a task cancelled with the task it waits for ends there, and answers nothing" =
  expectEqual
    [(None, []), (None, [])]
    [cancelledTogether True, cancelledTogether False]

-- Asks about `task` from a finalizer, which the cancellation that ended
-- `task` does not end, under a timeout 200 milliseconds away.
tellsAfterwards : Ref (List (Option (Option Int))) ->
  Task Int ->
  Async <Clock | e> Unit
tellsAfterwards log task = deferThen (timeout
  (millis 200)
  (join task)) (seen => liftIO (_ => log := seen :: !log))

test "a join under a timeout answers None inside Some for a task cancelled with its region, and does not wait its timeout out" =
  let log = Ref []
  let prog : Async <Clock> (Option Int) = defer
    stop <- liftIO (_ => newEvent ())
    until
      (waitEvent stop)
      (scope (owner => defer
        task <- Scope.spawnTask owner (parked ())
        liftIO (_ => setEventInPlace stop)
        finally (parked ()) (tellsAfterwards log task)))
  expectEqual (None, [Some None]) (run prog, !log)

test "a join begun by a cancelled task does not answer, though its task has finished" =
  let log = Ref []
  let prog : Async <> (Option Unit) = scope (owner => defer
    task <- Scope.spawnTask owner (deferPure 7)
    _ <- await task
    stop <- liftIO (_ => newEvent ())
    until (waitEvent stop) (defer
      liftIO (_ => setEventInPlace stop)
      idle 6
      tells log task))
  expectEqual (None, []) (run prog, !log)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "Task" false) (mem "await" false) (mem "awaitAny" false) (mem "finally" false) (mem "finished" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "sleep" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("async" "task") ((mem "join" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DTypeSig false "slow" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int"))))
(DFunDef false "slow" ((PVar "done")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 50))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "markDone") (EVar "done")))))))
(DTypeSig false "markDone" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "markDone" ((PVar "done")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "done")) (EVar "True"))) (DoExpr (ELit (LInt 9)))))
(DTest false "a join under a timeout answers the value of a task that ends in time" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7))))))))) (ELam ((PVar "task")) (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 10000)))) (EApp (EVar "join") (EVar "task"))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 7))))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a join under a timeout answers None against a slower task, which still finishes" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EVar "join") (EVar "task")))) (ELam ((PVar "result")) (EApp (EVar "deferPure") (ETuple (EVar "result") (EUnOp "!" (EVar "done")))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyCon "Bool"))))) (DoLet false false (PTuple (PVar "result") (PVar "doneThen")) (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "result")) (EApp (EVar "expectFalse") (EVar "doneThen")) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "done"))))))))
(DTest false "a join under a limit reached before it began answers the value of a task that has finished" (EBlock (DoLet false false (PVar "past") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000))))) (EApp (EVar "join") (EVar "task"))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false false (PVar "set") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "join") (EVar "task"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 7)))))) (ETuple (EApp (EVar "run") (EVar "past")) (EApp (EVar "run") (EVar "set")))))))
(DTypeSig false "endsAtLimit" (TyFun (TyCon "Int") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")))))
(DFunDef false "endsAtLimit" ((PVar "n") (PVar "limit")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "reachAndAnswer") (EVar "limit")))) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "endsAtLimit") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "limit"))))))
(DTypeSig false "reachAndAnswer" (TyFun (TyCon "Event") (TyCon "Int")))
(DFunDef false "reachAndAnswer" ((PVar "limit")) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "limit"))) (DoExpr (ELit (LInt 7)))))
(DTest false "a join whose task ends in the step its limit is reached answers None, and the value is still there" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "limit")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "endsAtLimit") (ELit (LInt 12))) (EVar "limit")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "limit"))) (EApp (EVar "join") (EVar "task")))) (ELam ((PVar "cut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "join") (EVar "task"))) (ELam ((PVar "again")) (EApp (EVar "deferPure") (ETuple (EVar "cut") (EApp (EVar "finished") (EVar "task")) (EVar "again"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 7))))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a join cut when another task ends its region answers None, and the task still finishes" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "join") (EVar "task")))) (ELam ((PVar "result")) (EApp (EVar "deferPure") (ETuple (EVar "result") (EUnOp "!" (EVar "done")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyCon "Bool"))))) (DoLet false false (PTuple (PVar "result") (PVar "doneThen")) (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "result")) (EApp (EVar "expectFalse") (EVar "doneThen")) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "done"))))))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EVar "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "parked" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "parked" (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never"))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))))))
(DTypeSig false "tells" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "tells" ((PVar "log") (PVar "task")) (EApp (EApp (EVar "deferThen") (EApp (EVar "join") (EVar "task"))) (ELam ((PVar "seen")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "seen") (EUnOp "!" (EVar "log")))))))))
(DTypeSig false "cancelledTogether" (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "Option") (TyCon "Unit")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "cancelledTogether" ((PVar "waitInRegionTask")) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "inner")) (EApp (EVar "parked") (ELit LUnit)))) (ELam ((PVar "task")) (EIf (EVar "waitInRegionTask") (EApp (EApp (EVar "tells") (EVar "log")) (EVar "task")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "tells") (EVar "log")) (EVar "task")))) (ELam (PWild) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "parked") (ELit LUnit))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyCon "Unit"))))) (DoExpr (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "log"))))))
(DTest false "a join by a task cancelled with the task it waits for ends there, and answers nothing" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "None") (EListLit)) (ETuple (EVar "None") (EListLit)))) (EListLit (EApp (EVar "cancelledTogether") (EVar "True")) (EApp (EVar "cancelledTogether") (EVar "False")))))
(DTypeSig false "tellsAfterwards" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "tellsAfterwards" ((PVar "log") (PVar "task")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 200)))) (EApp (EVar "join") (EVar "task")))) (ELam ((PVar "seen")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "seen") (EUnOp "!" (EVar "log")))))))))
(DTest false "a join under a timeout answers None inside Some for a task cancelled with its region, and does not wait its timeout out" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "parked") (ELit LUnit)))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "parked") (ELit LUnit))) (EApp (EApp (EVar "tellsAfterwards") (EVar "log")) (EVar "task")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (EApp (EVar "Some") (EVar "None"))))) (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "log")))))))
(DTest false "a join begun by a cancelled task does not answer, though its task has finished" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "tells") (EVar "log")) (EVar "task"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyCon "Unit"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "log")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "Task" false) (mem "await" false) (mem "awaitAny" false) (mem "finally" false) (mem "finished" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "sleep" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("async" "task") ((mem "join" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DTypeSig false "slow" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int"))))
(DFunDef false "slow" ((PVar "done")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 50))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "markDone") (EVar "done")))))))
(DTypeSig false "markDone" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "markDone" ((PVar "done")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "done")) (EVar "True"))) (DoExpr (ELit (LInt 9)))))
(DTest false "a join under a timeout answers the value of a task that ends in time" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))))))) (ELam ((PVar "task")) (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 10000)))) (EApp (EVar "join") (EVar "task"))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 7))))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a join under a timeout answers None against a slower task, which still finishes" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EVar "join") (EVar "task")))) (ELam ((PVar "result")) (EApp (EMethodRef "deferPure") (ETuple (EVar "result") (EUnOp "!" (EVar "done")))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyCon "Bool"))))) (DoLet false false (PTuple (PVar "result") (PVar "doneThen")) (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "result")) (EApp (EVar "expectFalse") (EVar "doneThen")) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "done"))))))))
(DTest false "a join under a limit reached before it began answers the value of a task that has finished" (EBlock (DoLet false false (PVar "past") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000))))) (EApp (EVar "join") (EVar "task"))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false false (PVar "set") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "join") (EVar "task"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 7)))))) (ETuple (EApp (EVar "run") (EVar "past")) (EApp (EVar "run") (EVar "set")))))))
(DTypeSig false "endsAtLimit" (TyFun (TyCon "Int") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")))))
(DFunDef false "endsAtLimit" ((PVar "n") (PVar "limit")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "reachAndAnswer") (EVar "limit")))) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "endsAtLimit") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "limit"))))))
(DTypeSig false "reachAndAnswer" (TyFun (TyCon "Event") (TyCon "Int")))
(DFunDef false "reachAndAnswer" ((PVar "limit")) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "limit"))) (DoExpr (ELit (LInt 7)))))
(DTest false "a join whose task ends in the step its limit is reached answers None, and the value is still there" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "limit")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "endsAtLimit") (ELit (LInt 12))) (EVar "limit")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "limit"))) (EApp (EVar "join") (EVar "task")))) (ELam ((PVar "cut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "join") (EVar "task"))) (ELam ((PVar "again")) (EApp (EMethodRef "deferPure") (ETuple (EVar "cut") (EApp (EVar "finished") (EVar "task")) (EVar "again"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 7))))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a join cut when another task ends its region answers None, and the task still finishes" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "join") (EVar "task")))) (ELam ((PVar "result")) (EApp (EMethodRef "deferPure") (ETuple (EVar "result") (EUnOp "!" (EVar "done")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyCon "Bool"))))) (DoLet false false (PTuple (PVar "result") (PVar "doneThen")) (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "result")) (EApp (EVar "expectFalse") (EVar "doneThen")) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "done"))))))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EMethodRef "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "parked" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "parked" (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))))))
(DTypeSig false "tells" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "tells" ((PVar "log") (PVar "task")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "join") (EVar "task"))) (ELam ((PVar "seen")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "seen") (EUnOp "!" (EVar "log")))))))))
(DTypeSig false "cancelledTogether" (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "Option") (TyCon "Unit")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "cancelledTogether" ((PVar "waitInRegionTask")) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "inner")) (EApp (EVar "parked") (ELit LUnit)))) (ELam ((PVar "task")) (EIf (EVar "waitInRegionTask") (EApp (EApp (EVar "tells") (EVar "log")) (EVar "task")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "tells") (EVar "log")) (EVar "task")))) (ELam (PWild) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "parked") (ELit LUnit))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyCon "Unit"))))) (DoExpr (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "log"))))))
(DTest false "a join by a task cancelled with the task it waits for ends there, and answers nothing" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "None") (EListLit)) (ETuple (EVar "None") (EListLit)))) (EListLit (EApp (EVar "cancelledTogether") (EVar "True")) (EApp (EVar "cancelledTogether") (EVar "False")))))
(DTypeSig false "tellsAfterwards" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "tellsAfterwards" ((PVar "log") (PVar "task")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 200)))) (EApp (EVar "join") (EVar "task")))) (ELam ((PVar "seen")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "seen") (EUnOp "!" (EVar "log")))))))))
(DTest false "a join under a timeout answers None inside Some for a task cancelled with its region, and does not wait its timeout out" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "parked") (ELit LUnit)))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "parked") (ELit LUnit))) (EApp (EApp (EVar "tellsAfterwards") (EVar "log")) (EVar "task")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (EApp (EVar "Some") (EVar "None"))))) (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "log")))))))
(DTest false "a join begun by a cancelled task does not answer, though its task has finished" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "tells") (EVar "log")) (EVar "task"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyCon "Unit"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "log")))))))
