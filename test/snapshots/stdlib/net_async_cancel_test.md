# META
source_lines=557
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
  finally,
  liftIO,
  newEvent,
  run,
  setEventInPlace,
  sleep,
  timeout,
  until,
  waitEvent,
  yield,
}
import async.cancel_token.{CancelToken}
import async.deadline.{Deadline}
import async.scope.{Scope, scope}
import bytes.{Bytes, concat, decodeUtf8Lossy, encodeUtf8, isEmpty as bytesEmpty}
import bytes as B
import list.{replicate, reverse}
import string.{repeat}
import io_error.{IoError, Kind(..), toHostText}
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
serveThenCancel lis port seen = scope (owner => defer
  held <- liftIO (_ => newEvent ())
  stop <- liftIO (_ => newEvent ())
  Scope.spawn owner (client port seen)
  Scope.spawn owner (stopOnceHeld held stop)
  served <- until (waitEvent stop) (A.serve lis (holdOpen held))
  _ <- A.closeListener lis
  deferPure (if isNone served then
    "the server was cancelled"
  else
    "the server ended"))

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
-- its socket has room, a second connection waits at the listener, and the
-- listener takes a dial.  What follows shows that none began: the bytes are
-- still there, nothing but "after" reaches `near`, the connection is still to
-- be accepted, and no other came.
begunCancelled : Listener * ->
  Int ->
  Async <Clock, Net> (List Bool, String, String, Bool, Bool)
begunCancelled lis port = defer
  near <- liftIO (_ => orPanic "connect" (connect "127.0.0.1" port))
  far <- deferMap (orPanic "accept") (A.accept lis)
  _ <- A.sendAll near (encodeUtf8 "ping")
  second <- liftIO (_ => orPanic "connect" (connect "127.0.0.1" port))
  received <- cancelledBefore (A.recv far 8)
  sent <- cancelledBefore (A.send far (encodeUtf8 "lost"))
  sentAll <- cancelledBefore (A.sendAll far (encodeUtf8 "lost"))
  sentNothing <- cancelledBefore (A.sendAll far (encodeUtf8 ""))
  accepted <- cancelledBefore (A.accept lis)
  receivedUntil <- cancelledBefore
    (A.recvUntil Deadline.never CancelToken.never far 8)
  sentUntil <- cancelledBefore
    (A.sendAllUntil Deadline.never CancelToken.never far (encodeUtf8 "lost"))
  sentNothingUntil <- cancelledBefore
    (A.sendAllUntil Deadline.never CancelToken.never far (encodeUtf8 ""))
  dialled <- cancelledBefore (A.connect "127.0.0.1" port)
  dialledUntil <- cancelledBefore
    (A.connectUntil Deadline.never CancelToken.never "127.0.0.1" port)
  got <- A.recvWithin (millis 5000) far 8
  _ <- A.sendAll far (encodeUtf8 "after")
  heard <- A.recvWithin (millis 5000) near 16
  waiting <- timeout (millis 5000) (A.accept lis)
  other <- timeout (millis 200) (A.accept lis)
  _ <- A.close near
  _ <- A.close far
  _ <- A.close second
  _ <- A.closeListener lis
  deferPure (
    [
      isSome received,
      isSome sent,
      isSome sentAll,
      isSome accepted,
      isSome receivedUntil,
      isSome sentUntil,
      isSome dialled,
      isSome dialledUntil,
      isSome sentNothing,
      isSome sentNothingUntil,
    ],
    text got,
    text heard,
    map isOk waiting == Some True,
    isNone other,
  )

test "a socket operation begun by a cancelled task does not start: nothing is read, sent, accepted or dialled" =
  let lis = orPanic "listen" (listen "127.0.0.1" 0)
  let port = orPanic "listenPort" (listenPort lis)
  expectEqual
    (
      [False, False, False, False, False, False, False, False, False, False],
      "ping",
      "after",
      True,
      True,
    )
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
sendCut lis port = scope (owner => defer
  near <- liftIO (_ => orPanic "connect" (connect "127.0.0.1" port))
  far <- deferMap (orPanic "accept") (A.accept lis)
  reader <- Scope.spawnTask owner (drained far)
  stop <- liftIO (_ => newEvent ())
  Scope.spawn
    owner
    (deferThen (idle 40) (_ => liftIO (_ => setEventInPlace stop)))
  sent <- until (waitEvent stop) (A.sendAll near payload)
  _ <- A.close near
  arrived <- await reader
  _ <- A.close far
  _ <- A.closeListener lis
  deferPure (isNone sent, arrived < B.length payload))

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

-- A handler that says it has its connection, waits to be let go, and says
-- that it finished.
holdUntil : Event ->
  Event ->
  Ref (List String) ->
  Connection * ->
  Async <Clock, Net | e> (Result IoError Unit)
holdUntil held release log _ = defer
  liftIO (_ => setEventInPlace held)
  awaitAny [waitEvent release]
  liftIO (_ => log := "the handler finished" :: !log)
  deferPure (Ok ())

-- Closes the listener of a server whose handler holds a connection, and lets
-- the handler go 50 milliseconds later: time for a server that did not wait
-- for its handler to answer first.  The order does not depend on the time
-- when the server waits.
closeWhileHeld : Listener * ->
  Int ->
  Ref String ->
  Async <Clock, Net> (List String)
closeWhileHeld lis port seen = scope (owner => defer
  log <- liftIO (_ => Ref [])
  held <- liftIO (_ => newEvent ())
  release <- liftIO (_ => newEvent ())
  Scope.spawn owner (client port seen)
  server <- Scope.spawnTask
    owner
    (deferThen (A.serve lis (holdUntil held release log)) (_ => liftIO (_ =>
      log := "the server answered" :: !log)))
  awaitAny [waitEvent held]
  _ <- A.closeListener lis
  sleep (millis 50)
  liftIO (_ => setEventInPlace release)
  await server
  deferPure (reverse !log))

test "a serve loop whose listener closes answers after the handler that is still running has finished" =
  let seen = Ref "the client did not finish"
  let lis = orPanic "listen" (listen "127.0.0.1" 0)
  let port = orPanic "listenPort" (listenPort lis)
  expectEqual
    (["the handler finished", "the server answered"], "closed by the server")
    (run (closeWhileHeld lis port seen), !seen)

-- # `serveIn`: the handlers are the caller's

-- What the loop of `serveIn` answered.
loopAnswer : Result IoError Unit -> String
loopAnswer (Err _) = "the loop answered an error"
loopAnswer (Ok _) = "the loop answered Ok"

-- `closeWhileHeld` over `serveIn`. The loop is awaited before the handler is
-- let go, so a loop that waited for its handler would leave every task
-- parked.
closeWhileHeldIn : Listener * ->
  Int ->
  Ref String ->
  Ref (List String) ->
  Async <Clock, Net> Unit
closeWhileHeldIn lis port seen log = scope (owner => defer
  held <- liftIO (_ => newEvent ())
  release <- liftIO (_ => newEvent ())
  Scope.spawn owner (client port seen)
  server <- Scope.spawnTask
    owner
    (A.serveIn owner lis (holdUntil held release log))
  awaitAny [waitEvent held]
  _ <- A.closeListener lis
  answer <- await server
  liftIO (_ => log := loopAnswer answer :: !log)
  liftIO (_ => setEventInPlace release))

test "a serveIn loop whose listener closes answers at once, and the handler still running finishes in the caller's scope" =
  let seen = Ref "the client did not finish"
  let log = Ref []
  let lis = orPanic "listen" (listen "127.0.0.1" 0)
  let port = orPanic "listenPort" (listenPort lis)
  let _ = run (closeWhileHeldIn lis port seen log)
  expectEqual
    (
      ["the loop answered an error", "the handler finished"],
      "closed by the server",
    )
    (reverse !log, !seen)

-- The loop and its handler are tasks of an inner scope, which is cancelled
-- once the loop has answered. The handler waits on an event nothing sets, so
-- it ends only by that cancellation, and the client is a task of the outer
-- scope, so it is not cancelled with them.
cancelAfterAnswer : Listener * ->
  Int ->
  Ref String ->
  Ref (List String) ->
  Async <Clock, Net> Unit
cancelAfterAnswer lis port seen log = scope (outer => defer
  held <- liftIO (_ => newEvent ())
  never <- liftIO (_ => newEvent ())
  Scope.spawn outer (client port seen)
  scope (inner => defer
    server <- Scope.spawnTask
      inner
      (A.serveIn inner lis (holdUntil held never log))
    awaitAny [waitEvent held]
    _ <- A.closeListener lis
    answer <- await server
    liftIO (_ => log := loopAnswer answer :: !log)
    Scope.cancel inner))

test "cancelling the scope a serveIn loop was given, after the loop has answered, stops the handler and closes its connection" =
  let seen = Ref "the client did not finish"
  let log = Ref []
  let lis = orPanic "listen" (listen "127.0.0.1" 0)
  let port = orPanic "listenPort" (listenPort lis)
  let _ = run (cancelAfterAnswer lis port seen log)
  expectEqual
    (["the loop answered an error"], "closed by the server")
    (reverse !log, !seen)

-- What became of a loop run under `until`.
loopCut : Option (Result IoError Unit) -> String
loopCut None = "the loop was cut"
loopCut (Some answer) = loopAnswer answer

-- The loop runs inside a region that is cut while its handler holds a
-- connection. The handler was started through `owner`, so it is no task of
-- the region: it is let go afterwards and finishes.
cutLoopOnly : Listener * ->
  Int ->
  Ref String ->
  Ref (List String) ->
  Async <Clock, Net> Unit
cutLoopOnly lis port seen log = scope (owner => defer
  held <- liftIO (_ => newEvent ())
  release <- liftIO (_ => newEvent ())
  stop <- liftIO (_ => newEvent ())
  Scope.spawn owner (client port seen)
  server <- Scope.spawnTask
    owner
    (until (waitEvent stop) (A.serveIn owner lis (holdUntil held release log)))
  awaitAny [waitEvent held]
  liftIO (_ => setEventInPlace stop)
  cut <- await server
  liftIO (_ => log := loopCut cut :: !log)
  liftIO (_ => setEventInPlace release)
  _ <- A.closeListener lis
  deferPure ())

test "cancelling the task that runs a serveIn loop stops the loop and leaves its handler running" =
  let seen = Ref "the client did not finish"
  let log = Ref []
  let lis = orPanic "listen" (listen "127.0.0.1" 0)
  let port = orPanic "listenPort" (listenPort lis)
  let _ = run (cutLoopOnly lis port seen log)
  expectEqual
    (["the loop was cut", "the handler finished"], "closed by the server")
    (reverse !log, !seen)

-- # A look made after the cancellation

-- Yields in turn for good: a task that is running, and ends at the yield its
-- cancellation finds it in.  `async_cancel_test`'s helper again, for the
-- reason `idle` is.
-- lint-disable-next-line rule-duplicate-body
spinning : Unit -> Async e Unit
spinning _ = deferThen yield (_ => spinning ())

-- A region cut after `cut` steps.  One task in it asks `op` after `n` steps
-- and logs the answer.  Another, started `m` steps in, spins and runs `fin`
-- when it is cancelled.  The closer is running and may stand ahead of the
-- asker in the queue: over the cuts and starts, `fin` falls in every turn
-- there is between the asker's test of the cancellation and its look.
askedAsClosed : Scope ->
  Async <Clock, Net> String ->
  Async <Clock, Net> Unit ->
  (Int, Int, Int) ->
  Async <Clock, Net> (List String)
askedAsClosed owner op fin (cut, n, m) = defer
  log <- liftIO (_ => Ref [])
  stop <- liftIO (_ => newEvent ())
  Scope.spawn
    owner
    (deferThen (idle cut) (_ => liftIO (_ => setEventInPlace stop)))
  _ <- until
    (waitEvent stop)
    (scope (inner => defer
      Scope.spawn inner (deferThen (idle m) (_ => finally (spinning ()) fin))
      idle n
      answer <- op
      liftIO (_ => log := answer :: !log)))
  liftIO (_ => !log)

turns : List (Int, Int, Int)
turns =
  flatMap
    (cut => flatMap (n => map (m => (cut, n, m)) [0..=5]) [0..=10])
    [0..=20]

shown : Result IoError a -> String
shown (Ok _) = "ok"
shown (Err e) = "error: " ++ toHostText e

-- An accept at a listener that nothing connects to, and that only a finalizer
-- of the cancellation closes: what the accepting task logged.
acceptClosed : (Int, Int, Int) -> <Clock, Net> List String
acceptClosed at =
  let lis = orPanic "listen" (listen "127.0.0.1" 0)
  let seen =
    run
      (scope (owner =>
        askedAsClosed
          owner
          (deferMap shown (A.accept lis))
          (deferMap (_ => ()) (A.closeListener lis))
          at))
  let _ = run (A.closeListener lis)
  seen

test "an accept cancelled with the task that closes its listener does not answer that the listener closed" =
  expectEqual [] (filter (at => not (isEmpty (acceptClosed at))) turns)

-- A receive under a token that only a finalizer of the cancellation cancels,
-- on a connection nothing is sent over.
tokenCancelled : Connection * -> (Int, Int, Int) -> <Clock, Net> List String
tokenCancelled far at =
  run
    (scope (owner => deferThen (CancelToken.new ()) (token =>
      askedAsClosed
        owner
        (deferMap text (A.recvUntil Deadline.never token far 8))
        (CancelToken.cancel token)
        at)))

test "a limited receive cancelled with the task that cancels its token does not answer that it was cancelled" =
  let lis = orPanic "listen" (listen "127.0.0.1" 0)
  let port = orPanic "listenPort" (listenPort lis)
  let near = orPanic "connect" (connect "127.0.0.1" port)
  let far = orPanic "accept" (run (A.accept lis))
  let answered = filter (at => not (isEmpty (tokenCancelled far at))) turns
  let _ = run (A.close near)
  let _ = run (A.close far)
  let _ = run (A.closeListener lis)
  expectEqual [] answered

-- A limited send on a connection with room, which only a finalizer of the
-- cancellation closes.  A send that began in time has sent; none answers
-- that the connection closed.
sendClosed : Listener * -> Int -> (Int, Int, Int) -> <Clock, Net> List String
sendClosed lis port at =
  run
    (scope (owner => defer
      near <- liftIO (_ => orPanic "connect" (connect "127.0.0.1" port))
      far <- deferMap (orPanic "accept") (A.accept lis)
      seen <- askedAsClosed
        owner
        (deferMap
          shown
          (A.sendAllUntil
            Deadline.never
            CancelToken.never
            near
            (encodeUtf8 "ping")))
        (deferMap (_ => ()) (A.close near))
        at
      _ <- A.close near
      _ <- A.close far
      deferPure seen))

test "a limited send cancelled with the task that closes its connection does not answer that the connection closed" =
  let lis = orPanic "listen" (listen "127.0.0.1" 0)
  let port = orPanic "listenPort" (listenPort lis)
  let seen = map (sendClosed lis port) turns
  let _ = run (A.closeListener lis)
  expectEqual
    ([], True, True)
    (
      filter (logged => not (isEmpty logged) && logged /= ["ok"]) seen,
      any (== ["ok"]) seen,
      any (== []) seen,
    )

-- A dial cut after `cut` steps.  One that still connected is closed here.
dialCut : Scope -> Int -> Bool -> Int -> Async <Clock, Net> Unit
dialCut owner port limited cut = defer
  stop <- liftIO (_ => newEvent ())
  Scope.spawn
    owner
    (deferThen (idle cut) (_ => liftIO (_ => setEventInPlace stop)))
  got <- until (waitEvent stop) (if limited then
    A.connectUntil Deadline.never CancelToken.never "127.0.0.1" port
  else
    A.connect "127.0.0.1" port)
  match got
    Some (Ok conn) => deferMap (_ => ()) (A.close conn)
    _ => deferPure ()

dialsCut : Scope -> Int -> Bool -> List Int -> Async <Clock, Net> Unit
dialsCut owner port limited cuts = go cuts
  where
    go [] = deferPure ()
    go (cut :: rest) = deferThen (dialCut owner port limited cut) (_ => go rest)

-- Accepts every connection that waits at `lis`: how many there were, and how
-- many of them the dialling end still holds open.  A read from one that is
-- open finds nothing and runs into its 300 milliseconds.
leftOpen : Listener * -> Async <Clock, Net> (Int, Int)
leftOpen lis = go 0 0
  where
    go came open = deferThen (timeout
      (millis 200)
      (A.accept lis)) (got => match got
      Some (Ok conn) => deferThen (A.recvWithin
        (millis 300)
        conn
        8) (heard => deferThen (A.close conn) (_ => go (came + 1) (if stillOpen
        heard then
        open + 1
      else
        open)))
      _ => deferPure (came, open))

stillOpen : Result IoError Bytes -> Bool
stillOpen (Err e) = e.kind == TimedOut
stillOpen (Ok _) = False

-- Dials cut after every number of steps up to 24, then what the listener
-- holds: the dials that got as far as a socket, and those left open.
dialsLeftOpen : Bool -> <Clock, Net> (Bool, Int)
dialsLeftOpen limited =
  let lis = orPanic "listen" (listen "127.0.0.1" 0)
  let port = orPanic "listenPort" (listenPort lis)
  let (came, open) =
    run
      (scope (owner => deferThen (dialsCut owner port limited [0..=24]) (_ =>
        leftOpen lis)))
  let _ = run (A.closeListener lis)
  (came > 0, open)

test "a dial cancelled at any step leaves no socket open" =
  expectEqual [(True, 0), (True, 0)] [dialsLeftOpen False, dialsLeftOpen True]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "await" false) (mem "awaitAny" false) (mem "finally" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "sleep" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "concat" false) (mem "decodeUtf8Lossy" false) (mem "encodeUtf8" false) (mem "isEmpty" false "bytesEmpty"))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "toHostText" false))))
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
(DFunDef false "serveThenCancel" ((PVar "lis") (PVar "port") (PVar "seen")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "client") (EVar "port")) (EVar "seen")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "stopOnceHeld") (EVar "held")) (EVar "stop")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "A.serve") (EVar "lis")) (EApp (EVar "holdOpen") (EVar "held"))))) (ELam ((PVar "served")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EVar "deferPure") (EIf (EApp (EVar "isNone") (EVar "served")) (ELit (LString "the server was cancelled")) (ELit (LString "the server ended")))))))))))))))))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EVar "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTypeSig false "orPanic" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyVar "a"))))
(DFunDef false "orPanic" ((PVar "what") (PVar "r")) (EApp (EApp (EVar "resultOrPanic") (EVar "what")) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EVar "r"))))
(DTypeSig false "text" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")) (TyCon "String")))
(DFunDef false "text" ((PCon "Ok" (PVar "bs"))) (EApp (EVar "decodeUtf8Lossy") (EVar "bs")))
(DFunDef false "text" ((PCon "Err" (PVar "e"))) (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "toHostText") (EVar "e"))))
(DTypeSig false "begunCancelled" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyTuple (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "String") (TyCon "String") (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "begunCancelled" ((PVar "lis") (PVar "port")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "near")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferMap") (EApp (EVar "orPanic") (ELit (LString "accept")))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "far")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "A.sendAll") (EVar "near")) (EApp (EVar "encodeUtf8") (ELit (LString "ping"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.recv") (EVar "far")) (ELit (LInt 8))))) (ELam ((PVar "received")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.send") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "lost")))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.sendAll") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "lost")))))) (ELam ((PVar "sentAll")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.sendAll") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "")))))) (ELam ((PVar "sentNothing")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "accepted")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "A.recvUntil") (EVar "Deadline.never")) (EVar "CancelToken.never")) (EVar "far")) (ELit (LInt 8))))) (ELam ((PVar "receivedUntil")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "A.sendAllUntil") (EVar "Deadline.never")) (EVar "CancelToken.never")) (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "lost")))))) (ELam ((PVar "sentUntil")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "A.sendAllUntil") (EVar "Deadline.never")) (EVar "CancelToken.never")) (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "")))))) (ELam ((PVar "sentNothingUntil")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.connect") (ELit (LString "127.0.0.1"))) (EVar "port")))) (ELam ((PVar "dialled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "A.connectUntil") (EVar "Deadline.never")) (EVar "CancelToken.never")) (ELit (LString "127.0.0.1"))) (EVar "port")))) (ELam ((PVar "dialledUntil")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "A.recvWithin") (EApp (EVar "millis") (ELit (LInt 5000)))) (EVar "far")) (ELit (LInt 8)))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "A.sendAll") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "after"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "A.recvWithin") (EApp (EVar "millis") (ELit (LInt 5000)))) (EVar "near")) (ELit (LInt 16)))) (ELam ((PVar "heard")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5000)))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "waiting")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 200)))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "other")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "near"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "far"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "second"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EListLit (EApp (EVar "isSome") (EVar "received")) (EApp (EVar "isSome") (EVar "sent")) (EApp (EVar "isSome") (EVar "sentAll")) (EApp (EVar "isSome") (EVar "accepted")) (EApp (EVar "isSome") (EVar "receivedUntil")) (EApp (EVar "isSome") (EVar "sentUntil")) (EApp (EVar "isSome") (EVar "dialled")) (EApp (EVar "isSome") (EVar "dialledUntil")) (EApp (EVar "isSome") (EVar "sentNothing")) (EApp (EVar "isSome") (EVar "sentNothingUntil"))) (EApp (EVar "text") (EVar "got")) (EApp (EVar "text") (EVar "heard")) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "isOk")) (EVar "waiting")) (EApp (EVar "Some") (EVar "True"))) (EApp (EVar "isNone") (EVar "other")))))))))))))))))))))))))))))))))))))))))))))))))))
(DTest false "a socket operation begun by a cancelled task does not start: nothing is read, sent, accepted or dialled" (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False")) (ELit (LString "ping")) (ELit (LString "after")) (EVar "True") (EVar "True"))) (EApp (EVar "run") (EApp (EApp (EVar "begunCancelled") (EVar "lis")) (EVar "port")))))))
(DTypeSig false "payload" (TyCon "Bytes"))
(DFunDef false "payload" () (EApp (EVar "concat") (EApp (EApp (EVar "replicate") (ELit (LInt 256))) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 65536))) (ELit (LString "x")))))))
(DTypeSig false "drained" (TyFun (TyApp (TyCon "Connection") (TyAuth None)) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Int"))))
(DFunDef false "drained" ((PVar "conn")) (ELetGroup ((lgb "go" (clause ((PVar "total")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "A.recv") (EVar "conn")) (ELit (LInt 1048576)))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Ok" (PVar "bs")) ((GBool (EApp (EVar "not") (EApp (EVar "bytesEmpty") (EVar "bs"))))) (EApp (EVar "go") (EBinOp "+" (EVar "total") (EApp (EVar "B.length") (EVar "bs"))))) (arm PWild () (EApp (EVar "deferPure") (EVar "total"))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "sendCut" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "sendCut" ((PVar "lis") (PVar "port")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "near")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferMap") (EApp (EVar "orPanic") (ELit (LString "accept")))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "far")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "drained") (EVar "far")))) (ELam ((PVar "reader")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 40)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "A.sendAll") (EVar "near")) (EVar "payload")))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "near"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "reader"))) (ELam ((PVar "arrived")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "far"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EVar "deferPure") (ETuple (EApp (EVar "isNone") (EVar "sent")) (EBinOp "<" (EVar "arrived") (EApp (EVar "B.length") (EVar "payload"))))))))))))))))))))))))))))
(DTest false "sendAll sends no further chunk once its task is cancelled, though the socket takes every chunk at once" (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True"))) (EApp (EVar "run") (EApp (EApp (EVar "sendCut") (EVar "lis")) (EVar "port")))))))
(DTest false "a serve loop cancelled while a handler waits closes that handler's connection" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "lis") (EApp (EApp (EVar "resultOrPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0)))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "resultOrPanic") (ELit (LString "listenPort"))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EVar "listenPort") (EVar "lis"))))) (DoLet false false (PVar "served") (EApp (EVar "run") (EApp (EApp (EApp (EVar "serveThenCancel") (EVar "lis")) (EVar "port")) (EVar "seen")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "the server was cancelled")) (ELit (LString "closed by the server")))) (ETuple (EVar "served") (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "holdUntil" (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Connection") (TyAuth None)) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))))
(DFunDef false "holdUntil" ((PVar "held") (PVar "release") (PVar "log") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "held"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (ELit (LString "the handler finished")) (EUnOp "!" (EVar "log"))))))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "Ok") (ELit LUnit))))))))))
(DTypeSig false "closeWhileHeld" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closeWhileHeld" ((PVar "lis") (PVar "port") (PVar "seen")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EListLit))))) (ELam ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "release")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "client") (EVar "port")) (EVar "seen")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "A.serve") (EVar "lis")) (EApp (EApp (EApp (EVar "holdUntil") (EVar "held")) (EVar "release")) (EVar "log")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (ELit (LString "the server answered")) (EUnOp "!" (EVar "log")))))))))) (ELam ((PVar "server")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "held"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 50))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "server"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))))))))))))))))))))))
(DTest false "a serve loop whose listener closes answers after the handler that is still running has finished" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LString "the handler finished")) (ELit (LString "the server answered"))) (ELit (LString "closed by the server")))) (ETuple (EApp (EVar "run") (EApp (EApp (EApp (EVar "closeWhileHeld") (EVar "lis")) (EVar "port")) (EVar "seen"))) (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "loopAnswer" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")) (TyCon "String")))
(DFunDef false "loopAnswer" ((PCon "Err" PWild)) (ELit (LString "the loop answered an error")))
(DFunDef false "loopAnswer" ((PCon "Ok" PWild)) (ELit (LString "the loop answered Ok")))
(DTypeSig false "closeWhileHeldIn" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Unit")))))))
(DFunDef false "closeWhileHeldIn" ((PVar "lis") (PVar "port") (PVar "seen") (PVar "log")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "release")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "client") (EVar "port")) (EVar "seen")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EVar "A.serveIn") (EVar "owner")) (EVar "lis")) (EApp (EApp (EApp (EVar "holdUntil") (EVar "held")) (EVar "release")) (EVar "log"))))) (ELam ((PVar "server")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "held"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "server"))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EApp (EVar "loopAnswer") (EVar "answer")) (EUnOp "!" (EVar "log"))))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release")))))))))))))))))))))))
(DTest false "a serveIn loop whose listener closes answers at once, and the handler still running finishes in the caller's scope" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoLet false false PWild (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "closeWhileHeldIn") (EVar "lis")) (EVar "port")) (EVar "seen")) (EVar "log")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LString "the loop answered an error")) (ELit (LString "the handler finished"))) (ELit (LString "closed by the server")))) (ETuple (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "cancelAfterAnswer" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Unit")))))))
(DFunDef false "cancelAfterAnswer" ((PVar "lis") (PVar "port") (PVar "seen") (PVar "log")) (EApp (EVar "scope") (ELam ((PVar "outer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "outer")) (EApp (EApp (EVar "client") (EVar "port")) (EVar "seen")))) (ELam (PWild) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "inner")) (EApp (EApp (EApp (EVar "A.serveIn") (EVar "inner")) (EVar "lis")) (EApp (EApp (EApp (EVar "holdUntil") (EVar "held")) (EVar "never")) (EVar "log"))))) (ELam ((PVar "server")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "held"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "server"))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EApp (EVar "loopAnswer") (EVar "answer")) (EUnOp "!" (EVar "log"))))))) (ELam (PWild) (EApp (EVar "Scope.cancel") (EVar "inner")))))))))))))))))))))))
(DTest false "cancelling the scope a serveIn loop was given, after the loop has answered, stops the handler and closes its connection" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoLet false false PWild (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "cancelAfterAnswer") (EVar "lis")) (EVar "port")) (EVar "seen")) (EVar "log")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LString "the loop answered an error"))) (ELit (LString "closed by the server")))) (ETuple (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "loopCut" (TyFun (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))) (TyCon "String")))
(DFunDef false "loopCut" ((PCon "None")) (ELit (LString "the loop was cut")))
(DFunDef false "loopCut" ((PCon "Some" (PVar "answer"))) (EApp (EVar "loopAnswer") (EVar "answer")))
(DTypeSig false "cutLoopOnly" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Unit")))))))
(DFunDef false "cutLoopOnly" ((PVar "lis") (PVar "port") (PVar "seen") (PVar "log")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "release")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "client") (EVar "port")) (EVar "seen")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "A.serveIn") (EVar "owner")) (EVar "lis")) (EApp (EApp (EApp (EVar "holdUntil") (EVar "held")) (EVar "release")) (EVar "log")))))) (ELam ((PVar "server")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "held"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "server"))) (ELam ((PVar "cut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EApp (EVar "loopCut") (EVar "cut")) (EUnOp "!" (EVar "log"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))))))))))))))))))))))))
(DTest false "cancelling the task that runs a serveIn loop stops the loop and leaves its handler running" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoLet false false PWild (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "cutLoopOnly") (EVar "lis")) (EVar "port")) (EVar "seen")) (EVar "log")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LString "the loop was cut")) (ELit (LString "the handler finished"))) (ELit (LString "closed by the server")))) (ETuple (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "spinning" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "spinning" (PWild) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spinning") (ELit LUnit)))))
(DTypeSig false "askedAsClosed" (TyFun (TyCon "Scope") (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Unit")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "askedAsClosed" ((PVar "owner") (PVar "op") (PVar "fin") (PTuple (PVar "cut") (PVar "n") (PVar "m"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EListLit))))) (ELam ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "m"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "spinning") (ELit LUnit))) (EVar "fin")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "op")) (ELam ((PVar "answer")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "answer") (EUnOp "!" (EVar "log")))))))))))))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EUnOp "!" (EVar "log")))))))))))))
(DTypeSig false "turns" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "turns" () (EApp (EApp (EVar "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EVar "cut") (EVar "n") (EVar "m")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 20)) true)))
(DTypeSig false "shown" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyCon "String")))
(DFunDef false "shown" ((PCon "Ok" PWild)) (ELit (LString "ok")))
(DFunDef false "shown" ((PCon "Err" (PVar "e"))) (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "toHostText") (EVar "e"))))
(DTypeSig false "acceptClosed" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyEffect ("Clock" "Net") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "acceptClosed" ((PVar "at")) (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EApp (EVar "askedAsClosed") (EVar "owner")) (EApp (EApp (EVar "deferMap") (EVar "shown")) (EApp (EVar "A.accept") (EVar "lis")))) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "A.closeListener") (EVar "lis")))) (EVar "at")))))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "A.closeListener") (EVar "lis")))) (DoExpr (EVar "seen"))))
(DTest false "an accept cancelled with the task that closes its listener does not answer that the listener closed" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "filter") (ELam ((PVar "at")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EVar "acceptClosed") (EVar "at")))))) (EVar "turns"))))
(DTypeSig false "tokenCancelled" (TyFun (TyApp (TyCon "Connection") (TyAuth None)) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyEffect ("Clock" "Net") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "tokenCancelled" ((PVar "far") (PVar "at")) (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EApp (EApp (EVar "askedAsClosed") (EVar "owner")) (EApp (EApp (EVar "deferMap") (EVar "text")) (EApp (EApp (EApp (EApp (EVar "A.recvUntil") (EVar "Deadline.never")) (EVar "token")) (EVar "far")) (ELit (LInt 8))))) (EApp (EVar "CancelToken.cancel") (EVar "token"))) (EVar "at"))))))))
(DTest false "a limited receive cancelled with the task that cancels its token does not answer that it was cancelled" (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoLet false false (PVar "near") (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))) (DoLet false false (PVar "far") (EApp (EApp (EVar "orPanic") (ELit (LString "accept"))) (EApp (EVar "run") (EApp (EVar "A.accept") (EVar "lis"))))) (DoLet false false (PVar "answered") (EApp (EApp (EVar "filter") (ELam ((PVar "at")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "tokenCancelled") (EVar "far")) (EVar "at")))))) (EVar "turns"))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "A.close") (EVar "near")))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "A.close") (EVar "far")))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "A.closeListener") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "answered")))))
(DTypeSig false "sendClosed" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyEffect ("Clock" "Net") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "sendClosed" ((PVar "lis") (PVar "port") (PVar "at")) (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "near")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "deferMap") (EApp (EVar "orPanic") (ELit (LString "accept")))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "far")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "askedAsClosed") (EVar "owner")) (EApp (EApp (EVar "deferMap") (EVar "shown")) (EApp (EApp (EApp (EApp (EVar "A.sendAllUntil") (EVar "Deadline.never")) (EVar "CancelToken.never")) (EVar "near")) (EApp (EVar "encodeUtf8") (ELit (LString "ping")))))) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "A.close") (EVar "near")))) (EVar "at"))) (ELam ((PVar "seen")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "near"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "far"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "seen"))))))))))))))))
(DTest false "a limited send cancelled with the task that closes its connection does not answer that the connection closed" (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoLet false false (PVar "seen") (EApp (EApp (EVar "map") (EApp (EApp (EVar "sendClosed") (EVar "lis")) (EVar "port"))) (EVar "turns"))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "A.closeListener") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "True") (EVar "True"))) (ETuple (EApp (EApp (EVar "filter") (ELam ((PVar "logged")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "logged"))) (EBinOp "/=" (EVar "logged") (EListLit (ELit (LString "ok"))))))) (EVar "seen")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EListLit (ELit (LString "ok")))))) (EVar "seen")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EListLit)))) (EVar "seen")))))))
(DTypeSig false "dialCut" (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Unit")))))))
(DFunDef false "dialCut" ((PVar "owner") (PVar "port") (PVar "limited") (PVar "cut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EIf (EVar "limited") (EApp (EApp (EApp (EApp (EVar "A.connectUntil") (EVar "Deadline.never")) (EVar "CancelToken.never")) (ELit (LString "127.0.0.1"))) (EVar "port")) (EApp (EApp (EVar "A.connect") (ELit (LString "127.0.0.1"))) (EVar "port"))))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Some" (PCon "Ok" (PVar "conn"))) () (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "A.close") (EVar "conn")))) (arm PWild () (EApp (EVar "deferPure") (ELit LUnit)))))))))))
(DTypeSig false "dialsCut" (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Unit")))))))
(DFunDef false "dialsCut" ((PVar "owner") (PVar "port") (PVar "limited") (PVar "cuts")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "deferPure") (ELit LUnit))) (clause ((PCons (PVar "cut") (PVar "rest"))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "dialCut") (EVar "owner")) (EVar "port")) (EVar "limited")) (EVar "cut"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "cuts"))))
(DTypeSig false "leftOpen" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "leftOpen" ((PVar "lis")) (ELetGroup ((lgb "go" (clause ((PVar "came") (PVar "open")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 200)))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Some" (PCon "Ok" (PVar "conn"))) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "A.recvWithin") (EApp (EVar "millis") (ELit (LInt 300)))) (EVar "conn")) (ELit (LInt 8)))) (ELam ((PVar "heard")) (EApp (EApp (EVar "deferThen") (EApp (EVar "A.close") (EVar "conn"))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "came") (ELit (LInt 1)))) (EIf (EApp (EVar "stillOpen") (EVar "heard")) (EBinOp "+" (EVar "open") (ELit (LInt 1))) (EVar "open")))))))) (arm PWild () (EApp (EVar "deferPure") (ETuple (EVar "came") (EVar "open")))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "stillOpen" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")) (TyCon "Bool")))
(DFunDef false "stillOpen" ((PCon "Err" (PVar "e"))) (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "TimedOut")))
(DFunDef false "stillOpen" ((PCon "Ok" PWild)) (EVar "False"))
(DTypeSig false "dialsLeftOpen" (TyFun (TyCon "Bool") (TyEffect ("Clock" "Net") None (TyTuple (TyCon "Bool") (TyCon "Int")))))
(DFunDef false "dialsLeftOpen" ((PVar "limited")) (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoLet false false (PTuple (PVar "came") (PVar "open")) (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "dialsCut") (EVar "owner")) (EVar "port")) (EVar "limited")) (ERangeList (ELit (LInt 0)) (ELit (LInt 24)) true))) (ELam (PWild) (EApp (EVar "leftOpen") (EVar "lis")))))))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "A.closeListener") (EVar "lis")))) (DoExpr (ETuple (EBinOp ">" (EVar "came") (ELit (LInt 0))) (EVar "open")))))
(DTest false "a dial cancelled at any step leaves no socket open" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "True") (ELit (LInt 0))) (ETuple (EVar "True") (ELit (LInt 0))))) (EListLit (EApp (EVar "dialsLeftOpen") (EVar "False")) (EApp (EVar "dialsLeftOpen") (EVar "True")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "await" false) (mem "awaitAny" false) (mem "finally" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "sleep" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "concat" false) (mem "decodeUtf8Lossy" false) (mem "encodeUtf8" false) (mem "isEmpty" false "bytesEmpty"))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "toHostText" false))))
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
(DFunDef false "serveThenCancel" ((PVar "lis") (PVar "port") (PVar "seen")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "client") (EVar "port")) (EVar "seen")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "stopOnceHeld") (EVar "held")) (EVar "stop")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "A.serve") (EVar "lis")) (EApp (EVar "holdOpen") (EVar "held"))))) (ELam ((PVar "served")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EIf (EApp (EVar "isNone") (EVar "served")) (ELit (LString "the server was cancelled")) (ELit (LString "the server ended")))))))))))))))))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EMethodRef "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTypeSig false "orPanic" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyVar "a"))))
(DFunDef false "orPanic" ((PVar "what") (PVar "r")) (EApp (EApp (EDictApp "resultOrPanic") (EVar "what")) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EVar "r"))))
(DTypeSig false "text" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")) (TyCon "String")))
(DFunDef false "text" ((PCon "Ok" (PVar "bs"))) (EApp (EVar "decodeUtf8Lossy") (EVar "bs")))
(DFunDef false "text" ((PCon "Err" (PVar "e"))) (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "toHostText") (EVar "e"))))
(DTypeSig false "begunCancelled" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyTuple (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "String") (TyCon "String") (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "begunCancelled" ((PVar "lis") (PVar "port")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "near")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EMethodRef "deferMap") (EApp (EVar "orPanic") (ELit (LString "accept")))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "far")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "A.sendAll") (EVar "near")) (EApp (EVar "encodeUtf8") (ELit (LString "ping"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.recv") (EVar "far")) (ELit (LInt 8))))) (ELam ((PVar "received")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.send") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "lost")))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.sendAll") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "lost")))))) (ELam ((PVar "sentAll")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.sendAll") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "")))))) (ELam ((PVar "sentNothing")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "accepted")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "A.recvUntil") (EVar "Deadline.never")) (EVar "CancelToken.never")) (EVar "far")) (ELit (LInt 8))))) (ELam ((PVar "receivedUntil")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "A.sendAllUntil") (EVar "Deadline.never")) (EVar "CancelToken.never")) (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "lost")))))) (ELam ((PVar "sentUntil")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "A.sendAllUntil") (EVar "Deadline.never")) (EVar "CancelToken.never")) (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "")))))) (ELam ((PVar "sentNothingUntil")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EVar "A.connect") (ELit (LString "127.0.0.1"))) (EVar "port")))) (ELam ((PVar "dialled")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "A.connectUntil") (EVar "Deadline.never")) (EVar "CancelToken.never")) (ELit (LString "127.0.0.1"))) (EVar "port")))) (ELam ((PVar "dialledUntil")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "A.recvWithin") (EApp (EVar "millis") (ELit (LInt 5000)))) (EVar "far")) (ELit (LInt 8)))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "A.sendAll") (EVar "far")) (EApp (EVar "encodeUtf8") (ELit (LString "after"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "A.recvWithin") (EApp (EVar "millis") (ELit (LInt 5000)))) (EVar "near")) (ELit (LInt 16)))) (ELam ((PVar "heard")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5000)))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "waiting")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 200)))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "other")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "near"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "far"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "second"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EListLit (EApp (EVar "isSome") (EVar "received")) (EApp (EVar "isSome") (EVar "sent")) (EApp (EVar "isSome") (EVar "sentAll")) (EApp (EVar "isSome") (EVar "accepted")) (EApp (EVar "isSome") (EVar "receivedUntil")) (EApp (EVar "isSome") (EVar "sentUntil")) (EApp (EVar "isSome") (EVar "dialled")) (EApp (EVar "isSome") (EVar "dialledUntil")) (EApp (EVar "isSome") (EVar "sentNothing")) (EApp (EVar "isSome") (EVar "sentNothingUntil"))) (EApp (EVar "text") (EVar "got")) (EApp (EVar "text") (EVar "heard")) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "isOk")) (EVar "waiting")) (EApp (EVar "Some") (EVar "True"))) (EApp (EVar "isNone") (EVar "other")))))))))))))))))))))))))))))))))))))))))))))))))))
(DTest false "a socket operation begun by a cancelled task does not start: nothing is read, sent, accepted or dialled" (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False") (EVar "False")) (ELit (LString "ping")) (ELit (LString "after")) (EVar "True") (EVar "True"))) (EApp (EVar "run") (EApp (EApp (EVar "begunCancelled") (EVar "lis")) (EVar "port")))))))
(DTypeSig false "payload" (TyCon "Bytes"))
(DFunDef false "payload" () (EApp (EVar "concat") (EApp (EApp (EVar "replicate") (ELit (LInt 256))) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 65536))) (ELit (LString "x")))))))
(DTypeSig false "drained" (TyFun (TyApp (TyCon "Connection") (TyAuth None)) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Int"))))
(DFunDef false "drained" ((PVar "conn")) (ELetGroup ((lgb "go" (clause ((PVar "total")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "A.recv") (EVar "conn")) (ELit (LInt 1048576)))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Ok" (PVar "bs")) ((GBool (EApp (EVar "not") (EApp (EVar "bytesEmpty") (EVar "bs"))))) (EApp (EVar "go") (EBinOp "+" (EVar "total") (EApp (EVar "B.length") (EVar "bs"))))) (arm PWild () (EApp (EMethodRef "deferPure") (EVar "total"))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "sendCut" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "sendCut" ((PVar "lis") (PVar "port")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "near")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EMethodRef "deferMap") (EApp (EVar "orPanic") (ELit (LString "accept")))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "far")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EVar "drained") (EVar "far")))) (ELam ((PVar "reader")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 40)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "A.sendAll") (EVar "near")) (EVar "payload")))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "near"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "reader"))) (ELam ((PVar "arrived")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "far"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ETuple (EApp (EVar "isNone") (EVar "sent")) (EBinOp "<" (EVar "arrived") (EApp (EVar "B.length") (EVar "payload"))))))))))))))))))))))))))))
(DTest false "sendAll sends no further chunk once its task is cancelled, though the socket takes every chunk at once" (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True"))) (EApp (EVar "run") (EApp (EApp (EVar "sendCut") (EVar "lis")) (EVar "port")))))))
(DTest false "a serve loop cancelled while a handler waits closes that handler's connection" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "lis") (EApp (EApp (EDictApp "resultOrPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0)))))) (DoLet false false (PVar "port") (EApp (EApp (EDictApp "resultOrPanic") (ELit (LString "listenPort"))) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EVar "listenPort") (EVar "lis"))))) (DoLet false false (PVar "served") (EApp (EVar "run") (EApp (EApp (EApp (EVar "serveThenCancel") (EVar "lis")) (EVar "port")) (EVar "seen")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "the server was cancelled")) (ELit (LString "closed by the server")))) (ETuple (EVar "served") (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "holdUntil" (TyFun (TyCon "Event") (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "Connection") (TyAuth None)) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))))
(DFunDef false "holdUntil" ((PVar "held") (PVar "release") (PVar "log") PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "held"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (ELit (LString "the handler finished")) (EUnOp "!" (EVar "log"))))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (ELit LUnit))))))))))
(DTypeSig false "closeWhileHeld" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "String")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closeWhileHeld" ((PVar "lis") (PVar "port") (PVar "seen")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EListLit))))) (ELam ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "release")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "client") (EVar "port")) (EVar "seen")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "A.serve") (EVar "lis")) (EApp (EApp (EApp (EVar "holdUntil") (EVar "held")) (EVar "release")) (EVar "log")))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (ELit (LString "the server answered")) (EUnOp "!" (EVar "log")))))))))) (ELam ((PVar "server")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "held"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 50))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "server"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "reverse") (EUnOp "!" (EVar "log")))))))))))))))))))))))))))
(DTest false "a serve loop whose listener closes answers after the handler that is still running has finished" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LString "the handler finished")) (ELit (LString "the server answered"))) (ELit (LString "closed by the server")))) (ETuple (EApp (EVar "run") (EApp (EApp (EApp (EVar "closeWhileHeld") (EVar "lis")) (EVar "port")) (EVar "seen"))) (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "loopAnswer" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")) (TyCon "String")))
(DFunDef false "loopAnswer" ((PCon "Err" PWild)) (ELit (LString "the loop answered an error")))
(DFunDef false "loopAnswer" ((PCon "Ok" PWild)) (ELit (LString "the loop answered Ok")))
(DTypeSig false "closeWhileHeldIn" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Unit")))))))
(DFunDef false "closeWhileHeldIn" ((PVar "lis") (PVar "port") (PVar "seen") (PVar "log")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "release")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "client") (EVar "port")) (EVar "seen")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EVar "A.serveIn") (EVar "owner")) (EVar "lis")) (EApp (EApp (EApp (EVar "holdUntil") (EVar "held")) (EVar "release")) (EVar "log"))))) (ELam ((PVar "server")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "held"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "server"))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EApp (EVar "loopAnswer") (EVar "answer")) (EUnOp "!" (EVar "log"))))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release")))))))))))))))))))))))
(DTest false "a serveIn loop whose listener closes answers at once, and the handler still running finishes in the caller's scope" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoLet false false PWild (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "closeWhileHeldIn") (EVar "lis")) (EVar "port")) (EVar "seen")) (EVar "log")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LString "the loop answered an error")) (ELit (LString "the handler finished"))) (ELit (LString "closed by the server")))) (ETuple (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "cancelAfterAnswer" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Unit")))))))
(DFunDef false "cancelAfterAnswer" ((PVar "lis") (PVar "port") (PVar "seen") (PVar "log")) (EApp (EVar "scope") (ELam ((PVar "outer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "outer")) (EApp (EApp (EVar "client") (EVar "port")) (EVar "seen")))) (ELam (PWild) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "inner")) (EApp (EApp (EApp (EVar "A.serveIn") (EVar "inner")) (EVar "lis")) (EApp (EApp (EApp (EVar "holdUntil") (EVar "held")) (EVar "never")) (EVar "log"))))) (ELam ((PVar "server")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "held"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "server"))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EApp (EVar "loopAnswer") (EVar "answer")) (EUnOp "!" (EVar "log"))))))) (ELam (PWild) (EApp (EVar "Scope.cancel") (EVar "inner")))))))))))))))))))))))
(DTest false "cancelling the scope a serveIn loop was given, after the loop has answered, stops the handler and closes its connection" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoLet false false PWild (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "cancelAfterAnswer") (EVar "lis")) (EVar "port")) (EVar "seen")) (EVar "log")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LString "the loop answered an error"))) (ELit (LString "closed by the server")))) (ETuple (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "loopCut" (TyFun (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))) (TyCon "String")))
(DFunDef false "loopCut" ((PCon "None")) (ELit (LString "the loop was cut")))
(DFunDef false "loopCut" ((PCon "Some" (PVar "answer"))) (EApp (EVar "loopAnswer") (EVar "answer")))
(DTypeSig false "cutLoopOnly" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Unit")))))))
(DFunDef false "cutLoopOnly" ((PVar "lis") (PVar "port") (PVar "seen") (PVar "log")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "release")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "client") (EVar "port")) (EVar "seen")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EVar "A.serveIn") (EVar "owner")) (EVar "lis")) (EApp (EApp (EApp (EVar "holdUntil") (EVar "held")) (EVar "release")) (EVar "log")))))) (ELam ((PVar "server")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "held"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "await") (EVar "server"))) (ELam ((PVar "cut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EApp (EVar "loopCut") (EVar "cut")) (EUnOp "!" (EVar "log"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "release"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.closeListener") (EVar "lis"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))))))))))))))))))))))
(DTest false "cancelling the task that runs a serveIn loop stops the loop and leaves its handler running" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "the client did not finish")))) (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoLet false false PWild (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "cutLoopOnly") (EVar "lis")) (EVar "port")) (EVar "seen")) (EVar "log")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LString "the loop was cut")) (ELit (LString "the handler finished"))) (ELit (LString "closed by the server")))) (ETuple (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "spinning" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "spinning" (PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spinning") (ELit LUnit)))))
(DTypeSig false "askedAsClosed" (TyFun (TyCon "Scope") (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Unit")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "askedAsClosed" ((PVar "owner") (PVar "op") (PVar "fin") (PTuple (PVar "cut") (PVar "n") (PVar "m"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EListLit))))) (ELam ((PVar "log")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "m"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "spinning") (ELit LUnit))) (EVar "fin")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (EVar "n"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "op")) (ELam ((PVar "answer")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "answer") (EUnOp "!" (EVar "log")))))))))))))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EUnOp "!" (EVar "log")))))))))))))
(DTypeSig false "turns" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "turns" () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EVar "cut") (EVar "n") (EVar "m")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 20)) true)))
(DTypeSig false "shown" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyCon "String")))
(DFunDef false "shown" ((PCon "Ok" PWild)) (ELit (LString "ok")))
(DFunDef false "shown" ((PCon "Err" (PVar "e"))) (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "toHostText") (EVar "e"))))
(DTypeSig false "acceptClosed" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyEffect ("Clock" "Net") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "acceptClosed" ((PVar "at")) (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EApp (EVar "askedAsClosed") (EVar "owner")) (EApp (EApp (EMethodRef "deferMap") (EVar "shown")) (EApp (EVar "A.accept") (EVar "lis")))) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "A.closeListener") (EVar "lis")))) (EVar "at")))))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "A.closeListener") (EVar "lis")))) (DoExpr (EVar "seen"))))
(DTest false "an accept cancelled with the task that closes its listener does not answer that the listener closed" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "at")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EVar "acceptClosed") (EVar "at")))))) (EVar "turns"))))
(DTypeSig false "tokenCancelled" (TyFun (TyApp (TyCon "Connection") (TyAuth None)) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyEffect ("Clock" "Net") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "tokenCancelled" ((PVar "far") (PVar "at")) (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EApp (EApp (EVar "askedAsClosed") (EVar "owner")) (EApp (EApp (EMethodRef "deferMap") (EVar "text")) (EApp (EApp (EApp (EApp (EVar "A.recvUntil") (EVar "Deadline.never")) (EVar "token")) (EVar "far")) (ELit (LInt 8))))) (EApp (EVar "CancelToken.cancel") (EVar "token"))) (EVar "at"))))))))
(DTest false "a limited receive cancelled with the task that cancels its token does not answer that it was cancelled" (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoLet false false (PVar "near") (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))) (DoLet false false (PVar "far") (EApp (EApp (EVar "orPanic") (ELit (LString "accept"))) (EApp (EVar "run") (EApp (EVar "A.accept") (EVar "lis"))))) (DoLet false false (PVar "answered") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "at")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "tokenCancelled") (EVar "far")) (EVar "at")))))) (EVar "turns"))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "A.close") (EVar "near")))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "A.close") (EVar "far")))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "A.closeListener") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "answered")))))
(DTypeSig false "sendClosed" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyEffect ("Clock" "Net") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "sendClosed" ((PVar "lis") (PVar "port") (PVar "at")) (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "orPanic") (ELit (LString "connect"))) (EApp (EApp (EVar "connect") (ELit (LString "127.0.0.1"))) (EVar "port")))))) (ELam ((PVar "near")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EMethodRef "deferMap") (EApp (EVar "orPanic") (ELit (LString "accept")))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "far")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "askedAsClosed") (EVar "owner")) (EApp (EApp (EMethodRef "deferMap") (EVar "shown")) (EApp (EApp (EApp (EApp (EVar "A.sendAllUntil") (EVar "Deadline.never")) (EVar "CancelToken.never")) (EVar "near")) (EApp (EVar "encodeUtf8") (ELit (LString "ping")))))) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "A.close") (EVar "near")))) (EVar "at"))) (ELam ((PVar "seen")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "near"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "A.close") (EVar "far"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "seen"))))))))))))))))
(DTest false "a limited send cancelled with the task that closes its connection does not answer that the connection closed" (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoLet false false (PVar "seen") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "sendClosed") (EVar "lis")) (EVar "port"))) (EVar "turns"))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "A.closeListener") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "True") (EVar "True"))) (ETuple (EApp (EApp (EMethodRef "filter") (ELam ((PVar "logged")) (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "logged"))) (EBinOp "/=" (EVar "logged") (EListLit (ELit (LString "ok"))))))) (EVar "seen")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EListLit (ELit (LString "ok")))))) (EVar "seen")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EListLit)))) (EVar "seen")))))))
(DTypeSig false "dialCut" (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Unit")))))))
(DFunDef false "dialCut" ((PVar "owner") (PVar "port") (PVar "limited") (PVar "cut")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EIf (EVar "limited") (EApp (EApp (EApp (EApp (EVar "A.connectUntil") (EVar "Deadline.never")) (EVar "CancelToken.never")) (ELit (LString "127.0.0.1"))) (EVar "port")) (EApp (EApp (EVar "A.connect") (ELit (LString "127.0.0.1"))) (EVar "port"))))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Some" (PCon "Ok" (PVar "conn"))) () (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "A.close") (EVar "conn")))) (arm PWild () (EApp (EMethodRef "deferPure") (ELit LUnit)))))))))))
(DTypeSig false "dialsCut" (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyCon "Unit")))))))
(DFunDef false "dialsCut" ((PVar "owner") (PVar "port") (PVar "limited") (PVar "cuts")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EMethodRef "deferPure") (ELit LUnit))) (clause ((PCons (PVar "cut") (PVar "rest"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "dialCut") (EVar "owner")) (EVar "port")) (EVar "limited")) (EVar "cut"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "cuts"))))
(DTypeSig false "leftOpen" (TyFun (TyApp (TyCon "Listener") (TyAuth None)) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Net") None)) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "leftOpen" ((PVar "lis")) (ELetGroup ((lgb "go" (clause ((PVar "came") (PVar "open")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 200)))) (EApp (EVar "A.accept") (EVar "lis")))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Some" (PCon "Ok" (PVar "conn"))) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "A.recvWithin") (EApp (EVar "millis") (ELit (LInt 300)))) (EVar "conn")) (ELit (LInt 8)))) (ELam ((PVar "heard")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "A.close") (EVar "conn"))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "came") (ELit (LInt 1)))) (EIf (EApp (EVar "stillOpen") (EVar "heard")) (EBinOp "+" (EVar "open") (ELit (LInt 1))) (EVar "open")))))))) (arm PWild () (EApp (EMethodRef "deferPure") (ETuple (EVar "came") (EVar "open")))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "stillOpen" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")) (TyCon "Bool")))
(DFunDef false "stillOpen" ((PCon "Err" (PVar "e"))) (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "TimedOut")))
(DFunDef false "stillOpen" ((PCon "Ok" PWild)) (EVar "False"))
(DTypeSig false "dialsLeftOpen" (TyFun (TyCon "Bool") (TyEffect ("Clock" "Net") None (TyTuple (TyCon "Bool") (TyCon "Int")))))
(DFunDef false "dialsLeftOpen" ((PVar "limited")) (EBlock (DoLet false false (PVar "lis") (EApp (EApp (EVar "orPanic") (ELit (LString "listen"))) (EApp (EApp (EVar "listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))))) (DoLet false false (PVar "port") (EApp (EApp (EVar "orPanic") (ELit (LString "listenPort"))) (EApp (EVar "listenPort") (EVar "lis")))) (DoLet false false (PTuple (PVar "came") (PVar "open")) (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "dialsCut") (EVar "owner")) (EVar "port")) (EVar "limited")) (ERangeList (ELit (LInt 0)) (ELit (LInt 24)) true))) (ELam (PWild) (EApp (EVar "leftOpen") (EVar "lis")))))))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "A.closeListener") (EVar "lis")))) (DoExpr (ETuple (EBinOp ">" (EVar "came") (ELit (LInt 0))) (EVar "open")))))
(DTest false "a dial cancelled at any step leaves no socket open" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "True") (ELit (LInt 0))) (ETuple (EVar "True") (ELit (LInt 0))))) (EListLit (EApp (EVar "dialsLeftOpen") (EVar "False")) (EApp (EVar "dialsLeftOpen") (EVar "True")))))
