# META
source_lines=132
stages=DESUGAR,MARK
# SOURCE
{- | Cancellation for tasks: a `CancelToken` is a flag that asks operations
   to stop.

   Make a token with `new`, pass it to the operations that should stop
   together, and set it with `cancel`. Each operation that takes a token
   checks it before it works and each time it wakes, and answers that it was
   cancelled. Cancelling does not interrupt a task: a task stops where it
   next looks at its token.

   `child` makes a token that is cancelled when its parent is, and can be
   cancelled on its own without touching the parent: one token for a whole
   server, a child for each connection. `never` is the token that is not
   cancelled, for an operation that needs no way to stop it.

   To park on a token directly, put `wait` in the list given to
   `async.awaitAny`. A task that takes no token can be stopped by one all
   the same: run it in `async.until` with the token's `wait`, and it is
   cancelled where it next waits once the token is cancelled. -}

import async.{
  Async, Event, Wait, childEvent, isEventSet, liftIO, newEvent, setEventInPlace,
  waitAnyFlag, waitEvent
}

{- | A flag that asks operations to stop.

   One token can be shared by any number of operations, and cancelling it
   stops them all. A cancelled token stays cancelled. -}
export data CancelToken = CancelToken (Option Event)

-- The event is set when the token is cancelled; `never` has none.

-- `new` takes a `Unit` because a value built by a function call is not
-- generalised over its effect row: without the argument, every use in a
-- program would share one row (#5744).

{- | A new token, not cancelled, made when the step runs.

   One `Async` value run twice makes a new token each time.

   > Async.run (deferThen (new ()) isCancelled)
   False -}
export
new : Unit -> Async e CancelToken
new _ = liftIO (_ => CancelToken (Some (newEvent ())))

{- | The token that is not cancelled. Cancelling it does nothing.

   > isCancelledNow never
   False
   > Async.run (deferThen (cancel never) (_ => isCancelled never))
   False -}
export
never : CancelToken
never = CancelToken None

{- | A new token that is cancelled when `parent` is cancelled, or on its own.
   Cancelling the child leaves the parent as it was.

   > Async.run (deferThen (new ()) (parent => deferThen (child parent) (kid => deferThen (cancel parent) (_ => isCancelled kid))))
   True
   > Async.run (deferThen (new ()) (parent => deferThen (child parent) (kid => deferThen (cancel kid) (_ => isCancelled parent))))
   False -}
export
child : CancelToken -> Async e CancelToken
child parent = liftIO (_ => CancelToken (Some (eventBelow parent)))

eventBelow : CancelToken -> Event
eventBelow (CancelToken None) = newEvent ()
eventBelow (CancelToken (Some event)) = childEvent event

{- | Cancels the token. Every operation holding it or a child of it stops,
   and tasks parked on it wake.

   > Async.run (deferThen (new ()) (token => deferThen (cancel token) (_ => isCancelled token)))
   True -}
export
cancel : CancelToken -> Async e Unit
cancel token = liftIO (_ => setOwnEvent token)

setOwnEvent : CancelToken -> Unit
setOwnEvent (CancelToken None) = ()
setOwnEvent (CancelToken (Some event)) = setEventInPlace event

{- | Whether the token has been cancelled, read as a step of a task.

   ```medaka
   import async.{Async}
   import async.cancel_token.{CancelToken, isCancelled}

   -- Runs the steps in turn, and stops between two of them when asked to.
   steps : CancelToken -> List (Async e Unit) -> Async e Unit
   steps _ [] = deferPure ()
   steps token (step :: rest) = defer
     stop <- isCancelled token
     if stop then
       deferPure ()
     else defer
       step
       steps token rest
   ``` -}
export
isCancelled : CancelToken -> Async e Bool
isCancelled token = liftIO (_ => isCancelledNow token)

{- | Whether the token has been cancelled, as of when the call is evaluated.

   A check written where a list of tasks is built runs once, then: put a
   check that should see a later `cancel` inside the task with
   `isCancelled`, or park on the token with `wait`. -}
export
isCancelledNow : CancelToken -> Bool
isCancelledNow (CancelToken None) = False
isCancelledNow (CancelToken (Some event)) = isEventSet event

{- | A wait that is satisfied once the token is cancelled, for
   `async.awaitAny`. The wait of `never` is not satisfied.

   ```medaka
   import async.{Async, awaitAny, waitAt}
   import async.cancel_token as CancelToken
   import async.cancel_token.{CancelToken}
   import time.instant.{Instant}

   -- Waits until `next`, or less when the program is asked to stop.
   pause : CancelToken -> Instant -> Async <Clock | e> Unit
   pause token next = awaitAny [CancelToken.wait token, waitAt next]
   ``` -}
export
wait : CancelToken -> Wait e
wait (CancelToken None) = waitAnyFlag []
wait (CancelToken (Some event)) = waitEvent event
# DESUGAR
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "Wait" false) (mem "childEvent" false) (mem "isEventSet" false) (mem "liftIO" false) (mem "newEvent" false) (mem "setEventInPlace" false) (mem "waitAnyFlag" false) (mem "waitEvent" false))))
(DData Abstract "CancelToken" () ((variant "CancelToken" (ConPos (TyApp (TyCon "Option") (TyCon "Event"))))) ())
(DTypeSig true "new" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "CancelToken"))))
(DFunDef false "new" (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "CancelToken") (EApp (EVar "Some") (EApp (EVar "newEvent") (ELit LUnit)))))))
(DTypeSig true "never" (TyCon "CancelToken"))
(DFunDef false "never" () (EApp (EVar "CancelToken") (EVar "None")))
(DTypeSig true "child" (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "CancelToken"))))
(DFunDef false "child" ((PVar "parent")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "CancelToken") (EApp (EVar "Some") (EApp (EVar "eventBelow") (EVar "parent")))))))
(DTypeSig false "eventBelow" (TyFun (TyCon "CancelToken") (TyCon "Event")))
(DFunDef false "eventBelow" ((PCon "CancelToken" (PCon "None"))) (EApp (EVar "newEvent") (ELit LUnit)))
(DFunDef false "eventBelow" ((PCon "CancelToken" (PCon "Some" (PVar "event")))) (EApp (EVar "childEvent") (EVar "event")))
(DTypeSig true "cancel" (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "cancel" ((PVar "token")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setOwnEvent") (EVar "token")))))
(DTypeSig false "setOwnEvent" (TyFun (TyCon "CancelToken") (TyCon "Unit")))
(DFunDef false "setOwnEvent" ((PCon "CancelToken" (PCon "None"))) (ELit LUnit))
(DFunDef false "setOwnEvent" ((PCon "CancelToken" (PCon "Some" (PVar "event")))) (EApp (EVar "setEventInPlace") (EVar "event")))
(DTypeSig true "isCancelled" (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "isCancelled" ((PVar "token")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "isCancelledNow") (EVar "token")))))
(DTypeSig true "isCancelledNow" (TyFun (TyCon "CancelToken") (TyCon "Bool")))
(DFunDef false "isCancelledNow" ((PCon "CancelToken" (PCon "None"))) (EVar "False"))
(DFunDef false "isCancelledNow" ((PCon "CancelToken" (PCon "Some" (PVar "event")))) (EApp (EVar "isEventSet") (EVar "event")))
(DTypeSig true "wait" (TyFun (TyCon "CancelToken") (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "wait" ((PCon "CancelToken" (PCon "None"))) (EApp (EVar "waitAnyFlag") (EListLit)))
(DFunDef false "wait" ((PCon "CancelToken" (PCon "Some" (PVar "event")))) (EApp (EVar "waitEvent") (EVar "event")))
# MARK
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "Wait" false) (mem "childEvent" false) (mem "isEventSet" false) (mem "liftIO" false) (mem "newEvent" false) (mem "setEventInPlace" false) (mem "waitAnyFlag" false) (mem "waitEvent" false))))
(DData Abstract "CancelToken" () ((variant "CancelToken" (ConPos (TyApp (TyCon "Option") (TyCon "Event"))))) ())
(DTypeSig true "new" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "CancelToken"))))
(DFunDef false "new" (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "CancelToken") (EApp (EVar "Some") (EApp (EVar "newEvent") (ELit LUnit)))))))
(DTypeSig true "never" (TyCon "CancelToken"))
(DFunDef false "never" () (EApp (EVar "CancelToken") (EVar "None")))
(DTypeSig true "child" (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "CancelToken"))))
(DFunDef false "child" ((PVar "parent")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "CancelToken") (EApp (EVar "Some") (EApp (EVar "eventBelow") (EVar "parent")))))))
(DTypeSig false "eventBelow" (TyFun (TyCon "CancelToken") (TyCon "Event")))
(DFunDef false "eventBelow" ((PCon "CancelToken" (PCon "None"))) (EApp (EVar "newEvent") (ELit LUnit)))
(DFunDef false "eventBelow" ((PCon "CancelToken" (PCon "Some" (PVar "event")))) (EApp (EVar "childEvent") (EVar "event")))
(DTypeSig true "cancel" (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "cancel" ((PVar "token")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setOwnEvent") (EVar "token")))))
(DTypeSig false "setOwnEvent" (TyFun (TyCon "CancelToken") (TyCon "Unit")))
(DFunDef false "setOwnEvent" ((PCon "CancelToken" (PCon "None"))) (ELit LUnit))
(DFunDef false "setOwnEvent" ((PCon "CancelToken" (PCon "Some" (PVar "event")))) (EApp (EVar "setEventInPlace") (EVar "event")))
(DTypeSig true "isCancelled" (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "isCancelled" ((PVar "token")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "isCancelledNow") (EVar "token")))))
(DTypeSig true "isCancelledNow" (TyFun (TyCon "CancelToken") (TyCon "Bool")))
(DFunDef false "isCancelledNow" ((PCon "CancelToken" (PCon "None"))) (EVar "False"))
(DFunDef false "isCancelledNow" ((PCon "CancelToken" (PCon "Some" (PVar "event")))) (EApp (EVar "isEventSet") (EVar "event")))
(DTypeSig true "wait" (TyFun (TyCon "CancelToken") (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "wait" ((PCon "CancelToken" (PCon "None"))) (EApp (EVar "waitAnyFlag") (EListLit)))
(DFunDef false "wait" ((PCon "CancelToken" (PCon "Some" (PVar "event")))) (EApp (EVar "waitEvent") (EVar "event")))
