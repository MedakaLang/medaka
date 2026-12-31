# META
source_lines=215
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/signal.mdk`. The program signals itself through `/bin/kill`,
-- which returns once the system has recorded the signal, and then parks on it.
-- What a signal does to a program that is not watching needs a program of its
-- own: `test/stdio_async_runtime_test.mdk`.

import async.{
  Async, awaitAny, liftIO, run, await, until, newEvent, setEventInPlace,
  waitEvent, waitRead, timeout
}
import async.cancel_token.{CancelToken}
import async.scope.{Scope, scope}
import env as Env
import io_error.{IoError, Kind(..), new}
import list.{sort}
import signal.{Signal(..), Watch, next, withCancel, withWatch}
import test.{expectAll, expectEqual, expectNone, expectOkThen, fail}
import time.duration.{seconds}

send : String -> <Env, Exec "/bin/kill"> Unit
send name = match runCommand "/bin/kill" ["-s", name, intToString (Env.pid ())]
  Ok (0, _, _) => ()
  failed => panic "kill -s \{name}: \{debug failed}"

sending : String -> Async <Env, Exec "/bin/kill" | e> Unit
sending name = liftIO (_ => send name)

posixNames : List (Signal, String)
posixNames = [
  (Hangup, "HUP"),
  (Interrupt, "INT"),
  (Terminate, "TERM"),
  (User1, "USR1"),
  (User2, "USR2"),
  (WindowChange, "WINCH"),
]

-- `n` steps that do nothing, none of them a place where a task is cancelled.
-- A test file is self-contained, so this is `async_cancel_test`'s helper again.
-- lint-disable-next-line rule-duplicate-body
idle : Int -> Async e Unit
idle n =
  if n <= 0 then deferPure () else deferThen (deferPure ()) (_ => idle (n - 1))

-- `operation` begun by a task that is already cancelled: the task cancels its
-- own region and takes steps enough for that to arrive, none of them a wait.
-- `None` when the operation did not complete.
-- A test file is self-contained, so this is `async_cancel_test`'s helper again.
-- lint-disable-next-line rule-duplicate-body
cancelledBefore : Async e a -> Async e (Option a)
cancelledBefore operation = defer
  stop <- liftIO (_ => newEvent ())
  until (waitEvent stop) (defer
    liftIO (_ => setEventInPlace stop)
    idle 6
    operation)

test "each constructor is its own signal" =
  expectAll
    (map
      ((signal, name) =>
        expectEqual
          (Ok (Some signal))
          (run
            (withWatch (map fst posixNames) (watch => defer
              sending name
              deferMap Ok (next watch)))))
      posixNames)

test "every open watch gets every signal it asked for" =
  expectEqual
    (Ok (Some User1, Some User1))
    (run
      (withWatch
        [User1, User2]
        (outer =>
          withWatch
            [User1]
            (inner => defer
              sending "USR1"
              a <- next outer
              b <- next inner
              deferPure (Ok (a, b))))))

test "signals that wait together are reported one at a time" =
  expectEqual
    (Ok [Some Terminate, Some User2])
    (run
      (withWatch
        [User2, Terminate]
        (watch => defer
          sending "TERM"
          sending "USR2"
          a <- next watch
          b <- next watch
          deferPure (Ok (sort [a, b])))))

test "two tasks asking each get one of two signals that wait together" =
  expectEqual
    (Ok [Some User1, Some User2])
    (run
      (scope (owner =>
        withWatch
          [User1, User2]
          (watch => defer
            first <- Scope.spawnTask owner (next watch)
            second <- Scope.spawnTask owner (next watch)
            sending "USR1"
            sending "USR2"
            a <- await first
            b <- await second
            deferPure (Ok (sort [a, b]))))))

test "next answers None once the watch is over" =
  match run (withWatch [User1] (watch => deferPure (Ok watch)))
    Err e => fail "the watch did not open: \{e}"
    Ok watch => expectNone (run (next watch))

countSignals : Watch -> Int -> Async <Clock, Signal | e> Int
countSignals watch seen = defer
  arrived <- next watch
  match arrived
    None => deferPure seen
    Some _ => countSignals watch (seen + 1)

test "a task looping on next ends with the watch" =
  expectOkThen
    (counting => expectEqual 0 (run (await counting)))
    (run
      (scope (owner =>
        withWatch
          [User1]
          (watch =>
            deferMap Ok (Scope.spawnTask owner (countSignals watch 0))))))

test "withCancel cancels its token and the children of it" =
  expectEqual
    (Ok (True, True))
    (run
      (withCancel
        [Interrupt, Terminate]
        (token => defer
          child <- CancelToken.child token
          sending "TERM"
          _ <- awaitAny [CancelToken.wait child]
          parentToo <- CancelToken.isCancelled token
          childToo <- CancelToken.isCancelled child
          deferPure (Ok (parentToo, childToo)))))

test "a body that ends by itself gives its result, and run returns" = expectAll
  [
    expectEqual (Ok 7) (run (withCancel [Terminate] (_ => deferPure (Ok 7)))),
    expectEqual
      (Err (new TimedOut "slow"))
      (run
        (withCancel
          [Terminate]
          (_ =>
            deferPure
              (Err (new TimedOut "slow")) : Async e (Result IoError Int)))),
  ]

nested : Int -> Async <Clock, Signal | e> (Result IoError Int)
nested 0 = deferPure (Ok 0)
nested n = withWatch [User1] (_ => nested (n - 1))

test "a seventeenth watch is refused, and the others close" = expectAll [
  expectEqual (Ok 0) (run (nested 16)),
  match run (nested 17)
    Err e => expectEqual ResourceBusy e.kind
    Ok _ => fail "17 watches opened",
  expectEqual (Ok 0) (run (nested 16)),
]

-- A watch whose task is cancelled while it waits inside it.
cutWatch : Unit -> Async <Clock, Signal | e> (Option (Result IoError Int))
cutWatch _ = defer
  stop <- liftIO (_ => newEvent ())
  until
    (waitEvent stop)
    (withWatch
      [User1]
      (_ => defer
        liftIO (_ => setEventInPlace stop)
        never <- liftIO (_ => newEvent ())
        awaitAny [waitEvent never]
        deferPure (Ok 1)))

-- `n` such watches one after another: how many of them were cut.
cutWatches : Int -> Int -> Async <Clock, Signal | e> Int
cutWatches 0 cut = deferPure cut
cutWatches n cut = deferThen (cutWatch ()) (got => cutWatches (n - 1) (if isNone
  got then
  cut + 1
else
  cut))

test "a watch whose task is cancelled is closed: after seventeen of them, sixteen more open" = expectAll
  [
    expectEqual 17 (run (cutWatches 17 0)),
    expectEqual (Ok 0) (run (nested 16)),
  ]

test "next begun by a cancelled task leaves a recorded signal for the next one" =
  expectEqual
    (Ok (None, Some (Some User1)))
    (run
      (withWatch
        [User1]
        (watch => defer
          sending "USR1"
          awaitAny [waitRead watch.fd]
          cut <- cancelledBefore (next watch)
          -- bounded: a signal that was taken would leave this parked
          kept <- timeout (seconds 5) (next watch)
          deferPure (Ok (cut, kept)))))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "run" false) (mem "await" false) (mem "until" false) (mem "newEvent" false) (mem "setEventInPlace" false) (mem "waitEvent" false) (mem "waitRead" false) (mem "timeout" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseAlias ("env") "Env"))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "new" false))))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("signal") ((mem "Signal" true) (mem "Watch" false) (mem "next" false) (mem "withCancel" false) (mem "withWatch" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectOkThen" false) (mem "fail" false))))
(DUse false (UseGroup ("time" "duration") ((mem "seconds" false))))
(DTypeSig false "send" (TyFun (TyCon "String") (TyEffect ("Env" (atom "Exec" "/bin/kill")) None (TyCon "Unit"))))
(DFunDef false "send" ((PVar "name")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "/bin/kill"))) (EListLit (ELit (LString "-s")) (EVar "name") (EApp (EVar "intToString") (EApp (EVar "Env.pid") (ELit LUnit))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (ELit LUnit)) (arm (PVar "failed") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "kill -s ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "failed")))) (ELit (LString "")))))))
(DTypeSig false "sending" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyRow ("Env" (atom "Exec" "/bin/kill")) (Some "e"))) (TyCon "Unit"))))
(DFunDef false "sending" ((PVar "name")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "send") (EVar "name")))))
(DTypeSig false "posixNames" (TyApp (TyCon "List") (TyTuple (TyCon "Signal") (TyCon "String"))))
(DFunDef false "posixNames" () (EListLit (ETuple (EVar "Hangup") (ELit (LString "HUP"))) (ETuple (EVar "Interrupt") (ELit (LString "INT"))) (ETuple (EVar "Terminate") (ELit (LString "TERM"))) (ETuple (EVar "User1") (ELit (LString "USR1"))) (ETuple (EVar "User2") (ELit (LString "USR2"))) (ETuple (EVar "WindowChange") (ELit (LString "WINCH")))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EVar "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTest false "each constructor is its own signal" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "signal") (PVar "name"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "signal")))) (EApp (EVar "run") (EApp (EApp (EVar "withWatch") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "posixNames"))) (ELam ((PVar "watch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (EVar "name"))) (ELam (PWild) (EApp (EApp (EVar "deferMap") (EVar "Ok")) (EApp (EVar "next") (EVar "watch"))))))))))) (EVar "posixNames"))))
(DTest false "every open watch gets every signal it asked for" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EApp (EVar "Some") (EVar "User1")) (EApp (EVar "Some") (EVar "User1"))))) (EApp (EVar "run") (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1") (EVar "User2"))) (ELam ((PVar "outer")) (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1"))) (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "USR1")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "next") (EVar "outer"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "next") (EVar "inner"))) (ELam ((PVar "b")) (EApp (EVar "deferPure") (EApp (EVar "Ok") (ETuple (EVar "a") (EVar "b")))))))))))))))))
(DTest false "signals that wait together are reported one at a time" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EVar "Some") (EVar "Terminate")) (EApp (EVar "Some") (EVar "User2"))))) (EApp (EVar "run") (EApp (EApp (EVar "withWatch") (EListLit (EVar "User2") (EVar "Terminate"))) (ELam ((PVar "watch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "TERM")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "USR2")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "next") (EVar "watch"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "next") (EVar "watch"))) (ELam ((PVar "b")) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "sort") (EListLit (EVar "a") (EVar "b"))))))))))))))))))
(DTest false "two tasks asking each get one of two signals that wait together" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EVar "Some") (EVar "User1")) (EApp (EVar "Some") (EVar "User2"))))) (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1") (EVar "User2"))) (ELam ((PVar "watch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "next") (EVar "watch")))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "next") (EVar "watch")))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "USR1")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "USR2")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "first"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "second"))) (ELam ((PVar "b")) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "sort") (EListLit (EVar "a") (EVar "b"))))))))))))))))))))))))
(DTest false "next answers None once the watch is over" (EMatch (EApp (EVar "run") (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1"))) (ELam ((PVar "watch")) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "watch")))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "the watch did not open: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "watch")) () (EApp (EVar "expectNone") (EApp (EVar "run") (EApp (EVar "next") (EVar "watch")))))))
(DTypeSig false "countSignals" (TyFun (TyCon "Watch") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyCon "Int")))))
(DFunDef false "countSignals" ((PVar "watch") (PVar "seen")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "next") (EVar "watch"))) (ELam ((PVar "arrived")) (EMatch (EVar "arrived") (arm (PCon "None") () (EApp (EVar "deferPure") (EVar "seen"))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "countSignals") (EVar "watch")) (EBinOp "+" (EVar "seen") (ELit (LInt 1)))))))))
(DTest false "a task looping on next ends with the watch" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "counting")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "run") (EApp (EVar "await") (EVar "counting")))))) (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1"))) (ELam ((PVar "watch")) (EApp (EApp (EVar "deferMap") (EVar "Ok")) (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "countSignals") (EVar "watch")) (ELit (LInt 0))))))))))))
(DTest false "withCancel cancels its token and the children of it" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "True") (EVar "True")))) (EApp (EVar "run") (EApp (EApp (EVar "withCancel") (EListLit (EVar "Interrupt") (EVar "Terminate"))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "token"))) (ELam ((PVar "child")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "TERM")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "CancelToken.wait") (EVar "child"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "token"))) (ELam ((PVar "parentToo")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "child"))) (ELam ((PVar "childToo")) (EApp (EVar "deferPure") (EApp (EVar "Ok") (ETuple (EVar "parentToo") (EVar "childToo")))))))))))))))))))
(DTest false "a body that ends by itself gives its result, and run returns" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 7)))) (EApp (EVar "run") (EApp (EApp (EVar "withCancel") (EListLit (EVar "Terminate"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "Ok") (ELit (LInt 7)))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "new") (EVar "TimedOut")) (ELit (LString "slow"))))) (EApp (EVar "run") (EApp (EApp (EVar "withCancel") (EListLit (EVar "Terminate"))) (ELam (PWild) (EAnnot (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EApp (EVar "new") (EVar "TimedOut")) (ELit (LString "slow"))))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))))))))))
(DTypeSig false "nested" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))))
(DFunDef false "nested" ((PLit (LInt 0))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (ELit (LInt 0)))))
(DFunDef false "nested" ((PVar "n")) (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1"))) (ELam (PWild) (EApp (EVar "nested") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))
(DTest false "a seventeenth watch is refused, and the others close" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EVar "run") (EApp (EVar "nested") (ELit (LInt 16))))) (EMatch (EApp (EVar "run") (EApp (EVar "nested") (ELit (LInt 17)))) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "expectEqual") (EVar "ResourceBusy")) (EFieldAccess (EVar "e") "kind"))) (arm (PCon "Ok" PWild) () (EApp (EVar "fail") (ELit (LString "17 watches opened"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EVar "run") (EApp (EVar "nested") (ELit (LInt 16))))))))
(DTypeSig false "cutWatch" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int"))))))
(DFunDef false "cutWatch" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never"))))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "Ok") (ELit (LInt 1))))))))))))))))
(DTypeSig false "cutWatches" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyCon "Int")))))
(DFunDef false "cutWatches" ((PLit (LInt 0)) (PVar "cut")) (EApp (EVar "deferPure") (EVar "cut")))
(DFunDef false "cutWatches" ((PVar "n") (PVar "cut")) (EApp (EApp (EVar "deferThen") (EApp (EVar "cutWatch") (ELit LUnit))) (ELam ((PVar "got")) (EApp (EApp (EVar "cutWatches") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EIf (EApp (EVar "isNone") (EVar "got")) (EBinOp "+" (EVar "cut") (ELit (LInt 1))) (EVar "cut"))))))
(DTest false "a watch whose task is cancelled is closed: after seventeen of them, sixteen more open" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 17))) (EApp (EVar "run") (EApp (EApp (EVar "cutWatches") (ELit (LInt 17))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EVar "run") (EApp (EVar "nested") (ELit (LInt 16))))))))
(DTest false "next begun by a cancelled task leaves a recorded signal for the next one" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "None") (EApp (EVar "Some") (EApp (EVar "Some") (EVar "User1")))))) (EApp (EVar "run") (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1"))) (ELam ((PVar "watch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "USR1")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitRead") (EFieldAccess (EVar "watch") "fd"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "next") (EVar "watch")))) (ELam ((PVar "cut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "seconds") (ELit (LInt 5)))) (EApp (EVar "next") (EVar "watch")))) (ELam ((PVar "kept")) (EApp (EVar "deferPure") (EApp (EVar "Ok") (ETuple (EVar "cut") (EVar "kept")))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "run" false) (mem "await" false) (mem "until" false) (mem "newEvent" false) (mem "setEventInPlace" false) (mem "waitEvent" false) (mem "waitRead" false) (mem "timeout" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseAlias ("env") "Env"))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "new" false))))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("signal") ((mem "Signal" true) (mem "Watch" false) (mem "next" false) (mem "withCancel" false) (mem "withWatch" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectOkThen" false) (mem "fail" false))))
(DUse false (UseGroup ("time" "duration") ((mem "seconds" false))))
(DTypeSig false "send" (TyFun (TyCon "String") (TyEffect ("Env" (atom "Exec" "/bin/kill")) None (TyCon "Unit"))))
(DFunDef false "send" ((PVar "name")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "/bin/kill"))) (EListLit (ELit (LString "-s")) (EVar "name") (EApp (EVar "intToString") (EApp (EVar "Env.pid") (ELit LUnit))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (ELit LUnit)) (arm (PVar "failed") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "kill -s ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "failed")))) (ELit (LString "")))))))
(DTypeSig false "sending" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyRow ("Env" (atom "Exec" "/bin/kill")) (Some "e"))) (TyCon "Unit"))))
(DFunDef false "sending" ((PVar "name")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "send") (EVar "name")))))
(DTypeSig false "posixNames" (TyApp (TyCon "List") (TyTuple (TyCon "Signal") (TyCon "String"))))
(DFunDef false "posixNames" () (EListLit (ETuple (EVar "Hangup") (ELit (LString "HUP"))) (ETuple (EVar "Interrupt") (ELit (LString "INT"))) (ETuple (EVar "Terminate") (ELit (LString "TERM"))) (ETuple (EVar "User1") (ELit (LString "USR1"))) (ETuple (EVar "User2") (ELit (LString "USR2"))) (ETuple (EVar "WindowChange") (ELit (LString "WINCH")))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EMethodRef "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTest false "each constructor is its own signal" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "signal") (PVar "name"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "signal")))) (EApp (EVar "run") (EApp (EApp (EVar "withWatch") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "posixNames"))) (ELam ((PVar "watch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (EVar "name"))) (ELam (PWild) (EApp (EApp (EMethodRef "deferMap") (EVar "Ok")) (EApp (EVar "next") (EVar "watch"))))))))))) (EVar "posixNames"))))
(DTest false "every open watch gets every signal it asked for" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EApp (EVar "Some") (EVar "User1")) (EApp (EVar "Some") (EVar "User1"))))) (EApp (EVar "run") (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1") (EVar "User2"))) (ELam ((PVar "outer")) (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1"))) (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "USR1")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "next") (EVar "outer"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "next") (EVar "inner"))) (ELam ((PVar "b")) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (ETuple (EVar "a") (EVar "b")))))))))))))))))
(DTest false "signals that wait together are reported one at a time" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EVar "Some") (EVar "Terminate")) (EApp (EVar "Some") (EVar "User2"))))) (EApp (EVar "run") (EApp (EApp (EVar "withWatch") (EListLit (EVar "User2") (EVar "Terminate"))) (ELam ((PVar "watch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "TERM")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "USR2")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "next") (EVar "watch"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "next") (EVar "watch"))) (ELam ((PVar "b")) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "sort") (EListLit (EVar "a") (EVar "b"))))))))))))))))))
(DTest false "two tasks asking each get one of two signals that wait together" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EVar "Some") (EVar "User1")) (EApp (EVar "Some") (EVar "User2"))))) (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1") (EVar "User2"))) (ELam ((PVar "watch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "next") (EVar "watch")))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "next") (EVar "watch")))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "USR1")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "USR2")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "first"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "second"))) (ELam ((PVar "b")) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "sort") (EListLit (EVar "a") (EVar "b"))))))))))))))))))))))))
(DTest false "next answers None once the watch is over" (EMatch (EApp (EVar "run") (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1"))) (ELam ((PVar "watch")) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "watch")))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "the watch did not open: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "watch")) () (EApp (EVar "expectNone") (EApp (EVar "run") (EApp (EVar "next") (EVar "watch")))))))
(DTypeSig false "countSignals" (TyFun (TyCon "Watch") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyCon "Int")))))
(DFunDef false "countSignals" ((PVar "watch") (PVar "seen")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "next") (EVar "watch"))) (ELam ((PVar "arrived")) (EMatch (EVar "arrived") (arm (PCon "None") () (EApp (EMethodRef "deferPure") (EVar "seen"))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "countSignals") (EVar "watch")) (EBinOp "+" (EVar "seen") (ELit (LInt 1)))))))))
(DTest false "a task looping on next ends with the watch" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "counting")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "run") (EApp (EVar "await") (EVar "counting")))))) (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1"))) (ELam ((PVar "watch")) (EApp (EApp (EMethodRef "deferMap") (EVar "Ok")) (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "countSignals") (EVar "watch")) (ELit (LInt 0))))))))))))
(DTest false "withCancel cancels its token and the children of it" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "True") (EVar "True")))) (EApp (EVar "run") (EApp (EApp (EVar "withCancel") (EListLit (EVar "Interrupt") (EVar "Terminate"))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.child") (EVar "token"))) (ELam ((PVar "child")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "TERM")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "CancelToken.wait") (EVar "child"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "token"))) (ELam ((PVar "parentToo")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.isCancelled") (EVar "child"))) (ELam ((PVar "childToo")) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (ETuple (EVar "parentToo") (EVar "childToo")))))))))))))))))))
(DTest false "a body that ends by itself gives its result, and run returns" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 7)))) (EApp (EVar "run") (EApp (EApp (EVar "withCancel") (EListLit (EVar "Terminate"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (ELit (LInt 7)))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "new") (EVar "TimedOut")) (ELit (LString "slow"))))) (EApp (EVar "run") (EApp (EApp (EVar "withCancel") (EListLit (EVar "Terminate"))) (ELam (PWild) (EAnnot (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EApp (EVar "new") (EVar "TimedOut")) (ELit (LString "slow"))))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))))))))))
(DTypeSig false "nested" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))))
(DFunDef false "nested" ((PLit (LInt 0))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (ELit (LInt 0)))))
(DFunDef false "nested" ((PVar "n")) (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1"))) (ELam (PWild) (EApp (EVar "nested") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))
(DTest false "a seventeenth watch is refused, and the others close" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EVar "run") (EApp (EVar "nested") (ELit (LInt 16))))) (EMatch (EApp (EVar "run") (EApp (EVar "nested") (ELit (LInt 17)))) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "expectEqual") (EVar "ResourceBusy")) (EFieldAccess (EVar "e") "kind"))) (arm (PCon "Ok" PWild) () (EApp (EVar "fail") (ELit (LString "17 watches opened"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EVar "run") (EApp (EVar "nested") (ELit (LInt 16))))))))
(DTypeSig false "cutWatch" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int"))))))
(DFunDef false "cutWatch" (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (ELit (LInt 1))))))))))))))))
(DTypeSig false "cutWatches" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Signal") (Some "e"))) (TyCon "Int")))))
(DFunDef false "cutWatches" ((PLit (LInt 0)) (PVar "cut")) (EApp (EMethodRef "deferPure") (EVar "cut")))
(DFunDef false "cutWatches" ((PVar "n") (PVar "cut")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "cutWatch") (ELit LUnit))) (ELam ((PVar "got")) (EApp (EApp (EVar "cutWatches") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EIf (EApp (EVar "isNone") (EVar "got")) (EBinOp "+" (EVar "cut") (ELit (LInt 1))) (EVar "cut"))))))
(DTest false "a watch whose task is cancelled is closed: after seventeen of them, sixteen more open" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 17))) (EApp (EVar "run") (EApp (EApp (EVar "cutWatches") (ELit (LInt 17))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EVar "run") (EApp (EVar "nested") (ELit (LInt 16))))))))
(DTest false "next begun by a cancelled task leaves a recorded signal for the next one" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "None") (EApp (EVar "Some") (EApp (EVar "Some") (EVar "User1")))))) (EApp (EVar "run") (EApp (EApp (EVar "withWatch") (EListLit (EVar "User1"))) (ELam ((PVar "watch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sending") (ELit (LString "USR1")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitRead") (EFieldAccess (EVar "watch") "fd"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "next") (EVar "watch")))) (ELam ((PVar "cut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "seconds") (ELit (LInt 5)))) (EApp (EVar "next") (EVar "watch")))) (ELam ((PVar "kept")) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (ETuple (EVar "cut") (EVar "kept")))))))))))))))))
