# META
source_lines=120
stages=DESUGAR,MARK
# SOURCE
import async.{
  Async,
  Wait,
  awaitAny,
  childEvent,
  isEventSet,
  liftIO,
  newEvent,
  run,
  setEventInPlace,
  sleep,
  waitAnyFlag,
  waitEvent,
  yield,
}
import async.scope.{Scope, scope}
import list.{reverse}
import test.{expectAll, expectEqual, expectTrue}
import time.duration.{millis}

turns : Int -> Async e Unit
turns n = if n <= 0 then deferPure () else deferThen yield (_ => turns (n - 1))

-- Starts a task for each wait, numbered from 1, that logs its number once woken.
watchers : Scope -> Ref (List Int) -> Int -> List (Wait e) -> Async e Unit
watchers owner log first waits = go first waits
  where
    go _ [] = deferPure ()
    go n (w :: ws) = defer
      _ <- Scope.spawn
        owner
        (deferThen (awaitAny [w]) (_ => liftIO (_ => log := n :: !log)))
      go (n + 1) ws

test "one event wakes its tasks in the order they parked, with those of its children" =
  let event = newEvent ()
  let child = childEvent event
  let log = Ref []
  run
    (scope (owner => defer
      _ <- watchers owner log 1 [
        waitEvent child,
        waitEvent event,
        waitEvent child,
        waitEvent event,
      ]
      _ <- turns 3
      liftIO (_ => setEventInPlace event)))
  expectEqual [1, 2, 3, 4] (reverse !log)

test "a child set alone wakes its own tasks and no others" =
  let event = newEvent ()
  let child = childEvent event
  let log = Ref []
  let seen =
    run
      (scope (owner => defer
        _ <- watchers owner log 1 [waitEvent event, waitEvent child]
        _ <- turns 3
        _ <- liftIO (_ => setEventInPlace child)
        _ <- turns 3
        early <- liftIO (_ => !log)
        _ <- liftIO (_ => setEventInPlace event)
        deferPure early))
  expectEqual ([2], [2, 1]) (seen, reverse !log)

test "an event set before a task waits on it, or above it, does not park the task" =
  let event = newEvent ()
  let below = childEvent (childEvent event)
  setEventInPlace event
  run (awaitAny [waitEvent below])
  expectTrue (isEventSet below)

test "a task that waits on an event, a flag and the clock wakes once" =
  let event = newEvent ()
  let flag = Ref False
  let wakes = Ref 0
  run
    (scope (owner => defer
      _ <- Scope.spawn
        owner
        (deferThen
          (awaitAny [
            waitEvent event,
            waitAnyFlag [flag],
            waitEvent event,
          ])
          (_ => liftIO (_ => wakes := !wakes + 1)))
      _ <- turns 2
      _ <- liftIO (_ => flag := True)
      _ <- liftIO (_ => setEventInPlace event)
      sleep (millis 2)))
  expectEqual 1 !wakes

-- A child whose tasks have all gone is dropped by its parent, and must still be
-- set through it when a task comes back.
test "a child waited on again after its tasks have gone is still set by its parent" =
  let event = newEvent ()
  let child = childEvent event
  let log = Ref []
  let visit =
    owner e => defer
      let flag = Ref False
      _ <- Scope.spawn owner (awaitAny [waitEvent e, waitAnyFlag [flag]])
      _ <- turns 2
      _ <- liftIO (_ => flag := True)
      turns 2
  let visits owner n =
    if n <= 0 then
      deferPure ()
    else
      deferThen (visit owner (childEvent event)) (_ => visits owner (n - 1))
  run
    (scope (owner => defer
      _ <- visit owner child
      _ <- visits owner 40
      _ <- watchers owner log 1 [waitEvent child]
      _ <- turns 2
      liftIO (_ => setEventInPlace event)))
  expectAll [expectTrue (isEventSet child), expectEqual [1] !log]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "awaitAny" false) (mem "childEvent" false) (mem "isEventSet" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "sleep" false) (mem "waitAnyFlag" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DTypeSig false "turns" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "turns" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "turns") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "watchers" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "watchers" ((PVar "owner") (PVar "log") (PVar "first") (PVar "waits")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "deferPure") (ELit LUnit))) (clause ((PVar "n") (PCons (PVar "w") (PVar "ws"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EVar "w")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "log")))))))))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "ws"))))))) (EApp (EApp (EVar "go") (EVar "first")) (EVar "waits"))))
(DTest false "one event wakes its tasks in the order they parked, with those of its children" (EBlock (DoLet false false (PVar "event") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "child") (EApp (EVar "childEvent") (EVar "event"))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "watchers") (EVar "owner")) (EVar "log")) (ELit (LInt 1))) (EListLit (EApp (EVar "waitEvent") (EVar "child")) (EApp (EVar "waitEvent") (EVar "event")) (EApp (EVar "waitEvent") (EVar "child")) (EApp (EVar "waitEvent") (EVar "event"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "turns") (ELit (LInt 3)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "event")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))
(DTest false "a child set alone wakes its own tasks and no others" (EBlock (DoLet false false (PVar "event") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "child") (EApp (EVar "childEvent") (EVar "event"))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "watchers") (EVar "owner")) (EVar "log")) (ELit (LInt 1))) (EListLit (EApp (EVar "waitEvent") (EVar "event")) (EApp (EVar "waitEvent") (EVar "child"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "turns") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "child"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "turns") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EUnOp "!" (EVar "log"))))) (ELam ((PVar "early")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "event"))))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "early")))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "seen") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "an event set before a task waits on it, or above it, does not park the task" (EBlock (DoLet false false (PVar "event") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "below") (EApp (EVar "childEvent") (EApp (EVar "childEvent") (EVar "event")))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "event"))) (DoExpr (EApp (EVar "run") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "below")))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "isEventSet") (EVar "below"))))))
(DTest false "a task that waits on an event, a flag and the clock wakes once" (EBlock (DoLet false false (PVar "event") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "flag") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "wakes") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "event")) (EApp (EVar "waitAnyFlag") (EListLit (EVar "flag"))) (EApp (EVar "waitEvent") (EVar "event"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "wakes")) (EBinOp "+" (EUnOp "!" (EVar "wakes")) (ELit (LInt 1)))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "turns") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "flag")) (EVar "True"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "event"))))) (ELam (PWild) (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 2)))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EUnOp "!" (EVar "wakes"))))))
(DTest false "a child waited on again after its tasks have gone is still set by its parent" (EBlock (DoLet false false (PVar "event") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "child") (EApp (EVar "childEvent") (EVar "event"))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "visit") (ELam ((PVar "owner") (PVar "e")) (ELet false (PVar "flag") (EApp (EVar "Ref") (EVar "False")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "e")) (EApp (EVar "waitAnyFlag") (EListLit (EVar "flag"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "turns") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "flag")) (EVar "True"))))) (ELam (PWild) (EApp (EVar "turns") (ELit (LInt 2)))))))))))) (DoLet false true (PVar "visits") (ELam ((PVar "owner")) (ELam ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "visit") (EVar "owner")) (EApp (EVar "childEvent") (EVar "event")))) (ELam (PWild) (EApp (EApp (EVar "visits") (EVar "owner")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "visit") (EVar "owner")) (EVar "child"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "visits") (EVar "owner")) (ELit (LInt 40)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "watchers") (EVar "owner")) (EVar "log")) (ELit (LInt 1))) (EListLit (EApp (EVar "waitEvent") (EVar "child"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "turns") (ELit (LInt 2)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "event")))))))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EVar "isEventSet") (EVar "child"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)))) (EUnOp "!" (EVar "log"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "awaitAny" false) (mem "childEvent" false) (mem "isEventSet" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "sleep" false) (mem "waitAnyFlag" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DTypeSig false "turns" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "turns" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "turns") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "watchers" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "watchers" ((PVar "owner") (PVar "log") (PVar "first") (PVar "waits")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EMethodRef "deferPure") (ELit LUnit))) (clause ((PVar "n") (PCons (PVar "w") (PVar "ws"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EVar "w")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "log")))))))))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "ws"))))))) (EApp (EApp (EVar "go") (EVar "first")) (EVar "waits"))))
(DTest false "one event wakes its tasks in the order they parked, with those of its children" (EBlock (DoLet false false (PVar "event") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "child") (EApp (EVar "childEvent") (EVar "event"))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "watchers") (EVar "owner")) (EVar "log")) (ELit (LInt 1))) (EListLit (EApp (EVar "waitEvent") (EVar "child")) (EApp (EVar "waitEvent") (EVar "event")) (EApp (EVar "waitEvent") (EVar "child")) (EApp (EVar "waitEvent") (EVar "event"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "turns") (ELit (LInt 3)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "event")))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))
(DTest false "a child set alone wakes its own tasks and no others" (EBlock (DoLet false false (PVar "event") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "child") (EApp (EVar "childEvent") (EVar "event"))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "watchers") (EVar "owner")) (EVar "log")) (ELit (LInt 1))) (EListLit (EApp (EVar "waitEvent") (EVar "event")) (EApp (EVar "waitEvent") (EVar "child"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "turns") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "child"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "turns") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EUnOp "!" (EVar "log"))))) (ELam ((PVar "early")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "event"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "early")))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "seen") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))))))))
(DTest false "an event set before a task waits on it, or above it, does not park the task" (EBlock (DoLet false false (PVar "event") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "below") (EApp (EVar "childEvent") (EApp (EVar "childEvent") (EVar "event")))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "event"))) (DoExpr (EApp (EVar "run") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "below")))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "isEventSet") (EVar "below"))))))
(DTest false "a task that waits on an event, a flag and the clock wakes once" (EBlock (DoLet false false (PVar "event") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "flag") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "wakes") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "event")) (EApp (EVar "waitAnyFlag") (EListLit (EVar "flag"))) (EApp (EVar "waitEvent") (EVar "event"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "wakes")) (EBinOp "+" (EUnOp "!" (EVar "wakes")) (ELit (LInt 1)))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "turns") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "flag")) (EVar "True"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "event"))))) (ELam (PWild) (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 2)))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EUnOp "!" (EVar "wakes"))))))
(DTest false "a child waited on again after its tasks have gone is still set by its parent" (EBlock (DoLet false false (PVar "event") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "child") (EApp (EVar "childEvent") (EVar "event"))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "visit") (ELam ((PVar "owner") (PVar "e")) (ELet false (PVar "flag") (EApp (EVar "Ref") (EVar "False")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "e")) (EApp (EVar "waitAnyFlag") (EListLit (EVar "flag"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "turns") (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "flag")) (EVar "True"))))) (ELam (PWild) (EApp (EVar "turns") (ELit (LInt 2)))))))))))) (DoLet false true (PVar "visits") (ELam ((PVar "owner")) (ELam ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "visit") (EVar "owner")) (EApp (EVar "childEvent") (EVar "event")))) (ELam (PWild) (EApp (EApp (EVar "visits") (EVar "owner")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))))) (DoExpr (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "visit") (EVar "owner")) (EVar "child"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "visits") (EVar "owner")) (ELit (LInt 40)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "watchers") (EVar "owner")) (EVar "log")) (ELit (LInt 1))) (EListLit (EApp (EVar "waitEvent") (EVar "child"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "turns") (ELit (LInt 2)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "event")))))))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EVar "isEventSet") (EVar "child"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)))) (EUnOp "!" (EVar "log"))))))))
