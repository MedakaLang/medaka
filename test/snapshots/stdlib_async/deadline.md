# META
source_lines=97
stages=DESUGAR,MARK
# SOURCE
{- | Time limits for tasks: a `Deadline` is a moment after which an
   operation gives up.

   Make one with `after`, or with `at` from a reading of the monotonic
   clock. `Async.until (Deadline.wait deadline) task` bounds a task by it:
   the task is cancelled once the deadline has passed, and the answer is
   then `None`. One deadline can bound several tasks in turn. It does not
   start over, so together they stop at the same moment. The operations of
   `process_async` and `stdio_async` take a deadline as an argument
   instead, and stop waiting once it has passed. `never` is the deadline
   that does not pass.

   Deadlines compare by their moment, with `never` after every other, so
   `min` of two deadlines is the one that passes first: a limit for one
   step inside a limit for the whole job is `min` of the two.

   To park on a deadline directly, put `wait` in the list given to
   `async.awaitAny`. -}

import async.{Async, Wait, liftIO, waitAnyFlag, waitAt}
import time.duration.{Duration}
import time.duration as Span
import time.instant.{Instant}

{- | A moment after which an operation gives up, or `never`.

   `Ord` puts an earlier moment first and `never` last. -}
-- Not an `Option Instant`: the derived order puts `Never` after every `At`,
-- which is what lets `min` pick the earlier of two deadlines.
-- lint-disable-next-line rule-clone-type
export data Deadline = At Instant | Never deriving (Eq, Ord, Debug)

{- | The deadline `duration` from the moment this step runs.

   > Async.run (deferThen (after (Span.millis 0)) expired)
   True -}
export
after : Duration -> Async <Clock | e> Deadline
after duration = liftIO (_ => At (Instant.shift duration (Instant.now ())))

{- | The deadline at a reading of the monotonic clock. -}
export
at : Instant -> Deadline
at instant = At instant

{- | The deadline that does not pass.

   > never < never
   False
   > Async.run (expired never)
   False -}
export
never : Deadline
never = Never

{- | A wait that is satisfied once the deadline has passed, for
   `async.awaitAny`. The wait of `never` is not satisfied.

   ```medaka
   import async.{Async, awaitAny, waitRead}
   import async.deadline as Deadline
   import async.deadline.{Deadline}

   -- Parks until the descriptor has something to read or the deadline passes.
   waitForInput : Deadline -> Int -> Async <Clock | e> Unit
   waitForInput limit fd = awaitAny [waitRead fd, Deadline.wait limit]
   ``` -}
export
wait : Deadline -> Wait <Clock | e>
wait (At instant) = waitAt instant
wait Never = waitAnyFlag []

{- | Whether the deadline has passed, read as a step of a task. -}
export
expired : Deadline -> Async <Clock | e> Bool
expired deadline = liftIO (_ => expiredNow deadline)

{- | Whether the deadline has passed, read at once rather than as a step of
   a task.

   > expiredNow never
   False -}
export
expiredNow : Deadline -> <Clock> Bool
expiredNow (At instant) = instant <= Instant.now ()
expiredNow Never = False

{- | The time left until the deadline: `None` for `never`, and a zero
   duration once the deadline has passed.

   > remaining never
   None -}
export
remaining : Deadline -> <Clock> Option Duration
remaining (At instant) =
  Some (max (Span.millis 0) (Instant.durationBetween (Instant.now ()) instant))
remaining Never = None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "waitAnyFlag" false) (mem "waitAt" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false))))
(DUse false (UseAlias ("time" "duration") "Span"))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DData Abstract "Deadline" () ((variant "At" (ConPos (TyCon "Instant"))) (variant "Never" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Deadline")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "At" (PVar "$der$a0")) (PCon "At" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Never") (PCon "Never")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Deadline")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "At" (PVar "$der$a0")) (PCon "At" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "At" (PVar "$der$a0")) (PCon "Never")) () (EVar "Lt")) (arm (PTuple (PCon "Never") (PCon "At" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "Never") (PCon "Never")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Deadline")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "At" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "At ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Never") () (ELit (LString "Never")))))))
(DTypeSig true "after" (TyFun (TyCon "Duration") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Deadline"))))
(DFunDef false "after" ((PVar "duration")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "At") (EApp (EApp (EVar "Instant.shift") (EVar "duration")) (EApp (EVar "Instant.now") (ELit LUnit)))))))
(DTypeSig true "at" (TyFun (TyCon "Instant") (TyCon "Deadline")))
(DFunDef false "at" ((PVar "instant")) (EApp (EVar "At") (EVar "instant")))
(DTypeSig true "never" (TyCon "Deadline"))
(DFunDef false "never" () (EVar "Never"))
(DTypeSig true "wait" (TyFun (TyCon "Deadline") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "wait" ((PCon "At" (PVar "instant"))) (EApp (EVar "waitAt") (EVar "instant")))
(DFunDef false "wait" ((PCon "Never")) (EApp (EVar "waitAnyFlag") (EListLit)))
(DTypeSig true "expired" (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Bool"))))
(DFunDef false "expired" ((PVar "deadline")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "expiredNow") (EVar "deadline")))))
(DTypeSig true "expiredNow" (TyFun (TyCon "Deadline") (TyEffect ("Clock") None (TyCon "Bool"))))
(DFunDef false "expiredNow" ((PCon "At" (PVar "instant"))) (EBinOp "<=" (EVar "instant") (EApp (EVar "Instant.now") (ELit LUnit))))
(DFunDef false "expiredNow" ((PCon "Never")) (EVar "False"))
(DTypeSig true "remaining" (TyFun (TyCon "Deadline") (TyEffect ("Clock") None (TyApp (TyCon "Option") (TyCon "Duration")))))
(DFunDef false "remaining" ((PCon "At" (PVar "instant"))) (EApp (EVar "Some") (EApp (EApp (EVar "max") (EApp (EVar "Span.millis") (ELit (LInt 0)))) (EApp (EApp (EVar "Instant.durationBetween") (EApp (EVar "Instant.now") (ELit LUnit))) (EVar "instant")))))
(DFunDef false "remaining" ((PCon "Never")) (EVar "None"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "waitAnyFlag" false) (mem "waitAt" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false))))
(DUse false (UseAlias ("time" "duration") "Span"))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DData Abstract "Deadline" () ((variant "At" (ConPos (TyCon "Instant"))) (variant "Never" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Deadline")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "At" (PVar "$der$a0")) (PCon "At" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Never") (PCon "Never")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Deadline")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "At" (PVar "$der$a0")) (PCon "At" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "At" (PVar "$der$a0")) (PCon "Never")) () (EVar "Lt")) (arm (PTuple (PCon "Never") (PCon "At" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "Never") (PCon "Never")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Deadline")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "At" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "At ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Never") () (ELit (LString "Never")))))))
(DTypeSig true "after" (TyFun (TyCon "Duration") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Deadline"))))
(DFunDef false "after" ((PVar "duration")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "At") (EApp (EApp (EVar "Instant.shift") (EVar "duration")) (EApp (EVar "Instant.now") (ELit LUnit)))))))
(DTypeSig true "at" (TyFun (TyCon "Instant") (TyCon "Deadline")))
(DFunDef false "at" ((PVar "instant")) (EApp (EVar "At") (EVar "instant")))
(DTypeSig true "never" (TyCon "Deadline"))
(DFunDef false "never" () (EVar "Never"))
(DTypeSig true "wait" (TyFun (TyCon "Deadline") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "wait" ((PCon "At" (PVar "instant"))) (EApp (EVar "waitAt") (EVar "instant")))
(DFunDef false "wait" ((PCon "Never")) (EApp (EVar "waitAnyFlag") (EListLit)))
(DTypeSig true "expired" (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Bool"))))
(DFunDef false "expired" ((PVar "deadline")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "expiredNow") (EVar "deadline")))))
(DTypeSig true "expiredNow" (TyFun (TyCon "Deadline") (TyEffect ("Clock") None (TyCon "Bool"))))
(DFunDef false "expiredNow" ((PCon "At" (PVar "instant"))) (EBinOp "<=" (EVar "instant") (EApp (EVar "Instant.now") (ELit LUnit))))
(DFunDef false "expiredNow" ((PCon "Never")) (EVar "False"))
(DTypeSig true "remaining" (TyFun (TyCon "Deadline") (TyEffect ("Clock") None (TyApp (TyCon "Option") (TyCon "Duration")))))
(DFunDef false "remaining" ((PCon "At" (PVar "instant"))) (EApp (EVar "Some") (EApp (EApp (EMethodRef "max") (EApp (EVar "Span.millis") (ELit (LInt 0)))) (EApp (EApp (EVar "Instant.durationBetween") (EApp (EVar "Instant.now") (ELit LUnit))) (EVar "instant")))))
(DFunDef false "remaining" ((PCon "Never")) (EVar "None"))
