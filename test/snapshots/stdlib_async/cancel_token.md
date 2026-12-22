# META
source_lines=100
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
   `async.awaitAny`. -}

import async.{Async, Wait, liftIO, waitAnyFlag}

{- | A flag that asks operations to stop.

   One token can be shared by any number of operations, and cancelling it
   stops them all. A cancelled token stays cancelled. -}
export data CancelToken = CancelToken (List (Ref Bool))

-- The list is the token's own flag first, then the flag of each ancestor. A
-- token holds its ancestors rather than a parent holding its children, so a
-- token that lives as long as the program does not grow with each child made
-- from it.

-- `new` takes a `Unit` because a value built by a function call is not
-- generalised over its effect row: without the argument, every use in a
-- program would share one row (#5744).

{- | A new token, not cancelled, made when the step runs.

   One `Async` value run twice makes a new token each time.

   > Async.run (deferThen (new ()) isCancelled)
   False -}
export
new : Unit -> Async e CancelToken
new _ = liftIO (_ => CancelToken [Ref False])

{- | The token that is not cancelled. Cancelling it does nothing.

   > isCancelledNow never
   False
   > Async.run (deferThen (cancel never) (_ => isCancelled never))
   False -}
export
never : CancelToken
never = CancelToken []

{- | A new token that is cancelled when `parent` is cancelled, or on its own.
   Cancelling the child leaves the parent as it was.

   > Async.run (deferThen (new ()) (parent => deferThen (child parent) (kid => deferThen (cancel parent) (_ => isCancelled kid))))
   True
   > Async.run (deferThen (new ()) (parent => deferThen (child parent) (kid => deferThen (cancel kid) (_ => isCancelled parent))))
   False -}
export
child : CancelToken -> Async e CancelToken
child parent = liftIO (_ => CancelToken (Ref False :: flagsOf parent))

flagsOf : CancelToken -> List (Ref Bool)
flagsOf (CancelToken flags) = flags

{- | Cancels the token. Every operation holding it or a child of it stops,
   and tasks parked on it wake.

   > Async.run (deferThen (new ()) (token => deferThen (cancel token) (_ => isCancelled token)))
   True -}
export
cancel : CancelToken -> Async e Unit
cancel token = liftIO (_ => setOwnFlag token)

setOwnFlag : CancelToken -> Unit
setOwnFlag (CancelToken []) = ()
setOwnFlag (CancelToken (own :: _)) = own := True

{- | Whether the token has been cancelled, read as a step of a task. -}
export
isCancelled : CancelToken -> Async e Bool
isCancelled token = liftIO (_ => isCancelledNow token)

{- | Whether the token has been cancelled, as of when the call is evaluated.

   A check written where a list of tasks is built runs once, then: put a
   check that should see a later `cancel` inside the task with
   `isCancelled`, or park on the token with `wait`. -}
export
isCancelledNow : CancelToken -> Bool
isCancelledNow (CancelToken flags) = any (flag => !flag) flags

{- | A wait that is satisfied once the token is cancelled, for
   `async.awaitAny`. The wait of `never` is not satisfied. -}
export
wait : CancelToken -> Wait e
wait (CancelToken flags) = waitAnyFlag flags
# DESUGAR
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "waitAnyFlag" false))))
(DData Abstract "CancelToken" () ((variant "CancelToken" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeSig true "new" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "CancelToken"))))
(DFunDef false "new" (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "CancelToken") (EListLit (EApp (EVar "Ref") (EVar "False")))))))
(DTypeSig true "never" (TyCon "CancelToken"))
(DFunDef false "never" () (EApp (EVar "CancelToken") (EListLit)))
(DTypeSig true "child" (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "CancelToken"))))
(DFunDef false "child" ((PVar "parent")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "CancelToken") (EBinOp "::" (EApp (EVar "Ref") (EVar "False")) (EApp (EVar "flagsOf") (EVar "parent")))))))
(DTypeSig false "flagsOf" (TyFun (TyCon "CancelToken") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool")))))
(DFunDef false "flagsOf" ((PCon "CancelToken" (PVar "flags"))) (EVar "flags"))
(DTypeSig true "cancel" (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "cancel" ((PVar "token")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setOwnFlag") (EVar "token")))))
(DTypeSig false "setOwnFlag" (TyFun (TyCon "CancelToken") (TyCon "Unit")))
(DFunDef false "setOwnFlag" ((PCon "CancelToken" (PList))) (ELit LUnit))
(DFunDef false "setOwnFlag" ((PCon "CancelToken" (PCons (PVar "own") PWild))) (EApp (EApp (EVar "$setRef") (EVar "own")) (EVar "True")))
(DTypeSig true "isCancelled" (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "isCancelled" ((PVar "token")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "isCancelledNow") (EVar "token")))))
(DTypeSig true "isCancelledNow" (TyFun (TyCon "CancelToken") (TyCon "Bool")))
(DFunDef false "isCancelledNow" ((PCon "CancelToken" (PVar "flags"))) (EApp (EApp (EVar "any") (ELam ((PVar "flag")) (EUnOp "!" (EVar "flag")))) (EVar "flags")))
(DTypeSig true "wait" (TyFun (TyCon "CancelToken") (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "wait" ((PCon "CancelToken" (PVar "flags"))) (EApp (EVar "waitAnyFlag") (EVar "flags")))
# MARK
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "waitAnyFlag" false))))
(DData Abstract "CancelToken" () ((variant "CancelToken" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeSig true "new" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "CancelToken"))))
(DFunDef false "new" (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "CancelToken") (EListLit (EApp (EVar "Ref") (EVar "False")))))))
(DTypeSig true "never" (TyCon "CancelToken"))
(DFunDef false "never" () (EApp (EVar "CancelToken") (EListLit)))
(DTypeSig true "child" (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "CancelToken"))))
(DFunDef false "child" ((PVar "parent")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "CancelToken") (EBinOp "::" (EApp (EVar "Ref") (EVar "False")) (EApp (EVar "flagsOf") (EVar "parent")))))))
(DTypeSig false "flagsOf" (TyFun (TyCon "CancelToken") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool")))))
(DFunDef false "flagsOf" ((PCon "CancelToken" (PVar "flags"))) (EVar "flags"))
(DTypeSig true "cancel" (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "cancel" ((PVar "token")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setOwnFlag") (EVar "token")))))
(DTypeSig false "setOwnFlag" (TyFun (TyCon "CancelToken") (TyCon "Unit")))
(DFunDef false "setOwnFlag" ((PCon "CancelToken" (PList))) (ELit LUnit))
(DFunDef false "setOwnFlag" ((PCon "CancelToken" (PCons (PVar "own") PWild))) (EApp (EApp (EVar "$setRef") (EVar "own")) (EVar "True")))
(DTypeSig true "isCancelled" (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "isCancelled" ((PVar "token")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "isCancelledNow") (EVar "token")))))
(DTypeSig true "isCancelledNow" (TyFun (TyCon "CancelToken") (TyCon "Bool")))
(DFunDef false "isCancelledNow" ((PCon "CancelToken" (PVar "flags"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "flag")) (EUnOp "!" (EVar "flag")))) (EVar "flags")))
(DTypeSig true "wait" (TyFun (TyCon "CancelToken") (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "wait" ((PCon "CancelToken" (PVar "flags"))) (EApp (EVar "waitAnyFlag") (EVar "flags")))
