# META
source_lines=85
stages=DESUGAR,MARK
# SOURCE
{- | Waiting for a spawned task with a limit.

   `awaitUntil` waits for the value of a `Task` of the `async` module, and
   stops waiting once a `Deadline` has passed or a `CancelToken` is
   cancelled. It stops the wait and not the task: a task that was not
   awaited to its end keeps running, and the program still ends only after
   it has finished. A task that should stop early needs a token of its own
   that it checks, or an `async.timeout` or `async.until` around it.

   `join` waits for a task without a limit, and answers `None` for one that
   was cancelled, where `async.await` panics. -}

import async.{
  Async, Task, awaitAny, checkpoint, finished, liftIO, waitTask, wasCancelled
}
import async.cancel_token.{CancelToken}
import async.deadline.{Deadline}

{- | The value of a spawned task once it has finished, or `None` when the
   task was cancelled before it did.

   It parks until one or the other has happened. `async.await` is for a
   task that cannot have been cancelled: it answers the bare value, and
   panics on a cancelled task.

   > Async.run (deferThen (Async.spawnTask (deferPure 7)) join)
   Some 7 -}
export
join : Task a -> Async e (Option a)
join task = checkpoint (deferThen (awaitAny [waitTask task]) (_ => joined task))

joined : Task a -> Async e (Option a)
joined task = match finished task
  Some value => deferPure (Some value)
  None => if wasCancelled task then deferPure None else join task

{- | How `awaitUntil` ended: `Finished` with the task's value, or the reason
   the wait stopped early. -}
public export data AwaitResult a =
  | Finished a
  | AwaitTimedOut
  | AwaitCancelled
  deriving (Eq, Debug)

{- | The value of a spawned task, or the reason the wait stopped before the
   task finished.

   A task that has already finished answers `Finished` even when the
   deadline has passed or the token is cancelled. Otherwise cancellation is
   reported first, then the deadline. A task that was itself cancelled, with
   the `async.timeout` or `async.until` it was spawned inside, answers
   `AwaitCancelled`.

   > Async.run (deferThen (Async.spawnTask (deferPure 7)) (task => awaitUntil task Deadline.never CancelToken.never))
   Finished 7 -}
export
awaitUntil : Task a ->
  Deadline ->
  CancelToken ->
  Async <Clock | e> (AwaitResult a)
awaitUntil task deadline token = checkpoint (go ())
  where
    go _ = deferThen (liftIO (_ =>
      look task deadline token)) (seen => match seen
      Some result => deferPure result
      None => deferThen (awaitAny [
        waitTask task,
        Deadline.wait deadline,
        CancelToken.wait token,
      ]) (_ =>
        go ()))

-- What the wait can answer now, or `None` while it has to park. The row is
-- open so that the loop above, which has no signature of its own, keeps the
-- open row of `awaitUntil`.
look : Task a -> Deadline -> CancelToken -> <Clock | e> Option (AwaitResult a)
look task deadline token = match finished task
  Some value => Some (Finished value)
  None =>
    if wasCancelled task || CancelToken.isCancelledNow token then
      Some AwaitCancelled
    else if Deadline.expiredNow deadline then
      Some AwaitTimedOut
    else
      None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Task" false) (mem "awaitAny" false) (mem "checkpoint" false) (mem "finished" false) (mem "liftIO" false) (mem "waitTask" false) (mem "wasCancelled" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DTypeSig true "join" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "join" ((PVar "task")) (EApp (EVar "checkpoint") (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitTask") (EVar "task"))))) (ELam (PWild) (EApp (EVar "joined") (EVar "task"))))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "joined" ((PVar "task")) (EMatch (EApp (EVar "finished") (EVar "task")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "deferPure") (EApp (EVar "Some") (EVar "value")))) (arm (PCon "None") () (EIf (EApp (EVar "wasCancelled") (EVar "task")) (EApp (EVar "deferPure") (EVar "None")) (EApp (EVar "join") (EVar "task"))))))
(DData Public "AwaitResult" ("a") ((variant "Finished" (ConPos (TyVar "a"))) (variant "AwaitTimedOut" (ConPos)) (variant "AwaitCancelled" (ConPos))) ())
(DImpl true "Eq" ((TyApp (TyCon "AwaitResult") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Finished" (PVar "$der$a0")) (PCon "Finished" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "AwaitTimedOut") (PCon "AwaitTimedOut")) () (EVar "True")) (arm (PTuple (PCon "AwaitCancelled") (PCon "AwaitCancelled")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyApp (TyCon "AwaitResult") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Finished" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Finished ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "AwaitTimedOut") () (ELit (LString "AwaitTimedOut"))) (arm (PCon "AwaitCancelled") () (ELit (LString "AwaitCancelled")))))))
(DTypeSig true "awaitUntil" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyApp (TyCon "AwaitResult") (TyVar "a")))))))
(DFunDef false "awaitUntil" ((PVar "task") (PVar "deadline") (PVar "token")) (ELetGroup ((lgb "go" (clause (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EApp (EVar "look") (EVar "task")) (EVar "deadline")) (EVar "token"))))) (ELam ((PVar "seen")) (EMatch (EVar "seen") (arm (PCon "Some" (PVar "result")) () (EApp (EVar "deferPure") (EVar "result"))) (arm (PCon "None") () (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitTask") (EVar "task")) (EApp (EVar "Deadline.wait") (EVar "deadline")) (EApp (EVar "CancelToken.wait") (EVar "token"))))) (ELam (PWild) (EApp (EVar "go") (ELit LUnit))))))))))) (EApp (EVar "checkpoint") (EApp (EVar "go") (ELit LUnit)))))
(DTypeSig false "look" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "AwaitResult") (TyVar "a"))))))))
(DFunDef false "look" ((PVar "task") (PVar "deadline") (PVar "token")) (EMatch (EApp (EVar "finished") (EVar "task")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Some") (EApp (EVar "Finished") (EVar "value")))) (arm (PCon "None") () (EIf (EBinOp "||" (EApp (EVar "wasCancelled") (EVar "task")) (EApp (EVar "CancelToken.isCancelledNow") (EVar "token"))) (EApp (EVar "Some") (EVar "AwaitCancelled")) (EIf (EApp (EVar "Deadline.expiredNow") (EVar "deadline")) (EApp (EVar "Some") (EVar "AwaitTimedOut")) (EVar "None"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Task" false) (mem "awaitAny" false) (mem "checkpoint" false) (mem "finished" false) (mem "liftIO" false) (mem "waitTask" false) (mem "wasCancelled" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DTypeSig true "join" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "join" ((PVar "task")) (EApp (EVar "checkpoint") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitTask") (EVar "task"))))) (ELam (PWild) (EApp (EVar "joined") (EVar "task"))))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "joined" ((PVar "task")) (EMatch (EApp (EVar "finished") (EVar "task")) (arm (PCon "Some" (PVar "value")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Some") (EVar "value")))) (arm (PCon "None") () (EIf (EApp (EVar "wasCancelled") (EVar "task")) (EApp (EMethodRef "deferPure") (EVar "None")) (EApp (EVar "join") (EVar "task"))))))
(DData Public "AwaitResult" ("a") ((variant "Finished" (ConPos (TyVar "a"))) (variant "AwaitTimedOut" (ConPos)) (variant "AwaitCancelled" (ConPos))) ())
(DImpl true "Eq" ((TyApp (TyCon "AwaitResult") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Finished" (PVar "$der$a0")) (PCon "Finished" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "AwaitTimedOut") (PCon "AwaitTimedOut")) () (EVar "True")) (arm (PTuple (PCon "AwaitCancelled") (PCon "AwaitCancelled")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyApp (TyCon "AwaitResult") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Finished" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Finished ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "AwaitTimedOut") () (ELit (LString "AwaitTimedOut"))) (arm (PCon "AwaitCancelled") () (ELit (LString "AwaitCancelled")))))))
(DTypeSig true "awaitUntil" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyApp (TyCon "AwaitResult") (TyVar "a")))))))
(DFunDef false "awaitUntil" ((PVar "task") (PVar "deadline") (PVar "token")) (ELetGroup ((lgb "go" (clause (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EApp (EVar "look") (EVar "task")) (EVar "deadline")) (EVar "token"))))) (ELam ((PVar "seen")) (EMatch (EVar "seen") (arm (PCon "Some" (PVar "result")) () (EApp (EMethodRef "deferPure") (EVar "result"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitTask") (EVar "task")) (EApp (EVar "Deadline.wait") (EVar "deadline")) (EApp (EVar "CancelToken.wait") (EVar "token"))))) (ELam (PWild) (EApp (EVar "go") (ELit LUnit))))))))))) (EApp (EVar "checkpoint") (EApp (EVar "go") (ELit LUnit)))))
(DTypeSig false "look" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "AwaitResult") (TyVar "a"))))))))
(DFunDef false "look" ((PVar "task") (PVar "deadline") (PVar "token")) (EMatch (EApp (EVar "finished") (EVar "task")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Some") (EApp (EVar "Finished") (EVar "value")))) (arm (PCon "None") () (EIf (EBinOp "||" (EApp (EVar "wasCancelled") (EVar "task")) (EApp (EVar "CancelToken.isCancelledNow") (EVar "token"))) (EApp (EVar "Some") (EVar "AwaitCancelled")) (EIf (EApp (EVar "Deadline.expiredNow") (EVar "deadline")) (EApp (EVar "Some") (EVar "AwaitTimedOut")) (EVar "None"))))))
