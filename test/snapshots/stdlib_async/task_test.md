# META
source_lines=164
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/async/task.mdk`.
--
-- The slow task sleeps 50 milliseconds against a deadline of 5, and the fast
-- one only yields, so a loaded machine does not swap their order.

import async.{
  Async, Task, await, awaitAny, finally, liftIO, newEvent, run, setEventInPlace,
  sleep, until, waitEvent, yield
}
import async.cancel_token.{CancelToken}
import async.deadline.{Deadline}
import async.scope.{Scope, scope}
import async.task.{AwaitResult(..), awaitUntil}
import time.duration.{millis}
import test.{expectAll, expectEqual, expectFalse, expectTrue}

-- A task that sleeps 50 milliseconds, sets `done`, and answers 9.
slow : Ref Bool -> Async <Clock> Int
slow done = deferThen (sleep (millis 50)) (_ => liftIO (_ => markDone done))

markDone : Ref Bool -> Int
markDone done =
  done := True
  9

test "awaitUntil answers Finished for a task that ends in time" =
  let prog : Async <Clock> (AwaitResult Int) = scope (owner => defer
    task <- Scope.spawnTask
      owner
      (deferThen yield (_ => deferThen yield (_ => deferPure 7)))
    deadline <- Deadline.after (millis 10000)
    awaitUntil task deadline CancelToken.never)
  expectEqual (Finished 7) (run prog)

test "awaitUntil answers AwaitTimedOut against a slower task, which still finishes" =
  let done = Ref False
  let prog : Async <Clock> (AwaitResult Int, Bool) = scope (owner => defer
    task <- Scope.spawnTask owner (slow done)
    deadline <- Deadline.after (millis 5)
    result <- awaitUntil task deadline CancelToken.never
    deferPure (result, !done))
  let (result, doneThen) = run prog
  expectAll [
    expectEqual AwaitTimedOut result,
    expectFalse doneThen,
    expectTrue !done,
  ]

test "awaitUntil answers AwaitCancelled when another task cancels the token" =
  let done = Ref False
  let prog : Async <Clock> (AwaitResult Int, Bool) = scope (owner => defer
    task <- Scope.spawnTask owner (slow done)
    token <- CancelToken.new ()
    _ <- Scope.spawn owner (deferThen yield (_ => CancelToken.cancel token))
    result <- awaitUntil task Deadline.never token
    deferPure (result, !done))
  let (result, doneThen) = run prog
  expectAll [
    expectEqual AwaitCancelled result,
    expectFalse doneThen,
    expectTrue !done,
  ]

test "awaitUntil answers Finished for a finished task even when cancelled and past the deadline" =
  let prog : Async <Clock> (AwaitResult Int) = scope (owner => defer
    task <- Scope.spawnTask owner (deferPure 7)
    _ <- await task
    token <- CancelToken.new ()
    _ <- CancelToken.cancel token
    deadline <- Deadline.after (millis (-1000))
    awaitUntil task deadline token)
  expectEqual (Finished 7) (run prog)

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

tells : Ref (List String) -> Task Int -> Async <Clock | e> Unit
tells log task = deferThen (awaitUntil
  task
  Deadline.never
  CancelToken.never) (seen => liftIO (_ => log := debug seen :: !log))

-- A task that waits for another with `awaitUntil`, both cancelled together.
-- The waiting task is the region's own or one spawned after the other, so
-- that either may end first.
cancelledTogether : Bool -> <Clock> (Option Unit, List String)
cancelledTogether waitInRegionTask =
  let log = Ref []
  let prog : Async <Clock> (Option Unit) = scope (owner => defer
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

test "awaitUntil by a task cancelled with the task it waits for ends there, and answers nothing" =
  expectEqual
    [(None, []), (None, [])]
    [cancelledTogether True, cancelledTogether False]

-- Asks about `task` from a finalizer, which the cancellation that ended
-- `task` does not end, against a deadline 200 milliseconds away.
tellsAfterwards : Ref (List String) -> Task Int -> Async <Clock | e> Unit
tellsAfterwards log task = defer
  soon <- Deadline.after (millis 200)
  seen <- awaitUntil task soon CancelToken.never
  liftIO (_ => log := debug seen :: !log)

test "awaitUntil answers AwaitCancelled for a task cancelled with its region, and does not wait its deadline out" =
  let log = Ref []
  let prog : Async <Clock> (Option Int) = defer
    stop <- liftIO (_ => newEvent ())
    until
      (waitEvent stop)
      (scope (owner => defer
        task <- Scope.spawnTask owner (parked ())
        liftIO (_ => setEventInPlace stop)
        finally (parked ()) (tellsAfterwards log task)))
  expectEqual (None, ["AwaitCancelled"]) (run prog, !log)

test "awaitUntil begun by a cancelled task does not answer, though its task has finished" =
  let log = Ref []
  let prog : Async <Clock> (Option Unit) = scope (owner => defer
    task <- Scope.spawnTask owner (deferPure 7)
    _ <- await task
    stop <- liftIO (_ => newEvent ())
    until (waitEvent stop) (defer
      liftIO (_ => setEventInPlace stop)
      idle 6
      tells log task))
  expectEqual (None, []) (run prog, !log)

test "awaitUntil reports cancellation before the deadline" =
  let done = Ref False
  let prog : Async <Clock> (AwaitResult Int) = scope (owner => defer
    task <- Scope.spawnTask owner (slow done)
    token <- CancelToken.new ()
    _ <- CancelToken.cancel token
    deadline <- Deadline.after (millis (-1000))
    awaitUntil task deadline token)
  expectEqual AwaitCancelled (run prog)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Task" false) (mem "await" false) (mem "awaitAny" false) (mem "finally" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "sleep" false) (mem "until" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("async" "task") ((mem "AwaitResult" true) (mem "awaitUntil" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DTypeSig false "slow" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int"))))
(DFunDef false "slow" ((PVar "done")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 50))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "markDone") (EVar "done")))))))
(DTypeSig false "markDone" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "markDone" ((PVar "done")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "done")) (EVar "True"))) (DoExpr (ELit (LInt 9)))))
(DTest false "awaitUntil answers Finished for a task that ends in time" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7))))))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10000))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "CancelToken.never")))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "AwaitResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Finished") (ELit (LInt 7)))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "awaitUntil answers AwaitTimedOut against a slower task, which still finishes" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5))))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "result")) (EApp (EVar "deferPure") (ETuple (EVar "result") (EUnOp "!" (EVar "done")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "AwaitResult") (TyCon "Int")) (TyCon "Bool"))))) (DoLet false false (PTuple (PVar "result") (PVar "doneThen")) (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "AwaitTimedOut")) (EVar "result")) (EApp (EVar "expectFalse") (EVar "doneThen")) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "done"))))))))
(DTest false "awaitUntil answers AwaitCancelled when another task cancels the token" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "result")) (EApp (EVar "deferPure") (ETuple (EVar "result") (EUnOp "!" (EVar "done")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "AwaitResult") (TyCon "Int")) (TyCon "Bool"))))) (DoLet false false (PTuple (PVar "result") (PVar "doneThen")) (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "AwaitCancelled")) (EVar "result")) (EApp (EVar "expectFalse") (EVar "doneThen")) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "done"))))))))
(DTest false "awaitUntil answers Finished for a finished task even when cancelled and past the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000)))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "token")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "AwaitResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Finished") (ELit (LInt 7)))) (EApp (EVar "run") (EVar "prog"))))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EVar "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "parked" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "parked" (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never"))))) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 1))))))))
(DTypeSig false "tells" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "tells" ((PVar "log") (PVar "task")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "Deadline.never")) (EVar "CancelToken.never"))) (ELam ((PVar "seen")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EApp (EVar "debug") (EVar "seen")) (EUnOp "!" (EVar "log")))))))))
(DTypeSig false "cancelledTogether" (TyFun (TyCon "Bool") (TyEffect ("Clock") None (TyTuple (TyApp (TyCon "Option") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "cancelledTogether" ((PVar "waitInRegionTask")) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "inner")) (EApp (EVar "parked") (ELit LUnit)))) (ELam ((PVar "task")) (EIf (EVar "waitInRegionTask") (EApp (EApp (EVar "tells") (EVar "log")) (EVar "task")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "tells") (EVar "log")) (EVar "task")))) (ELam (PWild) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "parked") (ELit LUnit))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyCon "Unit"))))) (DoExpr (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "log"))))))
(DTest false "awaitUntil by a task cancelled with the task it waits for ends there, and answers nothing" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "None") (EListLit)) (ETuple (EVar "None") (EListLit)))) (EListLit (EApp (EVar "cancelledTogether") (EVar "True")) (EApp (EVar "cancelledTogether") (EVar "False")))))
(DTypeSig false "tellsAfterwards" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "tellsAfterwards" ((PVar "log") (PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 200))))) (ELam ((PVar "soon")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "soon")) (EVar "CancelToken.never"))) (ELam ((PVar "seen")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EApp (EVar "debug") (EVar "seen")) (EUnOp "!" (EVar "log")))))))))))
(DTest false "awaitUntil answers AwaitCancelled for a task cancelled with its region, and does not wait its deadline out" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "parked") (ELit LUnit)))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "parked") (ELit LUnit))) (EApp (EApp (EVar "tellsAfterwards") (EVar "log")) (EVar "task")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "AwaitCancelled"))))) (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "log")))))))
(DTest false "awaitUntil begun by a cancelled task does not answer, though its task has finished" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "tells") (EVar "log")) (EVar "task"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyCon "Unit"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "log")))))))
(DTest false "awaitUntil reports cancellation before the deadline" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000)))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "token")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "AwaitResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "AwaitCancelled")) (EApp (EVar "run") (EVar "prog"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Task" false) (mem "await" false) (mem "awaitAny" false) (mem "finally" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "sleep" false) (mem "until" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("async" "task") ((mem "AwaitResult" true) (mem "awaitUntil" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DTypeSig false "slow" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int"))))
(DFunDef false "slow" ((PVar "done")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 50))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "markDone") (EVar "done")))))))
(DTypeSig false "markDone" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "markDone" ((PVar "done")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "done")) (EVar "True"))) (DoExpr (ELit (LInt 9)))))
(DTest false "awaitUntil answers Finished for a task that ends in time" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10000))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "CancelToken.never")))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "AwaitResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Finished") (ELit (LInt 7)))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "awaitUntil answers AwaitTimedOut against a slower task, which still finishes" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5))))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "result")) (EApp (EMethodRef "deferPure") (ETuple (EVar "result") (EUnOp "!" (EVar "done")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "AwaitResult") (TyCon "Int")) (TyCon "Bool"))))) (DoLet false false (PTuple (PVar "result") (PVar "doneThen")) (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "AwaitTimedOut")) (EVar "result")) (EApp (EVar "expectFalse") (EVar "doneThen")) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "done"))))))))
(DTest false "awaitUntil answers AwaitCancelled when another task cancels the token" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "result")) (EApp (EMethodRef "deferPure") (ETuple (EVar "result") (EUnOp "!" (EVar "done")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "AwaitResult") (TyCon "Int")) (TyCon "Bool"))))) (DoLet false false (PTuple (PVar "result") (PVar "doneThen")) (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "AwaitCancelled")) (EVar "result")) (EApp (EVar "expectFalse") (EVar "doneThen")) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "done"))))))))
(DTest false "awaitUntil answers Finished for a finished task even when cancelled and past the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000)))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "token")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "AwaitResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Finished") (ELit (LInt 7)))) (EApp (EVar "run") (EVar "prog"))))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EMethodRef "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "parked" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "parked" (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 1))))))))
(DTypeSig false "tells" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "tells" ((PVar "log") (PVar "task")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "Deadline.never")) (EVar "CancelToken.never"))) (ELam ((PVar "seen")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EApp (EMethodRef "debug") (EVar "seen")) (EUnOp "!" (EVar "log")))))))))
(DTypeSig false "cancelledTogether" (TyFun (TyCon "Bool") (TyEffect ("Clock") None (TyTuple (TyApp (TyCon "Option") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "cancelledTogether" ((PVar "waitInRegionTask")) (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "inner")) (EApp (EVar "parked") (ELit LUnit)))) (ELam ((PVar "task")) (EIf (EVar "waitInRegionTask") (EApp (EApp (EVar "tells") (EVar "log")) (EVar "task")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "tells") (EVar "log")) (EVar "task")))) (ELam (PWild) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "parked") (ELit LUnit))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyCon "Unit"))))) (DoExpr (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "log"))))))
(DTest false "awaitUntil by a task cancelled with the task it waits for ends there, and answers nothing" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "None") (EListLit)) (ETuple (EVar "None") (EListLit)))) (EListLit (EApp (EVar "cancelledTogether") (EVar "True")) (EApp (EVar "cancelledTogether") (EVar "False")))))
(DTypeSig false "tellsAfterwards" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Task") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "tellsAfterwards" ((PVar "log") (PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 200))))) (ELam ((PVar "soon")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "soon")) (EVar "CancelToken.never"))) (ELam ((PVar "seen")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EApp (EMethodRef "debug") (EVar "seen")) (EUnOp "!" (EVar "log")))))))))))
(DTest false "awaitUntil answers AwaitCancelled for a task cancelled with its region, and does not wait its deadline out" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "parked") (ELit LUnit)))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "parked") (ELit LUnit))) (EApp (EApp (EVar "tellsAfterwards") (EVar "log")) (EVar "task")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (ELit (LString "AwaitCancelled"))))) (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "log")))))))
(DTest false "awaitUntil begun by a cancelled task does not answer, though its task has finished" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EApp (EApp (EVar "tells") (EVar "log")) (EVar "task"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyCon "Unit"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit))) (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "log")))))))
(DTest false "awaitUntil reports cancellation before the deadline" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000)))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "token")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "AwaitResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "AwaitCancelled")) (EApp (EVar "run") (EVar "prog"))))))
