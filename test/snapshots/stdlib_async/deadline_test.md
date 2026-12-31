# META
source_lines=106
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/async/deadline.mdk`.
--
-- Past and future deadlines sit a second or a minute from now, so a loaded
-- machine cannot move one across the present while a test reads it.

import async.{Async, awaitAny, liftIO, run, waitFlag, yield}
import async.deadline.{Deadline}
import async.scope.{Scope, scope}
import time.duration.{millis, seconds}
import time.instant.{Instant}
import test.{
  expectAll, expectEqual, expectNone, expectFalse, expectGreaterThan, expectTrue
}

-- A deadline `ms` milliseconds from now, negative for one already passed.
fromNow : Int -> <Clock> Deadline
fromNow ms = Deadline.at (Instant.shift (millis ms) (Instant.now ()))

test "never comes after every moment" =
  let now = Instant.now ()
  expectAll [
    expectTrue (Deadline.at now < Deadline.never),
    expectTrue
      (Deadline.at (Instant.shift (seconds 1000000) now) < Deadline.never),
    expectTrue
      (Deadline.never > Deadline.at (Instant.shift (seconds (-1000)) now)),
    expectEqual Deadline.never Deadline.never,
  ]

test "min of two deadlines is the one that passes first" =
  let now = Instant.now ()
  let early = Deadline.at now
  let late = Deadline.at (Instant.shift (seconds 5) now)
  expectAll [
    expectEqual early (min early late),
    expectEqual early (min late early),
    expectEqual late (min late Deadline.never),
    expectEqual Deadline.never (min Deadline.never Deadline.never),
  ]

test "a deadline in the past has expired and one in the future has not" =
  let past = fromNow (-1000)
  let future = fromNow 60000
  expectAll [
    expectTrue (Deadline.expiredNow past),
    expectFalse (Deadline.expiredNow future),
    expectFalse (Deadline.expiredNow Deadline.never),
  ]

test "expired reads the same answers as a step of a task" =
  let prog : Async <Clock> (Bool, Bool, Bool) = defer
    a <- Deadline.expired (fromNow (-1000))
    b <- Deadline.expired (fromNow 60000)
    c <- Deadline.expired Deadline.never
    deferPure (a, b, c)
  expectEqual (True, False, False) (run prog)

test "remaining is zero once a deadline has passed" =
  expectEqual (Some (millis 0)) (Deadline.remaining (fromNow (-1000)))

test "remaining is None for never" =
  expectNone (Deadline.remaining Deadline.never)

test "remaining is positive and no more than the time set for a future deadline" =
  match Deadline.remaining (fromNow 60000)
    Some left => expectAll [
      expectGreaterThan (millis 0) left,
      expectTrue (left <= millis 60000),
    ]
    None => expectTrue False

test "a deadline after a zero or negative duration has already expired" =
  let prog : Async <Clock> (Bool, Bool) = defer
    zero <- Deadline.after (millis 0)
    negative <- Deadline.after (millis (-50))
    a <- Deadline.expired zero
    b <- Deadline.expired negative
    deferPure (a, b)
  expectEqual (True, True) (run prog)

test "after counts from when its step runs" =
  let prog : Async <Clock> (Bool, Bool) = defer
    deadline <- Deadline.after (seconds 60)
    a <- Deadline.expired deadline
    soon <- Deadline.after (millis 2)
    _ <- awaitAny [Deadline.wait soon]
    b <- Deadline.expired soon
    deferPure (a, b)
  expectEqual (False, True) (run prog)

test "the wait of a short deadline wakes a parked task" =
  let prog : Async <Clock> Bool = defer
    deadline <- Deadline.after (millis 5)
    _ <- awaitAny [Deadline.wait deadline]
    Deadline.expired deadline
  expectTrue (run prog)

test "the wait of never does not wake a task, and another wait beside it still does" =
  let woke = Ref False
  let prog : Async <Clock> Bool = scope (owner => defer
    flag <- liftIO (_ => Ref False)
    _ <- Scope.spawn owner (deferThen yield (_ => liftIO (_ => flag := True)))
    _ <- awaitAny [Deadline.wait Deadline.never, waitFlag flag]
    _ <- liftIO (_ => woke := True)
    liftIO (_ => !flag))
  expectAll [expectTrue (run prog), expectTrue !woke]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "run" false) (mem "waitFlag" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false) (mem "seconds" false))))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectFalse" false) (mem "expectGreaterThan" false) (mem "expectTrue" false))))
(DTypeSig false "fromNow" (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyCon "Deadline"))))
(DFunDef false "fromNow" ((PVar "ms")) (EApp (EVar "Deadline.at") (EApp (EApp (EVar "Instant.shift") (EApp (EVar "millis") (EVar "ms"))) (EApp (EVar "Instant.now") (ELit LUnit)))))
(DTest false "never comes after every moment" (EBlock (DoLet false false (PVar "now") (EApp (EVar "Instant.now") (ELit LUnit))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EBinOp "<" (EApp (EVar "Deadline.at") (EVar "now")) (EVar "Deadline.never"))) (EApp (EVar "expectTrue") (EBinOp "<" (EApp (EVar "Deadline.at") (EApp (EApp (EVar "Instant.shift") (EApp (EVar "seconds") (ELit (LInt 1000000)))) (EVar "now"))) (EVar "Deadline.never"))) (EApp (EVar "expectTrue") (EBinOp ">" (EVar "Deadline.never") (EApp (EVar "Deadline.at") (EApp (EApp (EVar "Instant.shift") (EApp (EVar "seconds") (EUnOp "-" (ELit (LInt 1000))))) (EVar "now"))))) (EApp (EApp (EVar "expectEqual") (EVar "Deadline.never")) (EVar "Deadline.never")))))))
(DTest false "min of two deadlines is the one that passes first" (EBlock (DoLet false false (PVar "now") (EApp (EVar "Instant.now") (ELit LUnit))) (DoLet false false (PVar "early") (EApp (EVar "Deadline.at") (EVar "now"))) (DoLet false false (PVar "late") (EApp (EVar "Deadline.at") (EApp (EApp (EVar "Instant.shift") (EApp (EVar "seconds") (ELit (LInt 5)))) (EVar "now")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "early")) (EApp (EApp (EVar "min") (EVar "early")) (EVar "late"))) (EApp (EApp (EVar "expectEqual") (EVar "early")) (EApp (EApp (EVar "min") (EVar "late")) (EVar "early"))) (EApp (EApp (EVar "expectEqual") (EVar "late")) (EApp (EApp (EVar "min") (EVar "late")) (EVar "Deadline.never"))) (EApp (EApp (EVar "expectEqual") (EVar "Deadline.never")) (EApp (EApp (EVar "min") (EVar "Deadline.never")) (EVar "Deadline.never"))))))))
(DTest false "a deadline in the past has expired and one in the future has not" (EBlock (DoLet false false (PVar "past") (EApp (EVar "fromNow") (EUnOp "-" (ELit (LInt 1000))))) (DoLet false false (PVar "future") (EApp (EVar "fromNow") (ELit (LInt 60000)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EVar "Deadline.expiredNow") (EVar "past"))) (EApp (EVar "expectFalse") (EApp (EVar "Deadline.expiredNow") (EVar "future"))) (EApp (EVar "expectFalse") (EApp (EVar "Deadline.expiredNow") (EVar "Deadline.never"))))))))
(DTest false "expired reads the same answers as a step of a task" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EApp (EVar "fromNow") (EUnOp "-" (ELit (LInt 1000)))))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EApp (EVar "fromNow") (ELit (LInt 60000))))) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EVar "Deadline.never"))) (ELam ((PVar "c")) (EApp (EVar "deferPure") (ETuple (EVar "a") (EVar "b") (EVar "c"))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyCon "Bool") (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "False") (EVar "False"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "remaining is zero once a deadline has passed" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "millis") (ELit (LInt 0))))) (EApp (EVar "Deadline.remaining") (EApp (EVar "fromNow") (EUnOp "-" (ELit (LInt 1000)))))))
(DTest false "remaining is None for never" (EApp (EVar "expectNone") (EApp (EVar "Deadline.remaining") (EVar "Deadline.never"))))
(DTest false "remaining is positive and no more than the time set for a future deadline" (EMatch (EApp (EVar "Deadline.remaining") (EApp (EVar "fromNow") (ELit (LInt 60000)))) (arm (PCon "Some" (PVar "left")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectGreaterThan") (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "left")) (EApp (EVar "expectTrue") (EBinOp "<=" (EVar "left") (EApp (EVar "millis") (ELit (LInt 60000)))))))) (arm (PCon "None") () (EApp (EVar "expectTrue") (EVar "False")))))
(DTest false "a deadline after a zero or negative duration has already expired" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 0))))) (ELam ((PVar "zero")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 50)))))) (ELam ((PVar "negative")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EVar "zero"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EVar "negative"))) (ELam ((PVar "b")) (EApp (EVar "deferPure") (ETuple (EVar "a") (EVar "b"))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "after counts from when its step runs" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "seconds") (ELit (LInt 60))))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EVar "deadline"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 2))))) (ELam ((PVar "soon")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "Deadline.wait") (EVar "soon"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EVar "soon"))) (ELam ((PVar "b")) (EApp (EVar "deferPure") (ETuple (EVar "a") (EVar "b"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "the wait of a short deadline wakes a parked task" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5))))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "Deadline.wait") (EVar "deadline"))))) (ELam (PWild) (EApp (EVar "Deadline.expired") (EVar "deadline")))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Bool")))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "run") (EVar "prog"))))))
(DTest false "the wait of never does not wake a task, and another wait beside it still does" (EBlock (DoLet false false (PVar "woke") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EVar "False"))))) (ELam ((PVar "flag")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "flag")) (EVar "True")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "Deadline.wait") (EVar "Deadline.never")) (EApp (EVar "waitFlag") (EVar "flag"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "woke")) (EVar "True"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EUnOp "!" (EVar "flag")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Bool")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EVar "run") (EVar "prog"))) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "woke"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "run" false) (mem "waitFlag" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false) (mem "seconds" false))))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectFalse" false) (mem "expectGreaterThan" false) (mem "expectTrue" false))))
(DTypeSig false "fromNow" (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyCon "Deadline"))))
(DFunDef false "fromNow" ((PVar "ms")) (EApp (EVar "Deadline.at") (EApp (EApp (EVar "Instant.shift") (EApp (EVar "millis") (EVar "ms"))) (EApp (EVar "Instant.now") (ELit LUnit)))))
(DTest false "never comes after every moment" (EBlock (DoLet false false (PVar "now") (EApp (EVar "Instant.now") (ELit LUnit))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EBinOp "<" (EApp (EVar "Deadline.at") (EVar "now")) (EVar "Deadline.never"))) (EApp (EVar "expectTrue") (EBinOp "<" (EApp (EVar "Deadline.at") (EApp (EApp (EVar "Instant.shift") (EApp (EVar "seconds") (ELit (LInt 1000000)))) (EVar "now"))) (EVar "Deadline.never"))) (EApp (EVar "expectTrue") (EBinOp ">" (EVar "Deadline.never") (EApp (EVar "Deadline.at") (EApp (EApp (EVar "Instant.shift") (EApp (EVar "seconds") (EUnOp "-" (ELit (LInt 1000))))) (EVar "now"))))) (EApp (EApp (EVar "expectEqual") (EVar "Deadline.never")) (EVar "Deadline.never")))))))
(DTest false "min of two deadlines is the one that passes first" (EBlock (DoLet false false (PVar "now") (EApp (EVar "Instant.now") (ELit LUnit))) (DoLet false false (PVar "early") (EApp (EVar "Deadline.at") (EVar "now"))) (DoLet false false (PVar "late") (EApp (EVar "Deadline.at") (EApp (EApp (EVar "Instant.shift") (EApp (EVar "seconds") (ELit (LInt 5)))) (EVar "now")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "early")) (EApp (EApp (EMethodRef "min") (EVar "early")) (EVar "late"))) (EApp (EApp (EVar "expectEqual") (EVar "early")) (EApp (EApp (EMethodRef "min") (EVar "late")) (EVar "early"))) (EApp (EApp (EVar "expectEqual") (EVar "late")) (EApp (EApp (EMethodRef "min") (EVar "late")) (EVar "Deadline.never"))) (EApp (EApp (EVar "expectEqual") (EVar "Deadline.never")) (EApp (EApp (EMethodRef "min") (EVar "Deadline.never")) (EVar "Deadline.never"))))))))
(DTest false "a deadline in the past has expired and one in the future has not" (EBlock (DoLet false false (PVar "past") (EApp (EVar "fromNow") (EUnOp "-" (ELit (LInt 1000))))) (DoLet false false (PVar "future") (EApp (EVar "fromNow") (ELit (LInt 60000)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EVar "Deadline.expiredNow") (EVar "past"))) (EApp (EVar "expectFalse") (EApp (EVar "Deadline.expiredNow") (EVar "future"))) (EApp (EVar "expectFalse") (EApp (EVar "Deadline.expiredNow") (EVar "Deadline.never"))))))))
(DTest false "expired reads the same answers as a step of a task" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EApp (EVar "fromNow") (EUnOp "-" (ELit (LInt 1000)))))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EApp (EVar "fromNow") (ELit (LInt 60000))))) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EVar "Deadline.never"))) (ELam ((PVar "c")) (EApp (EMethodRef "deferPure") (ETuple (EVar "a") (EVar "b") (EVar "c"))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyCon "Bool") (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "False") (EVar "False"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "remaining is zero once a deadline has passed" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "millis") (ELit (LInt 0))))) (EApp (EVar "Deadline.remaining") (EApp (EVar "fromNow") (EUnOp "-" (ELit (LInt 1000)))))))
(DTest false "remaining is None for never" (EApp (EVar "expectNone") (EApp (EVar "Deadline.remaining") (EVar "Deadline.never"))))
(DTest false "remaining is positive and no more than the time set for a future deadline" (EMatch (EApp (EVar "Deadline.remaining") (EApp (EVar "fromNow") (ELit (LInt 60000)))) (arm (PCon "Some" (PVar "left")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectGreaterThan") (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "left")) (EApp (EVar "expectTrue") (EBinOp "<=" (EVar "left") (EApp (EVar "millis") (ELit (LInt 60000)))))))) (arm (PCon "None") () (EApp (EVar "expectTrue") (EVar "False")))))
(DTest false "a deadline after a zero or negative duration has already expired" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 0))))) (ELam ((PVar "zero")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 50)))))) (ELam ((PVar "negative")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EVar "zero"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EVar "negative"))) (ELam ((PVar "b")) (EApp (EMethodRef "deferPure") (ETuple (EVar "a") (EVar "b"))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "after counts from when its step runs" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "seconds") (ELit (LInt 60))))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EVar "deadline"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 2))))) (ELam ((PVar "soon")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "Deadline.wait") (EVar "soon"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.expired") (EVar "soon"))) (ELam ((PVar "b")) (EApp (EMethodRef "deferPure") (ETuple (EVar "a") (EVar "b"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyCon "Bool") (TyCon "Bool"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "the wait of a short deadline wakes a parked task" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5))))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "Deadline.wait") (EVar "deadline"))))) (ELam (PWild) (EApp (EVar "Deadline.expired") (EVar "deadline")))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Bool")))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "run") (EVar "prog"))))))
(DTest false "the wait of never does not wake a task, and another wait beside it still does" (EBlock (DoLet false false (PVar "woke") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EVar "False"))))) (ELam ((PVar "flag")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "flag")) (EVar "True")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "Deadline.wait") (EVar "Deadline.never")) (EApp (EVar "waitFlag") (EVar "flag"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "woke")) (EVar "True"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EUnOp "!" (EVar "flag")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Bool")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EVar "run") (EVar "prog"))) (EApp (EVar "expectTrue") (EUnOp "!" (EVar "woke"))))))))
