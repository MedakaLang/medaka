# META
source_lines=75
stages=DESUGAR,MARK
# SOURCE
-- Tests for what `stdlib/net_async.mdk` releases when a task is cancelled.
--
-- The sockets are real ones on the loopback address, at a port the kernel
-- picks, so the file runs natively only.

import async.{
  Async,
  Event,
  awaitAny,
  liftIO,
  newEvent,
  run,
  setEventInPlace,
  spawn,
  until,
  waitEvent,
}
import bytes.{Bytes, isEmpty as bytesEmpty}
import io_error.{IoError, toHostText}
import net.{Connection, Listener, connect, listen, listenPort}
import net_async as A
import test.{expectEqual}
import time.duration.{millis}

-- What the client saw when it asked for bytes from a server that sends none.
describe : Result IoError Bytes -> String
describe (Ok bs) = if bytesEmpty bs then "closed by the server" else "bytes"
describe (Err e) = "error: " ++ toHostText e

-- A handler that says it has its connection, and then waits for good.
holdOpen : Event -> Connection * -> Async <Clock, Net | e> (Result IoError Unit)
holdOpen held _ = defer
  liftIO (_ => setEventInPlace held)
  never <- liftIO (_ => newEvent ())
  awaitAny [waitEvent never]
  deferPure (Ok ())

-- Connects, and waits up to five seconds to see the server's end close.
client : Int -> Ref String -> Async <Clock, Net | e> Unit
client port seen = defer
  dialled <- liftIO (_ => connect "127.0.0.1" port)
  match dialled
    Err e => liftIO (_ => seen := "connect failed: " ++ toHostText e)
    Ok conn => defer
      got <- A.recvWithin (millis 5000) conn 8
      _ <- A.close conn
      liftIO (_ => seen := describe got)

-- Cancels the server once its handler holds the connection.
stopOnceHeld : Event -> Event -> Async <Clock, Net | e> Unit
stopOnceHeld held stop = defer
  awaitAny [waitEvent held]
  liftIO (_ => setEventInPlace stop)

serveThenCancel : Listener * -> Int -> Ref String -> Async <Clock, Net> String
serveThenCancel lis port seen = defer
  held <- liftIO (_ => newEvent ())
  stop <- liftIO (_ => newEvent ())
  spawn (client port seen)
  spawn (stopOnceHeld held stop)
  served <- until (waitEvent stop) (A.serve lis (holdOpen held))
  _ <- A.closeListener lis
  deferPure (if isNone served then
    "the server was cancelled"
  else
    "the server ended")

test "a serve loop cancelled while a handler waits closes that handler's connection" =
  let seen = Ref "the client did not finish"
  let lis = resultOrPanic "listen" (mapErr toHostText (listen "127.0.0.1" 0))
  let port = resultOrPanic "listenPort" (mapErr toHostText (listenPort lis))
  let served = run (serveThenCancel lis port seen)
  expectEqual
    ("the server was cancelled", "closed by the server")
    (served, !seen)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "spawn" false) (mem "until" false) (mem "waitEvent" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "isEmpty" false "bytesEmpty"))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "toHostText" false))))
(DUse false (UseGroup ("net") ((mem "Connection" false) (mem "Listener" false) (mem "connect" false) (mem "listen" false) (mem "listenPort" false))))
(DUse false (UseAlias ("net_async") "A"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DTypeSig false "describe" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")) (TyCon "String")))
(DFunDef false "describe" ((PCon "Ok" (PVar "bs"))) (EIf (EApp (EVar "bytesEmpty") (EVar "bs")) (ELit (LString "closed by the server")) (ELit (LString "bytes"))))
(DFunDef false "describe" ((PCon "Err" (PVar "e"))) (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "toHostText") (EVar "e"))))
(DTypeSig false "holdOpen" (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Connection") (TyAuth None)) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "holdOpen" ((PVar "held") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "held"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never"))))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "Ok") (ELit LUnit))))))))))
(DTypeSig false "client" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "client" ((PVar "port") (PVar "seen")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port"))))) (ELam ((PVar "dialled")) (EMatch (EVar "dialled") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "++" (ELit (LString "connect failed: ")) (EApp (EVar "toHostText") (EVar "e"))))))) (arm (PCon "Ok" (PVar "conn")) () (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "A.recvWithin") (EApp (EVar "millis") (ELit (LInt 5000)))) (EVar "conn")) (ELit (LInt 8)))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "conn"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "seen")) (EApp (EVar "describe") (EVar "got"))))))))))))))
(DTypeSig false "stopOnceHeld" (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "stopOnceHeld" ((PVar "held") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "held"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))
(DTypeSig false "serveThenCancel" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "String"))))))
(DFunDef false "serveThenCancel" ((PVar "lis") (PVar "port") (PVar "seen")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "client") (EVar "port")) (EVar "seen")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "stopOnceHeld") (EVar "held")) (EVar "stop")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "A.serve") (EVar "lis")) (EApp (EVar "holdOpen") (EVar "held"))))) (ELam ((PVar "served")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EVar "deferPure") (EIf (EApp (EVar "isNone") (EVar "served")) (ELit (LString "the server was cancelled")) (ELit (LString "the server ended")))))))))))))))))
(DTest false "a serve loop cancelled while a handler waits closes that handler's connection" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "lis") (EApp (EApp (EVar "resultOrPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0)))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "resultOrPanic") (ELit (LString "listenPort"))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EVar "listenPort") (EVar "lis"))))) (DoLet false false (PVar "served") (EApp (EVar "run") (EApp (EApp (EApp (EVar "serveThenCancel") (EVar "lis")) (EVar "port")) (EVar "seen")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "the server was cancelled")) (ELit (LString "closed by the server")))) (ETuple (EVar "served") (EUnOp "!" (EVar "seen")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "spawn" false) (mem "until" false) (mem "waitEvent" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "isEmpty" false "bytesEmpty"))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "toHostText" false))))
(DUse false (UseGroup ("net") ((mem "Connection" false) (mem "Listener" false) (mem "connect" false) (mem "listen" false) (mem "listenPort" false))))
(DUse false (UseAlias ("net_async") "A"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DTypeSig false "describe" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")) (TyCon "String")))
(DFunDef false "describe" ((PCon "Ok" (PVar "bs"))) (EIf (EApp (EVar "bytesEmpty") (EVar "bs")) (ELit (LString "closed by the server")) (ELit (LString "bytes"))))
(DFunDef false "describe" ((PCon "Err" (PVar "e"))) (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "toHostText") (EVar "e"))))
(DTypeSig false "holdOpen" (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Connection") (TyAuth None)) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "holdOpen" ((PVar "held") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "held"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "never"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (ELit LUnit))))))))))
(DTypeSig false "client" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "client" ((PVar "port") (PVar "seen")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port"))))) (ELam ((PVar "dialled")) (EMatch (EVar "dialled") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "++" (ELit (LString "connect failed: ")) (EApp (EVar "toHostText") (EVar "e"))))))) (arm (PCon "Ok" (PVar "conn")) () (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "A.recvWithin") (EApp (EVar "millis") (ELit (LInt 5000)))) (EVar "conn")) (ELit (LInt 8)))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "conn"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "seen")) (EApp (EVar "describe") (EVar "got"))))))))))))))
(DTypeSig false "stopOnceHeld" (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "stopOnceHeld" ((PVar "held") (PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "held"))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))
(DTypeSig false "serveThenCancel" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "String"))))))
(DFunDef false "serveThenCancel" ((PVar "lis") (PVar "port") (PVar "seen")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "client") (EVar "port")) (EVar "seen")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "stopOnceHeld") (EVar "held")) (EVar "stop")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "A.serve") (EVar "lis")) (EApp (EVar "holdOpen") (EVar "held"))))) (ELam ((PVar "served")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EIf (EApp (EVar "isNone") (EVar "served")) (ELit (LString "the server was cancelled")) (ELit (LString "the server ended")))))))))))))))))
(DTest false "a serve loop cancelled while a handler waits closes that handler's connection" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "lis") (EApp (EApp (EDictApp "resultOrPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0)))))) (DoLet false false (PVar "port") (EApp (EApp (EDictApp "resultOrPanic") (ELit (LString "listenPort"))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EVar "listenPort") (EVar "lis"))))) (DoLet false false (PVar "served") (EApp (EVar "run") (EApp (EApp (EApp (EVar "serveThenCancel") (EVar "lis")) (EVar "port")) (EVar "seen")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "the server was cancelled")) (ELit (LString "closed by the server")))) (ETuple (EVar "served") (EUnOp "!" (EVar "seen")))))))
