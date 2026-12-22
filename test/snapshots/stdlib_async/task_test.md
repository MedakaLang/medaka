# META
source_lines=77
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/async/task.mdk`.
--
-- The slow task sleeps 50 milliseconds against a deadline of 5, and the fast
-- one only yields, so a loaded machine does not swap their order.

import async.{Async, await, liftIO, run, sleep, spawn, spawnTask, yield}
import async.cancel_token.{CancelToken}
import async.deadline.{Deadline}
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
  let prog : Async <Clock> (AwaitResult Int) = defer
    task <- spawnTask
      (deferThen yield (_ => deferThen yield (_ => deferPure 7)))
    deadline <- Deadline.after (millis 10000)
    awaitUntil task deadline CancelToken.never
  expectEqual (Finished 7) (run prog)

test "awaitUntil answers AwaitTimedOut against a slower task, which still finishes" =
  let done = Ref False
  let prog : Async <Clock> (AwaitResult Int, Bool) = defer
    task <- spawnTask (slow done)
    deadline <- Deadline.after (millis 5)
    result <- awaitUntil task deadline CancelToken.never
    deferPure (result, !done)
  let (result, doneThen) = run prog
  expectAll [
    expectEqual AwaitTimedOut result,
    expectFalse doneThen,
    expectTrue !done,
  ]

test "awaitUntil answers AwaitCancelled when another task cancels the token" =
  let done = Ref False
  let prog : Async <Clock> (AwaitResult Int, Bool) = defer
    task <- spawnTask (slow done)
    token <- CancelToken.new ()
    _ <- spawn (deferThen yield (_ => CancelToken.cancel token))
    result <- awaitUntil task Deadline.never token
    deferPure (result, !done)
  let (result, doneThen) = run prog
  expectAll [
    expectEqual AwaitCancelled result,
    expectFalse doneThen,
    expectTrue !done,
  ]

test "awaitUntil answers Finished for a finished task even when cancelled and past the deadline" =
  let prog : Async <Clock> (AwaitResult Int) = defer
    task <- spawnTask (deferPure 7)
    _ <- await task
    token <- CancelToken.new ()
    _ <- CancelToken.cancel token
    deadline <- Deadline.after (millis (-1000))
    awaitUntil task deadline token
  expectEqual (Finished 7) (run prog)

test "awaitUntil reports cancellation before the deadline" =
  let done = Ref False
  let prog : Async <Clock> (AwaitResult Int) = defer
    task <- spawnTask (slow done)
    token <- CancelToken.new ()
    _ <- CancelToken.cancel token
    deadline <- Deadline.after (millis (-1000))
    awaitUntil task deadline token
  expectEqual AwaitCancelled (run prog)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "await" false) (mem "liftIO" false) (mem "run" false) (mem "sleep" false) (mem "spawn" false) (mem "spawnTask" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "task") ((mem "AwaitResult" true) (mem "awaitUntil" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DTypeSig false "slow" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int"))))
(DFunDef false "slow" ((PVar "done")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 50))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "markDone") (EVar "done")))))))
(DTypeSig false "markDone" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "markDone" ((PVar "done")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "done")) (EVar "True"))) (DoExpr (ELit (LInt 9)))))
(DTest false "awaitUntil answers Finished for a task that ends in time" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "deferPure") (ELit (LInt 7))))))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10000))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "CancelToken.never")))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "AwaitResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Finished") (ELit (LInt 7)))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "awaitUntil answers AwaitTimedOut against a slower task, which still finishes" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5))))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "result")) (EApp (EVar "deferPure") (ETuple (EVar "result") (EUnOp "!" (EVar "done")))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "AwaitResult") (TyCon "Int")) (TyCon "Bool"))))) (DoLet false false (PTuple (PVar "result") (PVar "doneThen")) (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "AwaitTimedOut")) (EVar "result")) (EApp (EVar "expectFalse") (EVar "doneThen")) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "done"))))))))
(DTest false "awaitUntil answers AwaitCancelled when another task cancels the token" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "result")) (EApp (EVar "deferPure") (ETuple (EVar "result") (EUnOp "!" (EVar "done")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "AwaitResult") (TyCon "Int")) (TyCon "Bool"))))) (DoLet false false (PTuple (PVar "result") (PVar "doneThen")) (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "AwaitCancelled")) (EVar "result")) (EApp (EVar "expectFalse") (EVar "doneThen")) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "done"))))))))
(DTest false "awaitUntil answers Finished for a finished task even when cancelled and past the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EVar "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000)))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "token")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "AwaitResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Finished") (ELit (LInt 7)))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "awaitUntil reports cancellation before the deadline" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000)))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "token")))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "AwaitResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "AwaitCancelled")) (EApp (EVar "run") (EVar "prog"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "await" false) (mem "liftIO" false) (mem "run" false) (mem "sleep" false) (mem "spawn" false) (mem "spawnTask" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "task") ((mem "AwaitResult" true) (mem "awaitUntil" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DTypeSig false "slow" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int"))))
(DFunDef false "slow" ((PVar "done")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 50))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "markDone") (EVar "done")))))))
(DTypeSig false "markDone" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "markDone" ((PVar "done")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "done")) (EVar "True"))) (DoExpr (ELit (LInt 9)))))
(DTest false "awaitUntil answers Finished for a task that ends in time" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit (LInt 7))))))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10000))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "CancelToken.never")))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "AwaitResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Finished") (ELit (LInt 7)))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "awaitUntil answers AwaitTimedOut against a slower task, which still finishes" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5))))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "result")) (EApp (EMethodRef "deferPure") (ETuple (EVar "result") (EUnOp "!" (EVar "done")))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "AwaitResult") (TyCon "Int")) (TyCon "Bool"))))) (DoLet false false (PTuple (PVar "result") (PVar "doneThen")) (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "AwaitTimedOut")) (EVar "result")) (EApp (EVar "expectFalse") (EVar "doneThen")) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "done"))))))))
(DTest false "awaitUntil answers AwaitCancelled when another task cancels the token" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "result")) (EApp (EMethodRef "deferPure") (ETuple (EVar "result") (EUnOp "!" (EVar "done")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "AwaitResult") (TyCon "Int")) (TyCon "Bool"))))) (DoLet false false (PTuple (PVar "result") (PVar "doneThen")) (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "AwaitCancelled")) (EVar "result")) (EApp (EVar "expectFalse") (EVar "doneThen")) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "done"))))))))
(DTest false "awaitUntil answers Finished for a finished task even when cancelled and past the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EMethodRef "deferPure") (ELit (LInt 7))))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "task"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000)))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "token")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "AwaitResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Finished") (ELit (LInt 7)))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "awaitUntil reports cancellation before the deadline" (EBlock (DoLet false false (PVar "done") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EVar "slow") (EVar "done")))) (ELam ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000)))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "awaitUntil") (EVar "task")) (EVar "deadline")) (EVar "token")))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "AwaitResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "AwaitCancelled")) (EApp (EVar "run") (EVar "prog"))))))
