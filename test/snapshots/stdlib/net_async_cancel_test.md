# META
source_lines=180
stages=DESUGAR,MARK
# SOURCE
-- Tests for what `stdlib/net_async.mdk` does when a task is cancelled: what
-- it releases, and what it does not begin.
--
-- The sockets are real ones on the loopback address, at a port the kernel
-- picks, so the file runs natively only.

import async.{
  Async,
  Event,
  await,
  awaitAny,
  liftIO,
  newEvent,
  run,
  setEventInPlace,
  spawn,
  spawnTask,
  timeout,
  until,
  waitEvent,
}
import bytes.{Bytes, concat, decodeUtf8Lossy, encodeUtf8, isEmpty as bytesEmpty}
import bytes as B
import list.{replicate}
import string.{repeat}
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

-- `n` steps that do nothing, none of them a place where a task is cancelled.
-- `async_cancel_test`'s helper again: one shared copy would need a new
-- stdlib export, because no module both test files import can hold it.
-- lint-disable-next-line rule-duplicate-body
idle : Int -> Async e Unit
idle n =
  if n <= 0 then deferPure () else deferThen (deferPure ()) (_ => idle (n - 1))

-- `operation` begun by a task that is already cancelled: the task cancels its
-- own region and takes steps enough for that to arrive, none of them a wait.
-- `async_cancel_test`'s helper again, for the reason `idle` is.
-- lint-disable-next-line rule-duplicate-body
cancelledBefore : Async e a -> Async e (Option a)
cancelledBefore operation = defer
  stop <- liftIO (_ => newEvent ())
  until (waitEvent stop) (defer
    liftIO (_ => setEventInPlace stop)
    idle 6
    operation)

orPanic : String -> Result IoError a -> a
orPanic what r = resultOrPanic what (mapErr toHostText r)

text : Result IoError Bytes -> String
text (Ok bs) = decodeUtf8Lossy bs
text (Err e) = "error: " ++ toHostText e

-- Every operation here would finish at once if it began: bytes wait at `far`,
-- its socket has room, and a second connection waits at the listener.  What
-- follows shows that none began: the bytes are still there, nothing but
-- "after" reaches `near`, and the connection is still to be accepted.
begunCancelled : Listener * ->
  Int ->
  Async <Clock, Net> (List Bool, String, String, Bool)
begunCancelled lis port = defer
  near <- liftIO (_ => orPanic "connect" (connect "127.0.0.1" port))
  far <- deferMap (orPanic "accept") (A.accept lis)
  _ <- A.sendAll near (encodeUtf8 "ping")
  second <- liftIO (_ => orPanic "connect" (connect "127.0.0.1" port))
  received <- cancelledBefore (A.recv far 8)
  sent <- cancelledBefore (A.send far (encodeUtf8 "lost"))
  sentAll <- cancelledBefore (A.sendAll far (encodeUtf8 "lost"))
  accepted <- cancelledBefore (A.accept lis)
  got <- A.recvWithin (millis 5000) far 8
  _ <- A.sendAll far (encodeUtf8 "after")
  heard <- A.recvWithin (millis 5000) near 16
  waiting <- timeout (millis 5000) (A.accept lis)
  _ <- A.close near
  _ <- A.close far
  _ <- A.close second
  _ <- A.closeListener lis
  deferPure (
    [isSome received, isSome sent, isSome sentAll, isSome accepted],
    text got,
    text heard,
    map isOk waiting == Some True,
  )

test "a socket operation begun by a cancelled task does not start: nothing is read, sent or accepted" =
  let lis = orPanic "listen" (listen "127.0.0.1" 0)
  let port = orPanic "listenPort" (listenPort lis)
  expectEqual
    ([False, False, False, False], "ping", "after", True)
    (run (begunCancelled lis port))

-- 16 MiB, which `sendAll` sends 64 KiB at a time.
payload : Bytes
payload = concat (replicate 256 (encodeUtf8 (repeat 65536 "x")))

-- Reads up to 1 MiB at a time until the peer closes, and answers how much
-- came: more each turn than `sendAll` sends in one, so the sender's socket
-- always has room and the sender never parks.
drained : Connection * -> Async <Clock, Net> Int
drained conn = go 0
  where
    go total = deferThen (A.recv conn 1048576) (got => match got
      Ok bs if not (bytesEmpty bs) => go (total + B.length bs)
      _ => deferPure total)

sendCut : Listener * -> Int -> Async <Clock, Net> (Bool, Bool)
sendCut lis port = defer
  near <- liftIO (_ => orPanic "connect" (connect "127.0.0.1" port))
  far <- deferMap (orPanic "accept") (A.accept lis)
  reader <- spawnTask (drained far)
  stop <- liftIO (_ => newEvent ())
  spawn (deferThen (idle 40) (_ => liftIO (_ => setEventInPlace stop)))
  sent <- until (waitEvent stop) (A.sendAll near payload)
  _ <- A.close near
  arrived <- await reader
  _ <- A.close far
  _ <- A.closeListener lis
  deferPure (isNone sent, arrived < B.length payload)

test "sendAll sends no further chunk once its task is cancelled, though the socket takes every chunk at once" =
  let lis = orPanic "listen" (listen "127.0.0.1" 0)
  let port = orPanic "listenPort" (listenPort lis)
  expectEqual (True, True) (run (sendCut lis port))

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
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "await" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "spawn" false) (mem "spawnTask" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "concat" false) (mem "decodeUtf8Lossy" false) (mem "encodeUtf8" false) (mem "isEmpty" false "bytesEmpty"))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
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
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EVar "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTypeSig false "orPanic" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyVar "a"))))
(DFunDef false "orPanic" ((PVar "what") (PVar "r")) (EApp (EApp (EVar "resultOrPanic") (EVar "what")) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EVar "r"))))
(DTypeSig false "text" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")) (TyCon "String")))
(DFunDef false "text" ((PCon "Ok" (PVar "bs"))) (EApp (EVar "decodeUtf8Lossy") (EVar "bs")))
(DFunDef false "text" ((PCon "Err" (PVar "e"))) (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "toHostText") (EVar "e"))))
(DTypeSig false "begunCancelled" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyTuple (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "String") (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "begunCancelled" ((PVar "lis") (PVar "port")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "near")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferMap") (EApp (EVar "orPanic") (ELit (LString "accept")))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "far")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "A.sendAll") (EVar "near")) (EApp (EVar "encodeUtf8") (ELit (LString "ping"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.recv") (EVar "far")) (ELit (LInt 8))))) (ELam ((PVar "received")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.send") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "lost")))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.sendAll") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "lost")))))) (ELam ((PVar "sentAll")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "accepted")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "A.recvWithin") (EApp (EVar "millis") (ELit (LInt 5000)))) (EVar "far")) (ELit (LInt 8)))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "A.sendAll") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "after"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "A.recvWithin") (EApp (EVar "millis") (ELit (LInt 5000)))) (EVar "near")) (ELit (LInt 16)))) (ELam ((PVar "heard")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5000)))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "waiting")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "near"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "far"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "second"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EListLit (EApp (EVar "isSome") (EVar "received")) (EApp (EVar "isSome") (EVar "sent")) (EApp (EVar "isSome") (EVar "sentAll")) (EApp (EVar "isSome") (EVar "accepted"))) (EApp (EVar "text") (EVar "got")) (EApp (EVar "text") (EVar "heard")) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "isOk")) (EVar "waiting")) (EApp (EVar "Some") (EVar "True"))))))))))))))))))))))))))))))))))))))
(DTest false "a socket operation begun by a cancelled task does not start: nothing is read, sent or accepted" (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EVar "False") (EVar "False") (EVar "False") (EVar "False")) (ELit (LString "ping")) (ELit (LString "after")) (EVar "True"))) (EApp (EVar "run") (EApp (EApp (EVar "begunCancelled") (EVar "lis")) (EVar "port")))))))
(DTypeSig false "payload" (TyCon "Bytes"))
(DFunDef false "payload" () (EApp (EVar "concat") (EApp (EApp (EVar "replicate") (ELit (LInt 256))) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 65536))) (ELit (LString "x")))))))
(DTypeSig false "drained" (TyFun (TyApp (TyCon "Connection") (TyAuth None)) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Int"))))
(DFunDef false "drained" ((PVar "conn")) (ELetGroup ((lgb "go" (clause ((PVar "total")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "A.recv") (EVar "conn")) (ELit (LInt 1048576)))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Ok" (PVar "bs")) ((GBool (EApp (EVar "not") (EApp (EVar "bytesEmpty") (EVar "bs"))))) (EApp (EVar "go") (EBinOp "+" (EVar "total") (EApp (EVar "B.length") (EVar "bs"))))) (arm PWild () (EApp (EVar "deferPure") (EVar "total"))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "sendCut" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "sendCut" ((PVar "lis") (PVar "port")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "near")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferMap") (EApp (EVar "orPanic") (ELit (LString "accept")))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "far")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EVar "drained") (EVar "far")))) (ELam ((PVar "reader")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 40)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "A.sendAll") (EVar "near")) (EVar "payload")))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "near"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "reader"))) (ELam ((PVar "arrived")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "far"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EApp (EVar "isNone") (EVar "sent")) (EBinOp "<" (EVar "arrived") (EApp (EVar "B.length") (EVar "payload"))))))))))))))))))))))))))
(DTest false "sendAll sends no further chunk once its task is cancelled, though the socket takes every chunk at once" (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True"))) (EApp (EVar "run") (EApp (EApp (EVar "sendCut") (EVar "lis")) (EVar "port")))))))
(DTest false "a serve loop cancelled while a handler waits closes that handler's connection" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "lis") (EApp (EApp (EVar "resultOrPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0)))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "resultOrPanic") (ELit (LString "listenPort"))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EVar "listenPort") (EVar "lis"))))) (DoLet false false (PVar "served") (EApp (EVar "run") (EApp (EApp (EApp (EVar "serveThenCancel") (EVar "lis")) (EVar "port")) (EVar "seen")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "the server was cancelled")) (ELit (LString "closed by the server")))) (ETuple (EVar "served") (EUnOp "!" (EVar "seen")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "await" false) (mem "awaitAny" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "spawn" false) (mem "spawnTask" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "concat" false) (mem "decodeUtf8Lossy" false) (mem "encodeUtf8" false) (mem "isEmpty" false "bytesEmpty"))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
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
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EMethodRef "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTypeSig false "orPanic" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyVar "a"))))
(DFunDef false "orPanic" ((PVar "what") (PVar "r")) (EApp (EApp (EDictApp "resultOrPanic") (EVar "what")) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EVar "r"))))
(DTypeSig false "text" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")) (TyCon "String")))
(DFunDef false "text" ((PCon "Ok" (PVar "bs"))) (EApp (EVar "decodeUtf8Lossy") (EVar "bs")))
(DFunDef false "text" ((PCon "Err" (PVar "e"))) (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "toHostText") (EVar "e"))))
(DTypeSig false "begunCancelled" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyTuple (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "String") (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "begunCancelled" ((PVar "lis") (PVar "port")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "near")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EMethodRef "deferMap") (EApp (EVar "orPanic") (ELit (LString "accept")))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "far")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "A.sendAll") (EVar "near")) (EApp (EVar "encodeUtf8") (ELit (LString "ping"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.recv") (EVar "far")) (ELit (LInt 8))))) (ELam ((PVar "received")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.send") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "lost")))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.sendAll") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "lost")))))) (ELam ((PVar "sentAll")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "accepted")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "A.recvWithin") (EApp (EVar "millis") (ELit (LInt 5000)))) (EVar "far")) (ELit (LInt 8)))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "A.sendAll") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "after"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "A.recvWithin") (EApp (EVar "millis") (ELit (LInt 5000)))) (EVar "near")) (ELit (LInt 16)))) (ELam ((PVar "heard")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5000)))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "waiting")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "near"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "far"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "second"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EListLit (EApp (EVar "isSome") (EVar "received")) (EApp (EVar "isSome") (EVar "sent")) (EApp (EVar "isSome") (EVar "sentAll")) (EApp (EVar "isSome") (EVar "accepted"))) (EApp (EVar "text") (EVar "got")) (EApp (EVar "text") (EVar "heard")) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "isOk")) (EVar "waiting")) (EApp (EVar "Some") (EVar "True"))))))))))))))))))))))))))))))))))))))
(DTest false "a socket operation begun by a cancelled task does not start: nothing is read, sent or accepted" (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EVar "False") (EVar "False") (EVar "False") (EVar "False")) (ELit (LString "ping")) (ELit (LString "after")) (EVar "True"))) (EApp (EVar "run") (EApp (EApp (EVar "begunCancelled") (EVar "lis")) (EVar "port")))))))
(DTypeSig false "payload" (TyCon "Bytes"))
(DFunDef false "payload" () (EApp (EVar "concat") (EApp (EApp (EVar "replicate") (ELit (LInt 256))) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 65536))) (ELit (LString "x")))))))
(DTypeSig false "drained" (TyFun (TyApp (TyCon "Connection") (TyAuth None)) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Int"))))
(DFunDef false "drained" ((PVar "conn")) (ELetGroup ((lgb "go" (clause ((PVar "total")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "A.recv") (EVar "conn")) (ELit (LInt 1048576)))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Ok" (PVar "bs")) ((GBool (EApp (EVar "not") (EApp (EVar "bytesEmpty") (EVar "bs"))))) (EApp (EVar "go") (EBinOp "+" (EVar "total") (EApp (EVar "B.length") (EVar "bs"))))) (arm PWild () (EApp (EMethodRef "deferPure") (EVar "total"))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "sendCut" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "sendCut" ((PVar "lis") (PVar "port")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "near")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EMethodRef "deferMap") (EApp (EVar "orPanic") (ELit (LString "accept")))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "far")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawnTask") (EApp (EVar "drained") (EVar "far")))) (ELam ((PVar "reader")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 40)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "A.sendAll") (EVar "near")) (EVar "payload")))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "near"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "reader"))) (ELam ((PVar "arrived")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "far"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EApp (EVar "isNone") (EVar "sent")) (EBinOp "<" (EVar "arrived") (EApp (EVar "B.length") (EVar "payload"))))))))))))))))))))))))))
(DTest false "sendAll sends no further chunk once its task is cancelled, though the socket takes every chunk at once" (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True"))) (EApp (EVar "run") (EApp (EApp (EVar "sendCut") (EVar "lis")) (EVar "port")))))))
(DTest false "a serve loop cancelled while a handler waits closes that handler's connection" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "lis") (EApp (EApp (EDictApp "resultOrPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0)))))) (DoLet false false (PVar "port") (EApp (EApp (EDictApp "resultOrPanic") (ELit (LString "listenPort"))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EVar "listenPort") (EVar "lis"))))) (DoLet false false (PVar "served") (EApp (EVar "run") (EApp (EApp (EApp (EVar "serveThenCancel") (EVar "lis")) (EVar "port")) (EVar "seen")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "the server was cancelled")) (ELit (LString "closed by the server")))) (ETuple (EVar "served") (EUnOp "!" (EVar "seen")))))))
