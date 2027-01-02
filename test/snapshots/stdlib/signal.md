# META
source_lines=235
stages=DESUGAR,MARK
# SOURCE
{- | Handling signals, such as the one Ctrl-C sends, so that a program can
   clean up before it ends.

   A signal is a short message by which the operating system, or another
   program, asks this one to do something, most often to end.

   `withCancel` runs a task with a `CancelToken` of the `async.cancel_token`
   module that is cancelled when a signal arrives. Every operation holding
   the token stops, and the program can finish what it has to. `withWatch`
   and `next` hand signals over one at a time, for a program that reacts to
   them, such as one that reads its settings again on `Hangup`.

   ```medaka
   import async.{Async, awaitAny, liftIO}
   import async.cancel_token.{CancelToken}
   import signal.{Signal(..)}

   main : Async <Clock, Signal, Stdout> Unit
   main = defer
     outcome <- Signal.withCancel [Interrupt, Terminate] (token => defer
       _ <- awaitAny [CancelToken.wait token]
       deferPure (Ok "stopped by a signal"))
     liftIO (_ => println (debug outcome))
   ```

   Outside these functions every signal has the effect the system gives it.
   Inside them, for the signals they are given:

   - A signal that arrives again before `next` has taken it may be reported
     once.
   - Several watches can be open at a time, up to 16. Each gets every signal
     it asked for.
   - A signal that was ignored when the watch was opened stays ignored and is
     not reported, so a program started with nohup survives a `Hangup`.
   - A task that does not yield, or that sits in a call such as `readLine`,
     keeps the program from noticing a signal. Once a `Hangup`, `Interrupt`
     or `Terminate` has waited three seconds without being taken, the next
     one ends the program at once.
   - The signals a program cannot watch, SIGKILL and SIGQUIT (Ctrl-\ on
     the keyboard) among them, keep their effect.
   - A program that was asked to end and did ends with its own exit status,
     not as killed by the signal.

   A watch takes its signals ahead of an open channel of the `stdio_async`
   module.

   This works in a program built with `medaka build` and under `medaka run`.
   It does not work in the browser or in `medaka repl`. -}

import async.{Async, attempt, awaitAny, liftIO, onCancel, waitFlag, waitRead}
import async.cancel_token.{CancelToken}
import async.scope.{Scope, scope}
import io_error.{IoError, fromHostText}

{- | A signal a program can watch for.

   - `Hangup` is SIGHUP: the terminal was closed. A long-running program is
     often sent it to make it read its settings again.
   - `Interrupt` is SIGINT: Ctrl-C on the keyboard.
   - `Terminate` is SIGTERM: a request to end, from another program.
   - `User1` and `User2` are SIGUSR1 and SIGUSR2, which mean what a program
     decides.
   - `WindowChange` is SIGWINCH: the terminal changed size. -}
public export data Signal =
  | Hangup
  | Interrupt
  | Terminate
  | User1
  | User2
  | WindowChange
  deriving (Eq, Ord, Debug)

-- The runtime names a watch by the descriptor that is readable while a signal
-- waits in it, and gives that number to another watch once this one is over, so
-- nothing passes `fd` on when `over` is set. `taken` holds the signals the
-- runtime handed over together and `next` has yet to report; `some` says that
-- there are any, and wakes the tasks parked on `fd`, which then has none.

{- | An open watch: the signals a program asked for, from `withWatch`. -}
export data Watch = Watch {
  fd : Int,
  taken : Ref Int,
  some : Ref Bool,
  over : Ref Bool,
}

{- | Runs `body` with a token that is cancelled when one of `signals`
   arrives.

   Further ones are then ignored for three seconds, and one that comes later
   than that ends the program at once, so a user who presses Ctrl-C again is
   not kept waiting by a `body` that is slow to stop. When `body` has
   finished, the signals have their earlier effect again. The result is that
   of `body`, or the error that kept the signals from being watched.

   ```medaka
   import async.{Async, awaitAny, liftIO}
   import async.cancel_token as CancelToken
   import io_error.{IoError}
   import signal.{Signal(..), withCancel}

   -- Runs until Ctrl-C, and then says goodbye.
   untilStopped : Async <Clock, Signal, Stdout> (Result IoError Unit)
   untilStopped =
     withCancel
       [Interrupt, Terminate]
       (token => defer
         awaitAny [CancelToken.wait token]
         liftIO (_ => putStrLn "stopping")
         deferPure (Ok ()))
   ``` -}
export
withCancel : List Signal ->
  (CancelToken -> Async <Clock, Signal | e> (Result IoError a)) ->
  Async <Clock, Signal | e> (Result IoError a)
withCancel signals body = withWatch
  signals
  (watch => defer
    token <- CancelToken.new ()
    scope
      (owner => defer
        Scope.spawn owner (cancelOnArrival watch token)
        result <- body token
        -- the watcher waits for a signal or for the watch to close, which comes
        -- only after this scope has answered
        Scope.cancel owner
        deferPure result))

{- | Runs `body` while watching for `signals`, which `next` reports.

   When `body` has finished or been cancelled, the signals have their earlier
   effect again, and `next` answers `None` to a task that is still asking. A
   signal that was not taken by then is dropped. The result is that of `body`,
   or the error that kept the signals from being watched. -}
export
withWatch : List Signal ->
  (Watch -> Async <Clock, Signal | e> (Result IoError a)) ->
  Async <Clock, Signal | e> (Result IoError a)
withWatch signals body = defer
  opened <- liftIO (_ => mapErr fromHostText (openWatch signals))
  match opened
    Err e => deferPure (Err e)
    Ok watch => defer
      outcome <- onCancel (body watch) (liftIO (_ => closeWatch watch))
      _ <- liftIO (_ => closeWatch watch)
      deferPure outcome

{- | The next signal `watch` was asked for, or `None` once the watch is over.

   The task parks until one arrives. When two tasks ask, each signal goes to
   one of them.

   ```medaka
   import async.{Async}
   import io_error.{IoError}
   import signal.{Signal(..), Watch, next, withWatch}

   -- Runs an action each time the program is sent a hangup signal.
   reloadOnHangup : Async <Clock, Signal | e> Unit ->
     Async <Clock, Signal | e> (Result IoError Unit)
   reloadOnHangup reload = withWatch [Hangup] (go reload)

   go : Async <Clock, Signal | e> Unit ->
     Watch ->
     Async <Clock, Signal | e> (Result IoError Unit)
   go reload watch = defer
     got <- next watch
     match got
       None => deferPure (Ok ())
       Some _ => defer
         reload
         go reload watch
   ``` -}
export
next : Watch -> Async <Clock, Signal | e> (Option Signal)
next watch = defer
  found <- attempt (_ => takeOne watch)
  match found
    Some answer => deferPure answer
    None => deferThen (park watch) (_ => next watch)

-- Cancels the token on the first signal and leaves the signal waiting in the
-- runtime, whose three-second rule counts from it.
cancelOnArrival : Watch -> CancelToken -> Async <Clock, Signal | e> Unit
-- The loop is this function and not a `where`-local one: a local function
-- cannot carry a signature, and without one its effect row does not unify
-- with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
cancelOnArrival watch token = defer
  arrived <- liftIO (_ =>
    if !watch.over then None else Some (signalPendingRaw watch.fd False /= 0))
  match arrived
    None => deferPure ()
    Some True => CancelToken.cancel token
    Some False => deferThen (park watch) (_ => cancelOnArrival watch token)

park : Watch -> Async <Clock | e> Unit
park watch =
  awaitAny [waitRead watch.fd, waitFlag watch.some, waitFlag watch.over]

-- What `next` answers now, or `None` when there is nothing to answer yet.
takeOne : Watch -> <Signal> Option (Option Signal)
takeOne watch =
  if !watch.over then
    Some None
  else
    let waiting = bitOr !watch.taken (signalPendingRaw watch.fd True)
    let first = find (s => bitAnd waiting (bitOf s) /= 0) allSignals
    let rest = waiting - optionOr 0 (map bitOf first)
    watch.taken := rest
    watch.some := rest /= 0
    map Some first

openWatch : List Signal -> <Signal> Result String Watch
openWatch signals =
  map
    (fd => Watch { fd = fd, taken = Ref 0, some = Ref False, over = Ref False })
    (signalWatchRaw (fold (set s => bitOr set (bitOf s)) 0 signals))

closeWatch : Watch -> <Signal> Unit
closeWatch watch =
  watch.over := True
  signalUnwatchRaw watch.fd

allSignals : List Signal
allSignals = [Hangup, Interrupt, Terminate, User1, User2, WindowChange]

-- The bit of a signal in the sets the runtime takes and gives.
bitOf : Signal -> Int
bitOf Hangup = 1
bitOf Interrupt = 2
bitOf Terminate = 4
bitOf User1 = 8
bitOf User2 = 16
bitOf WindowChange = 32
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "attempt" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "onCancel" false) (mem "waitFlag" false) (mem "waitRead" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "fromHostText" false))))
(DData Public "Signal" () ((variant "Hangup" (ConPos)) (variant "Interrupt" (ConPos)) (variant "Terminate" (ConPos)) (variant "User1" (ConPos)) (variant "User2" (ConPos)) (variant "WindowChange" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Signal")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Hangup") (PCon "Hangup")) () (EVar "True")) (arm (PTuple (PCon "Interrupt") (PCon "Interrupt")) () (EVar "True")) (arm (PTuple (PCon "Terminate") (PCon "Terminate")) () (EVar "True")) (arm (PTuple (PCon "User1") (PCon "User1")) () (EVar "True")) (arm (PTuple (PCon "User2") (PCon "User2")) () (EVar "True")) (arm (PTuple (PCon "WindowChange") (PCon "WindowChange")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Signal")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Hangup") (PCon "Hangup")) () (EVar "Eq")) (arm (PTuple (PCon "Hangup") (PCon "Interrupt")) () (EVar "Lt")) (arm (PTuple (PCon "Hangup") (PCon "Terminate")) () (EVar "Lt")) (arm (PTuple (PCon "Hangup") (PCon "User1")) () (EVar "Lt")) (arm (PTuple (PCon "Hangup") (PCon "User2")) () (EVar "Lt")) (arm (PTuple (PCon "Hangup") (PCon "WindowChange")) () (EVar "Lt")) (arm (PTuple (PCon "Interrupt") (PCon "Hangup")) () (EVar "Gt")) (arm (PTuple (PCon "Interrupt") (PCon "Interrupt")) () (EVar "Eq")) (arm (PTuple (PCon "Interrupt") (PCon "Terminate")) () (EVar "Lt")) (arm (PTuple (PCon "Interrupt") (PCon "User1")) () (EVar "Lt")) (arm (PTuple (PCon "Interrupt") (PCon "User2")) () (EVar "Lt")) (arm (PTuple (PCon "Interrupt") (PCon "WindowChange")) () (EVar "Lt")) (arm (PTuple (PCon "Terminate") (PCon "Hangup")) () (EVar "Gt")) (arm (PTuple (PCon "Terminate") (PCon "Interrupt")) () (EVar "Gt")) (arm (PTuple (PCon "Terminate") (PCon "Terminate")) () (EVar "Eq")) (arm (PTuple (PCon "Terminate") (PCon "User1")) () (EVar "Lt")) (arm (PTuple (PCon "Terminate") (PCon "User2")) () (EVar "Lt")) (arm (PTuple (PCon "Terminate") (PCon "WindowChange")) () (EVar "Lt")) (arm (PTuple (PCon "User1") (PCon "Hangup")) () (EVar "Gt")) (arm (PTuple (PCon "User1") (PCon "Interrupt")) () (EVar "Gt")) (arm (PTuple (PCon "User1") (PCon "Terminate")) () (EVar "Gt")) (arm (PTuple (PCon "User1") (PCon "User1")) () (EVar "Eq")) (arm (PTuple (PCon "User1") (PCon "User2")) () (EVar "Lt")) (arm (PTuple (PCon "User1") (PCon "WindowChange")) () (EVar "Lt")) (arm (PTuple (PCon "User2") (PCon "Hangup")) () (EVar "Gt")) (arm (PTuple (PCon "User2") (PCon "Interrupt")) () (EVar "Gt")) (arm (PTuple (PCon "User2") (PCon "Terminate")) () (EVar "Gt")) (arm (PTuple (PCon "User2") (PCon "User1")) () (EVar "Gt")) (arm (PTuple (PCon "User2") (PCon "User2")) () (EVar "Eq")) (arm (PTuple (PCon "User2") (PCon "WindowChange")) () (EVar "Lt")) (arm (PTuple (PCon "WindowChange") (PCon "Hangup")) () (EVar "Gt")) (arm (PTuple (PCon "WindowChange") (PCon "Interrupt")) () (EVar "Gt")) (arm (PTuple (PCon "WindowChange") (PCon "Terminate")) () (EVar "Gt")) (arm (PTuple (PCon "WindowChange") (PCon "User1")) () (EVar "Gt")) (arm (PTuple (PCon "WindowChange") (PCon "User2")) () (EVar "Gt")) (arm (PTuple (PCon "WindowChange") (PCon "WindowChange")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Signal")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Hangup") () (ELit (LString "Hangup"))) (arm (PCon "Interrupt") () (ELit (LString "Interrupt"))) (arm (PCon "Terminate") () (ELit (LString "Terminate"))) (arm (PCon "User1") () (ELit (LString "User1"))) (arm (PCon "User2") () (ELit (LString "User2"))) (arm (PCon "WindowChange") () (ELit (LString "WindowChange")))))))
(DData Abstract "Watch" () ((variant "Watch" (ConNamed (field "fd" (TyCon "Int")) (field "taken" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "some" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "over" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeSig true "withCancel" (TyFun (TyApp (TyCon "List") (TyCon "Signal")) (TyFun (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a"))))))
(DFunDef false "withCancel" ((PVar "signals") (PVar "body")) (EApp (EApp (EVar "withWatch") (EVar "signals")) (ELam ((PVar "watch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "cancelOnArrival") (EVar "watch")) (EVar "token")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "body") (EVar "token"))) (ELam ((PVar "result")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "result")))))))))))))))
(DTypeSig true "withWatch" (TyFun (TyApp (TyCon "List") (TyCon "Signal")) (TyFun (TyFun (TyCon "Watch") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a"))))))
(DFunDef false "withWatch" ((PVar "signals") (PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "openWatch") (EVar "signals")))))) (ELam ((PVar "opened")) (EMatch (EVar "opened") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "e")))) (arm (PCon "Ok" (PVar "watch")) () (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "onCancel") (EApp (EVar "body") (EVar "watch"))) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "closeWatch") (EVar "watch")))))) (ELam ((PVar "outcome")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "closeWatch") (EVar "watch"))))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "outcome")))))))))))
(DTypeSig true "next" (TyFun (TyCon "Watch") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyCon "Option") (TyCon "Signal")))))
(DFunDef false "next" ((PVar "watch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "attempt") (ELam (PWild) (EApp (EVar "takeOne") (EVar "watch"))))) (ELam ((PVar "found")) (EMatch (EVar "found") (arm (PCon "Some" (PVar "answer")) () (EApp (EVar "deferPure") (EVar "answer"))) (arm (PCon "None") () (EApp (EApp (EVar "deferThen") (EApp (EVar "park") (EVar "watch"))) (ELam (PWild) (EApp (EVar "next") (EVar "watch")))))))))
(DTypeSig false "cancelOnArrival" (TyFun (TyCon "Watch") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "cancelOnArrival" ((PVar "watch") (PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EIf (EUnOp "!" (EFieldAccess (EVar "watch") "over")) (EVar "None") (EApp (EVar "Some") (EBinOp "/=" (EApp (EApp (EVar "signalPendingRaw") (EFieldAccess (EVar "watch") "fd")) (EVar "False")) (ELit (LInt 0)))))))) (ELam ((PVar "arrived")) (EMatch (EVar "arrived") (arm (PCon "None") () (EApp (EVar "deferPure") (ELit LUnit))) (arm (PCon "Some" (PCon "True")) () (EApp (EVar "CancelToken.cancel") (EVar "token"))) (arm (PCon "Some" (PCon "False")) () (EApp (EApp (EVar "deferThen") (EApp (EVar "park") (EVar "watch"))) (ELam (PWild) (EApp (EApp (EVar "cancelOnArrival") (EVar "watch")) (EVar "token")))))))))
(DTypeSig false "park" (TyFun (TyCon "Watch") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "park" ((PVar "watch")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitRead") (EFieldAccess (EVar "watch") "fd")) (EApp (EVar "waitFlag") (EFieldAccess (EVar "watch") "some")) (EApp (EVar "waitFlag") (EFieldAccess (EVar "watch") "over")))))
(DTypeSig false "takeOne" (TyFun (TyCon "Watch") (TyEffect ("Signal") None (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Signal"))))))
(DFunDef false "takeOne" ((PVar "watch")) (EIf (EUnOp "!" (EFieldAccess (EVar "watch") "over")) (EApp (EVar "Some") (EVar "None")) (EBlock (DoLet false false (PVar "waiting") (EApp (EApp (EVar "bitOr") (EUnOp "!" (EFieldAccess (EVar "watch") "taken"))) (EApp (EApp (EVar "signalPendingRaw") (EFieldAccess (EVar "watch") "fd")) (EVar "True")))) (DoLet false false (PVar "first") (EApp (EApp (EVar "find") (ELam ((PVar "s")) (EBinOp "/=" (EApp (EApp (EVar "bitAnd") (EVar "waiting")) (EApp (EVar "bitOf") (EVar "s"))) (ELit (LInt 0))))) (EVar "allSignals"))) (DoLet false false (PVar "rest") (EBinOp "-" (EVar "waiting") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "map") (EVar "bitOf")) (EVar "first"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "taken")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "some")) (EBinOp "/=" (EVar "rest") (ELit (LInt 0))))) (DoExpr (EApp (EApp (EVar "map") (EVar "Some")) (EVar "first"))))))
(DTypeSig false "openWatch" (TyFun (TyApp (TyCon "List") (TyCon "Signal")) (TyEffect ("Signal") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Watch")))))
(DFunDef false "openWatch" ((PVar "signals")) (EApp (EApp (EVar "map") (ELam ((PVar "fd")) (ERecordCreate "Watch" ((fa "fd" (EVar "fd")) (fa "taken" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "some" (EApp (EVar "Ref") (EVar "False"))) (fa "over" (EApp (EVar "Ref") (EVar "False"))))))) (EApp (EVar "signalWatchRaw") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "set") (PVar "s")) (EApp (EApp (EVar "bitOr") (EVar "set")) (EApp (EVar "bitOf") (EVar "s"))))) (ELit (LInt 0))) (EVar "signals")))))
(DTypeSig false "closeWatch" (TyFun (TyCon "Watch") (TyEffect ("Signal") None (TyCon "Unit"))))
(DFunDef false "closeWatch" ((PVar "watch")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "over")) (EVar "True"))) (DoExpr (EApp (EVar "signalUnwatchRaw") (EFieldAccess (EVar "watch") "fd")))))
(DTypeSig false "allSignals" (TyApp (TyCon "List") (TyCon "Signal")))
(DFunDef false "allSignals" () (EListLit (EVar "Hangup") (EVar "Interrupt") (EVar "Terminate") (EVar "User1") (EVar "User2") (EVar "WindowChange")))
(DTypeSig false "bitOf" (TyFun (TyCon "Signal") (TyCon "Int")))
(DFunDef false "bitOf" ((PCon "Hangup")) (ELit (LInt 1)))
(DFunDef false "bitOf" ((PCon "Interrupt")) (ELit (LInt 2)))
(DFunDef false "bitOf" ((PCon "Terminate")) (ELit (LInt 4)))
(DFunDef false "bitOf" ((PCon "User1")) (ELit (LInt 8)))
(DFunDef false "bitOf" ((PCon "User2")) (ELit (LInt 16)))
(DFunDef false "bitOf" ((PCon "WindowChange")) (ELit (LInt 32)))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "attempt" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "onCancel" false) (mem "waitFlag" false) (mem "waitRead" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "fromHostText" false))))
(DData Public "Signal" () ((variant "Hangup" (ConPos)) (variant "Interrupt" (ConPos)) (variant "Terminate" (ConPos)) (variant "User1" (ConPos)) (variant "User2" (ConPos)) (variant "WindowChange" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Signal")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Hangup") (PCon "Hangup")) () (EVar "True")) (arm (PTuple (PCon "Interrupt") (PCon "Interrupt")) () (EVar "True")) (arm (PTuple (PCon "Terminate") (PCon "Terminate")) () (EVar "True")) (arm (PTuple (PCon "User1") (PCon "User1")) () (EVar "True")) (arm (PTuple (PCon "User2") (PCon "User2")) () (EVar "True")) (arm (PTuple (PCon "WindowChange") (PCon "WindowChange")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Signal")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Hangup") (PCon "Hangup")) () (EVar "Eq")) (arm (PTuple (PCon "Hangup") (PCon "Interrupt")) () (EVar "Lt")) (arm (PTuple (PCon "Hangup") (PCon "Terminate")) () (EVar "Lt")) (arm (PTuple (PCon "Hangup") (PCon "User1")) () (EVar "Lt")) (arm (PTuple (PCon "Hangup") (PCon "User2")) () (EVar "Lt")) (arm (PTuple (PCon "Hangup") (PCon "WindowChange")) () (EVar "Lt")) (arm (PTuple (PCon "Interrupt") (PCon "Hangup")) () (EVar "Gt")) (arm (PTuple (PCon "Interrupt") (PCon "Interrupt")) () (EVar "Eq")) (arm (PTuple (PCon "Interrupt") (PCon "Terminate")) () (EVar "Lt")) (arm (PTuple (PCon "Interrupt") (PCon "User1")) () (EVar "Lt")) (arm (PTuple (PCon "Interrupt") (PCon "User2")) () (EVar "Lt")) (arm (PTuple (PCon "Interrupt") (PCon "WindowChange")) () (EVar "Lt")) (arm (PTuple (PCon "Terminate") (PCon "Hangup")) () (EVar "Gt")) (arm (PTuple (PCon "Terminate") (PCon "Interrupt")) () (EVar "Gt")) (arm (PTuple (PCon "Terminate") (PCon "Terminate")) () (EVar "Eq")) (arm (PTuple (PCon "Terminate") (PCon "User1")) () (EVar "Lt")) (arm (PTuple (PCon "Terminate") (PCon "User2")) () (EVar "Lt")) (arm (PTuple (PCon "Terminate") (PCon "WindowChange")) () (EVar "Lt")) (arm (PTuple (PCon "User1") (PCon "Hangup")) () (EVar "Gt")) (arm (PTuple (PCon "User1") (PCon "Interrupt")) () (EVar "Gt")) (arm (PTuple (PCon "User1") (PCon "Terminate")) () (EVar "Gt")) (arm (PTuple (PCon "User1") (PCon "User1")) () (EVar "Eq")) (arm (PTuple (PCon "User1") (PCon "User2")) () (EVar "Lt")) (arm (PTuple (PCon "User1") (PCon "WindowChange")) () (EVar "Lt")) (arm (PTuple (PCon "User2") (PCon "Hangup")) () (EVar "Gt")) (arm (PTuple (PCon "User2") (PCon "Interrupt")) () (EVar "Gt")) (arm (PTuple (PCon "User2") (PCon "Terminate")) () (EVar "Gt")) (arm (PTuple (PCon "User2") (PCon "User1")) () (EVar "Gt")) (arm (PTuple (PCon "User2") (PCon "User2")) () (EVar "Eq")) (arm (PTuple (PCon "User2") (PCon "WindowChange")) () (EVar "Lt")) (arm (PTuple (PCon "WindowChange") (PCon "Hangup")) () (EVar "Gt")) (arm (PTuple (PCon "WindowChange") (PCon "Interrupt")) () (EVar "Gt")) (arm (PTuple (PCon "WindowChange") (PCon "Terminate")) () (EVar "Gt")) (arm (PTuple (PCon "WindowChange") (PCon "User1")) () (EVar "Gt")) (arm (PTuple (PCon "WindowChange") (PCon "User2")) () (EVar "Gt")) (arm (PTuple (PCon "WindowChange") (PCon "WindowChange")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Signal")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Hangup") () (ELit (LString "Hangup"))) (arm (PCon "Interrupt") () (ELit (LString "Interrupt"))) (arm (PCon "Terminate") () (ELit (LString "Terminate"))) (arm (PCon "User1") () (ELit (LString "User1"))) (arm (PCon "User2") () (ELit (LString "User2"))) (arm (PCon "WindowChange") () (ELit (LString "WindowChange")))))))
(DData Abstract "Watch" () ((variant "Watch" (ConNamed (field "fd" (TyCon "Int")) (field "taken" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "some" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "over" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeSig true "withCancel" (TyFun (TyApp (TyCon "List") (TyCon "Signal")) (TyFun (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a"))))))
(DFunDef false "withCancel" ((PVar "signals") (PVar "body")) (EApp (EApp (EVar "withWatch") (EVar "signals")) (ELam ((PVar "watch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "cancelOnArrival") (EVar "watch")) (EVar "token")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "body") (EVar "token"))) (ELam ((PVar "result")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "result")))))))))))))))
(DTypeSig true "withWatch" (TyFun (TyApp (TyCon "List") (TyCon "Signal")) (TyFun (TyFun (TyCon "Watch") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a"))))))
(DFunDef false "withWatch" ((PVar "signals") (PVar "body")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "openWatch") (EVar "signals")))))) (ELam ((PVar "opened")) (EMatch (EVar "opened") (arm (PCon "Err" (PVar "e")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "e")))) (arm (PCon "Ok" (PVar "watch")) () (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "onCancel") (EApp (EVar "body") (EVar "watch"))) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "closeWatch") (EVar "watch")))))) (ELam ((PVar "outcome")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "closeWatch") (EVar "watch"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "outcome")))))))))))
(DTypeSig true "next" (TyFun (TyCon "Watch") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyCon "Option") (TyCon "Signal")))))
(DFunDef false "next" ((PVar "watch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "attempt") (ELam (PWild) (EApp (EVar "takeOne") (EVar "watch"))))) (ELam ((PVar "found")) (EMatch (EVar "found") (arm (PCon "Some" (PVar "answer")) () (EApp (EMethodRef "deferPure") (EVar "answer"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "park") (EVar "watch"))) (ELam (PWild) (EApp (EVar "next") (EVar "watch")))))))))
(DTypeSig false "cancelOnArrival" (TyFun (TyCon "Watch") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "cancelOnArrival" ((PVar "watch") (PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EIf (EUnOp "!" (EFieldAccess (EVar "watch") "over")) (EVar "None") (EApp (EVar "Some") (EBinOp "/=" (EApp (EApp (EVar "signalPendingRaw") (EFieldAccess (EVar "watch") "fd")) (EVar "False")) (ELit (LInt 0)))))))) (ELam ((PVar "arrived")) (EMatch (EVar "arrived") (arm (PCon "None") () (EApp (EMethodRef "deferPure") (ELit LUnit))) (arm (PCon "Some" (PCon "True")) () (EApp (EVar "CancelToken.cancel") (EVar "token"))) (arm (PCon "Some" (PCon "False")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "park") (EVar "watch"))) (ELam (PWild) (EApp (EApp (EVar "cancelOnArrival") (EVar "watch")) (EVar "token")))))))))
(DTypeSig false "park" (TyFun (TyCon "Watch") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "park" ((PVar "watch")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitRead") (EFieldAccess (EVar "watch") "fd")) (EApp (EVar "waitFlag") (EFieldAccess (EVar "watch") "some")) (EApp (EVar "waitFlag") (EFieldAccess (EVar "watch") "over")))))
(DTypeSig false "takeOne" (TyFun (TyCon "Watch") (TyEffect ("Signal") None (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Signal"))))))
(DFunDef false "takeOne" ((PVar "watch")) (EIf (EUnOp "!" (EFieldAccess (EVar "watch") "over")) (EApp (EVar "Some") (EVar "None")) (EBlock (DoLet false false (PVar "waiting") (EApp (EApp (EVar "bitOr") (EUnOp "!" (EFieldAccess (EVar "watch") "taken"))) (EApp (EApp (EVar "signalPendingRaw") (EFieldAccess (EVar "watch") "fd")) (EVar "True")))) (DoLet false false (PVar "first") (EApp (EApp (EDictApp "find") (ELam ((PVar "s")) (EBinOp "/=" (EApp (EApp (EVar "bitAnd") (EVar "waiting")) (EApp (EVar "bitOf") (EVar "s"))) (ELit (LInt 0))))) (EVar "allSignals"))) (DoLet false false (PVar "rest") (EBinOp "-" (EVar "waiting") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EMethodRef "map") (EVar "bitOf")) (EVar "first"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "taken")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "some")) (EBinOp "/=" (EVar "rest") (ELit (LInt 0))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "Some")) (EVar "first"))))))
(DTypeSig false "openWatch" (TyFun (TyApp (TyCon "List") (TyCon "Signal")) (TyEffect ("Signal") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Watch")))))
(DFunDef false "openWatch" ((PVar "signals")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "fd")) (ERecordCreate "Watch" ((fa "fd" (EVar "fd")) (fa "taken" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "some" (EApp (EVar "Ref") (EVar "False"))) (fa "over" (EApp (EVar "Ref") (EVar "False"))))))) (EApp (EVar "signalWatchRaw") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "set") (PVar "s")) (EApp (EApp (EVar "bitOr") (EVar "set")) (EApp (EVar "bitOf") (EVar "s"))))) (ELit (LInt 0))) (EVar "signals")))))
(DTypeSig false "closeWatch" (TyFun (TyCon "Watch") (TyEffect ("Signal") None (TyCon "Unit"))))
(DFunDef false "closeWatch" ((PVar "watch")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "over")) (EVar "True"))) (DoExpr (EApp (EVar "signalUnwatchRaw") (EFieldAccess (EVar "watch") "fd")))))
(DTypeSig false "allSignals" (TyApp (TyCon "List") (TyCon "Signal")))
(DFunDef false "allSignals" () (EListLit (EVar "Hangup") (EVar "Interrupt") (EVar "Terminate") (EVar "User1") (EVar "User2") (EVar "WindowChange")))
(DTypeSig false "bitOf" (TyFun (TyCon "Signal") (TyCon "Int")))
(DFunDef false "bitOf" ((PCon "Hangup")) (ELit (LInt 1)))
(DFunDef false "bitOf" ((PCon "Interrupt")) (ELit (LInt 2)))
(DFunDef false "bitOf" ((PCon "Terminate")) (ELit (LInt 4)))
(DFunDef false "bitOf" ((PCon "User1")) (ELit (LInt 8)))
(DFunDef false "bitOf" ((PCon "User2")) (ELit (LInt 16)))
(DFunDef false "bitOf" ((PCon "WindowChange")) (ELit (LInt 32)))
