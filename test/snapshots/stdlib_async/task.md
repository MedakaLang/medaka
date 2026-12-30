# META
source_lines=45
stages=DESUGAR,MARK
# SOURCE
{- | Waiting for a spawned task that may have been cancelled.

   `join` waits for the value of a `Task` of the `async` module, and answers
   `None` for a task that was cancelled, where `async.await` panics.

   To wait no longer than a time, put `async.timeout` around the `join`, as
   in `timeout (seconds 5) (join task)`. That stops the wait and not the
   task: a task that was not waited for to its end keeps running, and the
   scope it belongs to still ends only after it has finished. A task that
   should stop early is stopped with `async.scope.cancel`, or runs under
   an `async.timeout` or `async.until` of its own.

   A limit that is found together with the end of the task comes first:
   the answer is `None` though the task has finished. Its value is kept. A
   second `join` answers it, and `async.finished` reads it without
   waiting. -}

import async.{Async, Task, attempt, awaitAny, finished, waitTask, wasCancelled}

{- | The value of a spawned task once it has finished, or `None` when the
   task was cancelled before it did.

   It waits until one or the other has happened, and does not wait when
   one already has: a `join` on a task that has ended answers under a
   limit that was reached before it began. `async.await` is for a task
   that cannot have been cancelled: it answers the bare value, and panics
   on a cancelled task.

   > Async.run (Async.scope (owner => deferThen (Async.spawnTaskIn owner (deferPure 7)) join))
   Some 7 -}
export
join : Task a -> Async e (Option a)
join task = deferThen (attempt (_ => outcome task)) (waitedFor task)

-- What is known of the task: its value, `None` for a task that was
-- cancelled, or nothing while it runs.
outcome : Task a -> Option (Option a)
outcome task = match finished task
  Some value => Some (Some value)
  None => if wasCancelled task then Some None else None

waitedFor : Task a -> Option (Option a) -> Async e (Option a)
waitedFor _ (Some answer) = deferPure answer
waitedFor task None =
  deferThen (awaitAny [waitTask task]) (_ => waitedFor task (outcome task))
# DESUGAR
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Task" false) (mem "attempt" false) (mem "awaitAny" false) (mem "finished" false) (mem "waitTask" false) (mem "wasCancelled" false))))
(DTypeSig true "join" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "join" ((PVar "task")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EApp (EVar "outcome") (EVar "task"))))) (EApp (EVar "waitedFor") (EVar "task"))))
(DTypeSig false "outcome" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "outcome" ((PVar "task")) (EMatch (EApp (EVar "finished") (EVar "task")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Some") (EApp (EVar "Some") (EVar "value")))) (arm (PCon "None") () (EIf (EApp (EVar "wasCancelled") (EVar "task")) (EApp (EVar "Some") (EVar "None")) (EVar "None")))))
(DTypeSig false "waitedFor" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "waitedFor" (PWild (PCon "Some" (PVar "answer"))) (EApp (EVar "deferPure") (EVar "answer")))
(DFunDef false "waitedFor" ((PVar "task") (PCon "None")) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitTask") (EVar "task"))))) (ELam (PWild) (EApp (EApp (EVar "waitedFor") (EVar "task")) (EApp (EVar "outcome") (EVar "task"))))))
# MARK
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Task" false) (mem "attempt" false) (mem "awaitAny" false) (mem "finished" false) (mem "waitTask" false) (mem "wasCancelled" false))))
(DTypeSig true "join" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "join" ((PVar "task")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EApp (EVar "outcome") (EVar "task"))))) (EApp (EVar "waitedFor") (EVar "task"))))
(DTypeSig false "outcome" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "outcome" ((PVar "task")) (EMatch (EApp (EVar "finished") (EVar "task")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Some") (EApp (EVar "Some") (EVar "value")))) (arm (PCon "None") () (EIf (EApp (EVar "wasCancelled") (EVar "task")) (EApp (EVar "Some") (EVar "None")) (EVar "None")))))
(DTypeSig false "waitedFor" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "waitedFor" (PWild (PCon "Some" (PVar "answer"))) (EApp (EMethodRef "deferPure") (EVar "answer")))
(DFunDef false "waitedFor" ((PVar "task") (PCon "None")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitTask") (EVar "task"))))) (ELam (PWild) (EApp (EApp (EVar "waitedFor") (EVar "task")) (EApp (EVar "outcome") (EVar "task"))))))
