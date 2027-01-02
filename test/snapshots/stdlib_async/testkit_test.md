# META
source_lines=50
stages=DESUGAR,MARK
# SOURCE
-- What the tests of the async modules share.  A module of this name is imported by
-- `*_test.mdk` files alone, so nothing here is part of the library.

import async.{
  Async, awaitAny, liftIO, newEvent, run, setEventInPlace, until, waitEvent,
  yield
}
import test.{expectEqual}

-- Writes `s` at the head of the log.
export
note : Ref (List String) -> String -> Async e Unit
note log s = liftIO (_ => log := s :: !log)

-- `n` steps that do nothing.  A bind is one step, where a `yield` and the
-- bind after it are two, so counting in these reaches every round of the
-- scheduler.  None of them is a place where a task is cancelled.
export
idle : Int -> Async e Unit
idle n =
  if n <= 0 then deferPure () else deferThen (deferPure ()) (_ => idle (n - 1))

-- `n` yields.  Each is a place where a cancelled task ends, so a task that
-- gets through them was not cancelled.
export
yields : Int -> Async e Unit
yields n = fold (done _ => deferThen done (_ => yield)) (deferPure ()) [1..=n]

-- Parks on an event nothing sets.
export
forever : Unit -> Async e Unit
forever _ =
  deferThen (liftIO (_ => newEvent ())) (never => awaitAny [waitEvent never])

-- `operation` begun by a task that is already cancelled: the task cancels its
-- own region and takes steps enough for that to arrive, none of them a wait.
-- `None` when the operation did not complete.
export
cancelledBefore : Async e a -> Async e (Option a)
cancelledBefore operation = defer
  stop <- liftIO (_ => newEvent ())
  until (waitEvent stop) (defer
    liftIO (_ => setEventInPlace stop)
    idle 6
    operation)

test "a task that is cancelled before it begins an operation ends at the operation's first wait, not at a step" =
  expectEqual
    (None, Some ())
    (run (cancelledBefore (yields 1)), run (cancelledBefore (idle 1)))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "until" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTypeSig true "note" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "note" ((PVar "log") (PVar "s")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "s") (EUnOp "!" (EVar "log")))))))
(DTypeSig true "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EVar "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig true "yields" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yields" ((PVar "n")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "done") PWild) (EApp (EApp (EVar "deferThen") (EVar "done")) (ELam (PWild) (EVar "yield"))))) (EApp (EVar "deferPure") (ELit LUnit))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTypeSig true "forever" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "forever" (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never")))))))
(DTypeSig true "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTest false "a task that is cancelled before it begins an operation ends at the operation's first wait, not at a step" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit LUnit)))) (ETuple (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EVar "yields") (ELit (LInt 1))))) (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EVar "idle") (ELit (LInt 1))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "until" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTypeSig true "note" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "note" ((PVar "log") (PVar "s")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "s") (EUnOp "!" (EVar "log")))))))
(DTypeSig true "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EMethodRef "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig true "yields" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yields" ((PVar "n")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "done") PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "done")) (ELam (PWild) (EVar "yield"))))) (EApp (EMethodRef "deferPure") (ELit LUnit))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTypeSig true "forever" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "forever" (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never")))))))
(DTypeSig true "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTest false "a task that is cancelled before it begins an operation ends at the operation's first wait, not at a step" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit LUnit)))) (ETuple (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EVar "yields") (ELit (LInt 1))))) (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EVar "idle") (ELit (LInt 1))))))))
