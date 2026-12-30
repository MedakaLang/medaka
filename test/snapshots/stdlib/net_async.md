# META
source_lines=576
stages=DESUGAR,MARK
# SOURCE
{- | TCP under the async scheduler: the `net` operations in a form that
   parks the task instead of blocking, so many connections share one
   thread.

   `connect`, `accept`, `recv`, `send`, and `sendAll` do what their `net`
   namesakes do, as `Async` tasks that park until the socket is ready.
   `connectWithin`, `recvWithin` and `sendAllWithin` give up after a
   `Duration` with an error of kind `io_error.TimedOut`. `connectUntil`,
   `recvUntil` and `sendAllUntil` take a `Deadline` and a `CancelToken`
   instead, so several operations can share one time limit and be stopped
   together. `serve` accepts
   connections in a loop, runs each one's handler as a task of its own, and
   closes the connection when the handler finishes. `serveIn` is the same
   loop with the handlers as tasks of a scope the caller holds.

   The names are the same as in `net`, so import the module qualified, as
   `import net_async as A`, and call each one through the alias. Run the
   program with `async.run`, or write a `main : Async e Unit`.

   Every operation gives `Result IoError a`, as in `net`: a failed `connect`
   names the host and port as the error's subject.

   Every operation performs `Net` at the authority of the socket it uses,
   and one that parks also performs `Clock`. Networking works only in a
   program built with `medaka build`. -}

-- net_async.mdk — the non-blocking half of `net`, over the async scheduler.
--
-- Every operation here tries its syscall, and on would-block parks the task
-- with `awaitAny` until the descriptor is ready, then retries.  Readiness is
-- level-triggered, so a retry after any wake is correct.  The socket is
-- switched to non-blocking mode by `accept` and by `connect`; a `Connection`
-- from the blocking `net.connect` is switched on first use.  A limited
-- operation parks on the descriptor together with its deadline and its
-- cancel token; the task itself decides to give up, so no task is ever dropped
-- (docs/design/ASYNC-RUNTIME-DESIGN.md §0a).
--
-- A handle is the runtime's socket at the authority its opening extern was
-- granted; this module builds none, it only passes them on, so every
-- operation is charged at the handle's own authority.  The number a wait needs
-- is read from the handle (`socketFd`), and grants nothing.

import async.{
  Async,
  Wait,
  liftIO,
  onCancel,
  sleep,
  awaitAny,
  attempt,
  checkpoint,
  waitRead,
  waitWrite,
}
import async.cancel_token.{CancelToken}
import async.deadline.{Deadline}
import async.scope.{Scope, scope}
import bytes as B
import bytes.{Bytes, adoptByteBlockUnsafe}
import io_error.{IoError, Kind(..), fromHostText, new}
import net.{Connection, Listener, joinHostPort}
import net as N
import time.duration.{Duration, millis}

-- What an operation gives up with once its deadline has passed.
timedOutError : IoError
timedOutError = new TimedOut "timed out"

-- What an operation gives up with once its token is cancelled.
cancelledError : IoError
cancelledError = new Interrupted "cancelled"

-- What bounds a limited operation: the moment it gives up, and the token that
-- stops it.
data Limit = Limit Deadline CancelToken

-- A limit of `d` from the moment the step runs, with nothing to cancel it.
within : Duration -> Async <Clock | e> Limit
within d =
  deferMap (deadline => Limit deadline CancelToken.never) (Deadline.after d)

-- The error a limited operation must stop with now, cancellation first, or
-- `None` while it may go on.  A cancelled task does not ask: its token may
-- have been cancelled by a finalizer of the cancellation that ends it.
stopped : Limit -> Async <Clock | e> (Option IoError)
stopped limit = attempt (_ => stoppedNow limit)

stoppedNow : Limit -> <Clock> Option IoError
stoppedNow (Limit deadline token) =
  if CancelToken.isCancelledNow token then
    Some cancelledError
  else if Deadline.expiredNow deadline then
    Some timedOutError
  else
    None

-- Parks until `ready` is satisfied, the deadline passes or the token is
-- cancelled.
parkLimited : Limit -> Wait <Clock | e> -> Async <Clock | e> Unit
parkLimited (Limit deadline token) ready =
  awaitAny [ready, Deadline.wait deadline, CancelToken.wait token]

-- A failed dial is about the host and port it was given.
about : String -> Result IoError a -> Result IoError a
about subject (Err e) = Err ({ e | subject = Some subject })
about _ ok = ok

{- | Connects to `host` on `port`, parking until the connection is made.

   Looking up `host` parks the task too, so a slow name server holds up no
   other task, and the addresses it resolves to are tried in turn. When the result is an `Err`, the socket has already
   been closed, so the caller has nothing to release. -}
export
connect : (host : String) ->
  Int ->
  Async <Clock, Net host | e> (Result IoError (Connection host))
connect host port =
  deferMap
    (about (joinHostPort host port))
    (deferThen (startConnect host port) (started => connectStarted started))

startConnect : (host : String) ->
  Int ->
  Async <Net host | e> (Result String (Connection host))
startConnect host port = attempt (u => netConnectStart host port)

connectStarted : Result String (Connection h) ->
  Async <Clock, Net h | e> (Result IoError (Connection h))
connectStarted (Err e) = deferPure (Err (fromHostText e))
connectStarted (Ok conn) = onCancel (connectPending conn) (closeQuietly conn)

-- Closes a socket nobody will hear the outcome for: the task that held it was
-- cancelled.
closeQuietly : Connection h -> Async <Net h | e> Unit
closeQuietly conn = deferMap (_ => ()) (close conn)

connectPending : Connection h ->
  Async <Clock, Net h | e> (Result IoError (Connection h))
connectPending conn = deferThen (attempt (u => netConnectCheck conn)) (step =>
  connectStep conn step)

-- `Ok None` is a lookup or a handshake still in flight, which is why the check is asked
-- again after every wake rather than trusted to mean readiness: a woken task
-- retries (stdlib/async.mdk's `Wait`), and an unconnected socket reports a
-- zero `SO_ERROR` exactly like a connected one.
connectStep : Connection h ->
  Result String (Option Unit) ->
  Async <Clock, Net h | e> (Result IoError (Connection h))
connectStep conn (Ok None) =
  deferThen (awaitAny [waitWrite (socketFd conn)]) (_ => connectPending conn)
connectStep conn (Ok (Some _)) = deferPure (Ok conn)
connectStep conn (Err e) = abandonConnect conn (fromHostText e)

-- | `connect` that gives up after `d`, the lookup of `host` included, with an
-- error of kind `io_error.TimedOut`.
export
connectWithin : Duration ->
  (host : String) ->
  Int ->
  Async <Clock, Net host | e> (Result IoError (Connection host))
connectWithin d host port =
  deferThen (within d) (limit => connectFrom limit host port)

{- | `connect` that gives up once `deadline` has passed or `token` is
   cancelled.

   A passed deadline gives an error of kind `io_error.TimedOut` and a
   cancelled token one of kind `io_error.Interrupted`, with cancellation
   reported first when both hold. The socket has been closed in either
   case. -}
export
connectUntil : Deadline ->
  CancelToken ->
  (host : String) ->
  Int ->
  Async <Clock, Net host | e> (Result IoError (Connection host))
connectUntil deadline token host port =
  connectFrom (Limit deadline token) host port

connectFrom : Limit ->
  (host : String) ->
  Int ->
  Async <Clock, Net host | e> (Result IoError (Connection host))
connectFrom limit host port =
  deferMap
    (about (joinHostPort host port))
    (deferThen (startConnect host port) (started =>
      connectLimitedStarted limit started))

connectLimitedStarted : Limit ->
  Result String (Connection h) ->
  Async <Clock, Net h | e> (Result IoError (Connection h))
connectLimitedStarted _ (Err e) = deferPure (Err (fromHostText e))
connectLimitedStarted limit (Ok conn) =
  onCancel (connectLimited limit conn) (closeQuietly conn)

connectLimited : Limit ->
  Connection h ->
  Async <Clock, Net h | e> (Result IoError (Connection h))
connectLimited limit conn = deferThen (attempt (u =>
  netConnectCheck conn)) (step =>
  connectLimitedStep limit conn step)

connectLimitedStep : Limit ->
  Connection h ->
  Result String (Option Unit) ->
  Async <Clock, Net h | e> (Result IoError (Connection h))
connectLimitedStep limit conn (Ok None) = deferThen (stopped
  limit) (reason => match reason
  Some err => abandonConnect conn err
  None => deferThen (parkLimited limit (waitWrite (socketFd conn))) (_ =>
    connectLimited limit conn))
connectLimitedStep _ conn (Ok (Some _)) = deferPure (Ok conn)
connectLimitedStep _ conn (Err e) = abandonConnect conn (fromHostText e)

-- The socket belongs to the wrapper until a `Connection` reaches the caller,
-- so a give-up path that left it open would leak one descriptor per failed
-- dial — a server that proxies would run out of them while every dial still
-- looked like an ordinary error.  A dial that is cancelled gives up the same
-- way, in `connectStarted`.
abandonConnect : Connection h ->
  IoError ->
  Async <Net h | e> (Result IoError (Connection h))
abandonConnect conn why = deferThen (close conn) (_ => deferPure (Err why))

{- | Accepts the next connection, parking until one arrives.

   The connection is at the listener's authority: it is reached through the
   address the listener was granted. -}
export
accept : Listener a -> Async <Clock, Net a | e> (Result IoError (Connection a))
accept lis =
  deferThen (attempt (u => tryAccept lis)) (step => acceptStep lis step)

tryAccept : Listener a -> <Net a> Result String (Option (Connection a))
tryAccept lis = do
  _ <- netSetNonblockListener lis True
  match netTryAccept lis
    Ok (Some c) => map (_ => Some c) (netSetNonblock c True)
    Ok None => Ok None
    Err e => Err e

acceptStep : Listener a ->
  Result String (Option (Connection a)) ->
  Async <Clock, Net a | e> (Result IoError (Connection a))
acceptStep lis (Ok None) =
  deferThen (awaitAny [waitRead (listenSocketFd lis)]) (_ => accept lis)
acceptStep _ (Ok (Some c)) = deferPure (Ok c)
acceptStep _ (Err e) = deferPure (Err (fromHostText e))

{- | Receives up to `n` bytes, parking until some arrive.

   The result holds what arrived, which may be fewer than `n` bytes. An
   empty result means the peer has closed the connection, unless `n` is zero:
   that asks for nothing, and the answer is empty at once. A negative `n` is
   an error. -}
export
recv : Connection h -> Int -> Async <Clock, Net h | e> (Result IoError Bytes)
recv conn n = deferThen (pendingRecv conn n) (step => recvStep conn n step)

-- One non-blocking attempt as an `Async` step, shared by `recv` and the
-- deadline-bearing loop below.  A cancelled task does not make it.
pendingRecv : Connection h ->
  Int ->
  Async <Net h | e> (Result String (Option Bytes))
pendingRecv conn n = attempt (u => tryRecv conn n)

tryRecv : Connection h -> Int -> <Net h> Result String (Option Bytes)
tryRecv conn n = do
  _ <- netSetNonblock conn True
  -- The block was allocated by this very call and the runtime kept no
  -- reference to it, so it has one owner and nothing can write it behind the
  -- byte string's back: adopting it is safe where the general contract on
  -- `adoptByteBlockUnsafe` would demand a copy.
  match netTryRecvBytes conn n
    Ok (Some bb) => Ok (Some (adoptByteBlockUnsafe bb))
    Ok None => Ok None
    Err e => Err e

recvStep : Connection h ->
  Int ->
  Result String (Option Bytes) ->
  Async <Clock, Net h | e> (Result IoError Bytes)
recvStep conn n (Ok None) =
  deferThen (awaitAny [waitRead (socketFd conn)]) (_ => recv conn n)
recvStep _ _ (Ok (Some bs)) = deferPure (Ok bs)
recvStep _ _ (Err e) = deferPure (Err (fromHostText e))

-- | `recv` that gives up after `d` with an error of kind
-- `io_error.TimedOut`.
export
recvWithin : Duration ->
  Connection h ->
  Int ->
  Async <Clock, Net h | e> (Result IoError Bytes)
recvWithin d conn n = deferThen (within d) (limit => recvLimited limit conn n)

{- | `recv` that gives up once `deadline` has passed or `token` is
   cancelled.

   A passed deadline gives an error of kind `io_error.TimedOut` and a
   cancelled token one of kind `io_error.Interrupted`, with cancellation
   reported first when both hold. Bytes that have already arrived are
   answered rather than given up. -}
export
recvUntil : Deadline ->
  CancelToken ->
  Connection h ->
  Int ->
  Async <Clock, Net h | e> (Result IoError Bytes)
recvUntil deadline token conn n = recvLimited (Limit deadline token) conn n

recvLimited : Limit ->
  Connection h ->
  Int ->
  Async <Clock, Net h | e> (Result IoError Bytes)
recvLimited limit conn n =
  deferThen (pendingRecv conn n) (step => recvLimitedStep limit conn n step)

recvLimitedStep : Limit ->
  Connection h ->
  Int ->
  Result String (Option Bytes) ->
  Async <Clock, Net h | e> (Result IoError Bytes)
recvLimitedStep limit conn n (Ok None) =
  deferThen (stopped limit) (reason => recvWake limit conn n reason)
recvLimitedStep _ _ _ (Ok (Some bs)) = deferPure (Ok bs)
recvLimitedStep _ _ _ (Err e) = deferPure (Err (fromHostText e))

-- What the limited loop does once `stopped` has answered: give up, or park
-- on the descriptor and ask again after any wake.
recvWake : Limit ->
  Connection h ->
  Int ->
  Option IoError ->
  Async <Clock, Net h | e> (Result IoError Bytes)
recvWake _ _ _ (Some err) = deferPure (Err err)
recvWake limit conn n None = deferThen (parkLimited
  limit
  (waitRead (socketFd conn))) (_ =>
  recvLimited limit conn n)

-- | Sends as much of `bytes` as the socket takes at once, parking until it
-- takes some. The result is the number of bytes sent, which may be fewer
-- than given; `sendAll` is the form that sends everything.
export
send : Connection h -> Bytes -> Async <Clock, Net h | e> (Result IoError Int)
send conn bytes =
  sendWindow conn (B.lendByteBlockUnsafe bytes) 0 (B.length bytes)

-- Every sending operation reads the payload's own block through a window
-- `[off, end)`, so no retry or offset copies the bytes.
sendWindow : Connection h ->
  ByteBlock ->
  Int ->
  Int ->
  Async <Clock, Net h | e> (Result IoError Int)
sendWindow conn bb off end = deferThen (attempt (u =>
  trySend conn bb off end)) (step =>
  sendStep conn bb off end step)

trySend : Connection h ->
  ByteBlock ->
  Int ->
  Int ->
  <Net h> Result String (Option Int)
trySend conn bb off end = do
  _ <- netSetNonblock conn True
  netTrySendBytesFrom conn bb off end

sendStep : Connection h ->
  ByteBlock ->
  Int ->
  Int ->
  Result String (Option Int) ->
  Async <Clock, Net h | e> (Result IoError Int)
sendStep conn bb off end (Ok None) = deferThen (awaitAny [
  waitWrite (socketFd conn),
]) (_ =>
  sendWindow conn bb off end)
sendStep _ _ _ _ (Ok (Some n)) = deferPure (Ok n)
sendStep _ _ _ _ (Err e) = deferPure (Err (fromHostText e))

-- | Sends every byte, parking as needed.
export
sendAll : Connection h ->
  Bytes ->
  Async <Clock, Net h | e> (Result IoError Unit)
sendAll conn bytes =
  checkpoint (sendFrom conn (B.lendByteBlockUnsafe bytes) 0 (B.length bytes))

-- The loop keeps an offset into the one block rather than slicing it, and the
-- extern sends at most 64 KiB per call, so a large payload costs its own
-- length, not its length squared.  Each chunk is an `attempt`: a socket that
-- takes every chunk at once never parks the task, and a cancelled one would
-- send the whole payload.
sendFrom : Connection h ->
  ByteBlock ->
  Int ->
  Int ->
  Async <Clock, Net h | e> (Result IoError Unit)
sendFrom conn bb off end =
  if off >= end then
    deferPure (Ok ())
  else
    deferThen (attempt (u => trySend conn bb off end)) (step =>
      sendFromStep conn bb off end step)

sendFromStep : Connection h ->
  ByteBlock ->
  Int ->
  Int ->
  Result String (Option Int) ->
  Async <Clock, Net h | e> (Result IoError Unit)
sendFromStep conn bb off end (Ok None) = deferThen (awaitAny [
  waitWrite (socketFd conn),
]) (_ =>
  sendFrom conn bb off end)
sendFromStep conn bb off end (Ok (Some n)) = sendFrom conn bb (off + n) end
sendFromStep _ _ _ _ (Err e) = deferPure (Err (fromHostText e))

-- | `sendAll` that gives up after `d` with an error of kind
-- `io_error.TimedOut`.
export
sendAllWithin : Duration ->
  Connection h ->
  Bytes ->
  Async <Clock, Net h | e> (Result IoError Unit)
sendAllWithin d conn bytes =
  deferThen (within d) (limit => sendAllLimited limit conn bytes)

{- | `sendAll` that gives up once `deadline` has passed or `token` is
   cancelled.

   A passed deadline gives an error of kind `io_error.TimedOut` and a
   cancelled token one of kind `io_error.Interrupted`, with cancellation
   reported first when both hold. Part of `bytes` may have been sent by
   then. -}
export
sendAllUntil : Deadline ->
  CancelToken ->
  Connection h ->
  Bytes ->
  Async <Clock, Net h | e> (Result IoError Unit)
sendAllUntil deadline token conn bytes =
  sendAllLimited (Limit deadline token) conn bytes

sendAllLimited : Limit ->
  Connection h ->
  Bytes ->
  Async <Clock, Net h | e> (Result IoError Unit)
sendAllLimited limit conn bytes =
  checkpoint
    (sendLimited limit conn (B.lendByteBlockUnsafe bytes) 0 (B.length bytes))

-- The limit is checked before every attempt, so no round of work runs past
-- it unobserved.
sendLimited : Limit ->
  Connection h ->
  ByteBlock ->
  Int ->
  Int ->
  Async <Clock, Net h | e> (Result IoError Unit)
sendLimited limit conn bb off end =
  if off >= end then
    deferPure (Ok ())
  else
    deferThen (stopped limit) (reason => match reason
      Some err => deferPure (Err err)
      None => sendLimitedTry limit conn bb off end)

sendLimitedTry : Limit ->
  Connection h ->
  ByteBlock ->
  Int ->
  Int ->
  Async <Clock, Net h | e> (Result IoError Unit)
sendLimitedTry limit conn bb off end = deferThen (attempt (u =>
  trySend conn bb off end)) (step =>
  sendLimitedStep limit conn bb off end step)

sendLimitedStep : Limit ->
  Connection h ->
  ByteBlock ->
  Int ->
  Int ->
  Result String (Option Int) ->
  Async <Clock, Net h | e> (Result IoError Unit)
sendLimitedStep limit conn bb off end (Ok None) = deferThen (parkLimited
  limit
  (waitWrite (socketFd conn))) (_ =>
  sendLimited limit conn bb off end)
sendLimitedStep limit conn bb off end (Ok (Some n)) =
  sendLimited limit conn bb (off + n) end
sendLimitedStep _ _ _ _ _ (Err e) = deferPure (Err (fromHostText e))

-- | Sends a string as UTF-8, parking as needed.
export
sendString : Connection h ->
  String ->
  Async <Clock, Net h | e> (Result IoError Unit)
sendString conn s = sendAll conn (B.encodeUtf8 s)

-- | Closes a connection. A task parked on it wakes with an error of kind
-- `io_error.Closed`, which any later operation but a second `close` gives too.
export
close : Connection h -> Async <Net h | e> (Result IoError Unit)
close conn = liftIO (u => N.close conn)

-- | Closes a listener. A task parked in `accept` on it wakes with an error,
-- which ends a `serve` loop.
export
closeListener : Listener a -> Async <Net a | e> (Result IoError Unit)
closeListener lis = liftIO (u => N.closeListener lis)

{- | Accepts connections until `accept` fails, running `handle` on each in
   a task of its own and closing the connection when the handler finishes.

   A failure in `handle` closes that connection and the loop continues, and
   so does a handler that is cancelled. With
   too many files open to accept another connection, the loop waits a moment
   and tries again, while the running handlers close theirs. Any other failure
   in `accept`, including the listener being closed, ends the loop with the
   error.

   The handlers belong to `serve`. It answers the error that ended the loop
   once the handlers still running have finished, so closing the listener
   stops new connections and lets the open ones end. That holds for every
   error that ends the loop: after a failure of `accept` the server takes
   no new connection, and says so only when the last open one has ended.
   `serveIn` says so at once. Cancelling the task that called `serve` cancels
   the handlers with it. -}
export
serve : Listener a ->
  (Connection a -> Async <Clock, Net a | e> (Result IoError Unit)) ->
  Async <Clock, Net a | e> (Result IoError Unit)
serve lis handle = scope (owner => serveIn owner lis handle)

{- | The accept loop of `serve`, with the handlers as tasks of `owner`, a
   scope the caller holds.

   It answers the error that ended the loop as soon as `accept` fails, while
   the handlers are still running. They are tasks of `owner`: the end of its
   scope waits for them, and `Scope.cancel owner` stops them. So a caller that
   hears its listener has failed decides what becomes of the open
   connections, where `serve` lets every one of them end first. Cancelling
   the task that runs the loop stops the loop and not the handlers. -}
export
serveIn : Scope ->
  Listener a ->
  (Connection a -> Async <Clock, Net a | e> (Result IoError Unit)) ->
  Async <Clock, Net a | e> (Result IoError Unit)
serveIn owner lis handle =
  deferThen (accept lis) (r => serveStep owner lis handle r)

serveStep : Scope ->
  Listener a ->
  (Connection a -> Async <Clock, Net a | e> (Result IoError Unit)) ->
  Result IoError (Connection a) ->
  Async <Clock, Net a | e> (Result IoError Unit)
serveStep owner lis handle (Ok conn) = defer
  Scope.spawn owner (handleThenClose handle conn)
  serveIn owner lis handle
serveStep owner lis handle (Err e) =
  if e.kind == TooManyOpenFiles then
    deferThen (sleep (millis 20)) (_ => serveIn owner lis handle)
  else
    deferPure (Err e)

handleThenClose : (Connection a -> Async <Clock, Net a | e> (Result IoError Unit)) ->
  Connection a ->
  Async <Clock, Net a | e> Unit
handleThenClose handle conn = deferThen (onCancel
  (handle conn)
  (closeQuietly conn)) (_ =>
  closeQuietly conn)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "onCancel" false) (mem "sleep" false) (mem "awaitAny" false) (mem "attempt" false) (mem "checkpoint" false) (mem "waitRead" false) (mem "waitWrite" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "fromHostText" false) (mem "new" false))))
(DUse false (UseGroup ("net") ((mem "Connection" false) (mem "Listener" false) (mem "joinHostPort" false))))
(DUse false (UseAlias ("net") "N"))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "millis" false))))
(DTypeSig false "timedOutError" (TyCon "IoError"))
(DFunDef false "timedOutError" () (EApp (EApp (EVar "new") (EVar "TimedOut")) (ELit (LString "timed out"))))
(DTypeSig false "cancelledError" (TyCon "IoError"))
(DFunDef false "cancelledError" () (EApp (EApp (EVar "new") (EVar "Interrupted")) (ELit (LString "cancelled"))))
(DData Private "Limit" () ((variant "Limit" (ConPos (TyCon "Deadline") (TyCon "CancelToken")))) ())
(DTypeSig false "within" (TyFun (TyCon "Duration") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Limit"))))
(DFunDef false "within" ((PVar "d")) (EApp (EApp (EVar "deferMap") (ELam ((PVar "deadline")) (EApp (EApp (EVar "Limit") (EVar "deadline")) (EVar "CancelToken.never")))) (EApp (EVar "Deadline.after") (EVar "d"))))
(DTypeSig false "stopped" (TyFun (TyCon "Limit") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyApp (TyCon "Option") (TyCon "IoError")))))
(DFunDef false "stopped" ((PVar "limit")) (EApp (EVar "attempt") (ELam (PWild) (EApp (EVar "stoppedNow") (EVar "limit")))))
(DTypeSig false "stoppedNow" (TyFun (TyCon "Limit") (TyEffect ("Clock") None (TyApp (TyCon "Option") (TyCon "IoError")))))
(DFunDef false "stoppedNow" ((PCon "Limit" (PVar "deadline") (PVar "token"))) (EIf (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")) (EApp (EVar "Some") (EVar "cancelledError")) (EIf (EApp (EVar "Deadline.expiredNow") (EVar "deadline")) (EApp (EVar "Some") (EVar "timedOutError")) (EVar "None"))))
(DTypeSig false "parkLimited" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "parkLimited" ((PCon "Limit" (PVar "deadline") (PVar "token")) (PVar "ready")) (EApp (EVar "awaitAny") (EListLit (EVar "ready") (EApp (EVar "Deadline.wait") (EVar "deadline")) (EApp (EVar "CancelToken.wait") (EVar "token")))))
(DTypeSig false "about" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))))
(DFunDef false "about" ((PVar "subject") (PCon "Err" (PVar "e"))) (EApp (EVar "Err") (ERecordUpdate (EVar "e") ((fa "subject" (EApp (EVar "Some") (EVar "subject")))))))
(DFunDef false "about" (PWild (PVar "ok")) (EVar "ok"))
(DTypeSig true "connect" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "host"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "host")))))))
(DFunDef false "connect" ((PVar "host") (PVar "port")) (EApp (EApp (EVar "deferMap") (EApp (EVar "about") (EApp (EApp (EVar "joinHostPort") (EVar "host")) (EVar "port")))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "startConnect") (EVar "host")) (EVar "port"))) (ELam ((PVar "started")) (EApp (EVar "connectStarted") (EVar "started"))))))
(DTypeSig false "startConnect" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ((atom "Net" (name "host"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Connection") (TyVar "host")))))))
(DFunDef false "startConnect" ((PVar "host") (PVar "port")) (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EApp (EVar "netConnectStart") (EVar "host")) (EVar "port")))))
(DTypeSig false "connectStarted" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Connection") (TyVar "h"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h"))))))
(DFunDef false "connectStarted" ((PCon "Err" (PVar "e"))) (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DFunDef false "connectStarted" ((PCon "Ok" (PVar "conn"))) (EApp (EApp (EVar "onCancel") (EApp (EVar "connectPending") (EVar "conn"))) (EApp (EVar "closeQuietly") (EVar "conn"))))
(DTypeSig false "closeQuietly" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyApp (TyApp (TyCon "Async") (TyRow ((atom "Net" (name "h"))) (Some "e"))) (TyCon "Unit"))))
(DFunDef false "closeQuietly" ((PVar "conn")) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "close") (EVar "conn"))))
(DTypeSig false "connectPending" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h"))))))
(DFunDef false "connectPending" ((PVar "conn")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EVar "netConnectCheck") (EVar "conn"))))) (ELam ((PVar "step")) (EApp (EApp (EVar "connectStep") (EVar "conn")) (EVar "step")))))
(DTypeSig false "connectStep" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Unit"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h")))))))
(DFunDef false "connectStep" ((PVar "conn") (PCon "Ok" (PCon "None"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitWrite") (EApp (EVar "socketFd") (EVar "conn")))))) (ELam (PWild) (EApp (EVar "connectPending") (EVar "conn")))))
(DFunDef false "connectStep" ((PVar "conn") (PCon "Ok" (PCon "Some" PWild))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "conn"))))
(DFunDef false "connectStep" ((PVar "conn") (PCon "Err" (PVar "e"))) (EApp (EApp (EVar "abandonConnect") (EVar "conn")) (EApp (EVar "fromHostText") (EVar "e"))))
(DTypeSig true "connectWithin" (TyFun (TyCon "Duration") (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "host"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "host"))))))))
(DFunDef false "connectWithin" ((PVar "d") (PVar "host") (PVar "port")) (EApp (EApp (EVar "deferThen") (EApp (EVar "within") (EVar "d"))) (ELam ((PVar "limit")) (EApp (EApp (EApp (EVar "connectFrom") (EVar "limit")) (EVar "host")) (EVar "port")))))
(DTypeSig true "connectUntil" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "host"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "host")))))))))
(DFunDef false "connectUntil" ((PVar "deadline") (PVar "token") (PVar "host") (PVar "port")) (EApp (EApp (EApp (EVar "connectFrom") (EApp (EApp (EVar "Limit") (EVar "deadline")) (EVar "token"))) (EVar "host")) (EVar "port")))
(DTypeSig false "connectFrom" (TyFun (TyCon "Limit") (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "host"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "host"))))))))
(DFunDef false "connectFrom" ((PVar "limit") (PVar "host") (PVar "port")) (EApp (EApp (EVar "deferMap") (EApp (EVar "about") (EApp (EApp (EVar "joinHostPort") (EVar "host")) (EVar "port")))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "startConnect") (EVar "host")) (EVar "port"))) (ELam ((PVar "started")) (EApp (EApp (EVar "connectLimitedStarted") (EVar "limit")) (EVar "started"))))))
(DTypeSig false "connectLimitedStarted" (TyFun (TyCon "Limit") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Connection") (TyVar "h"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h")))))))
(DFunDef false "connectLimitedStarted" (PWild (PCon "Err" (PVar "e"))) (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DFunDef false "connectLimitedStarted" ((PVar "limit") (PCon "Ok" (PVar "conn"))) (EApp (EApp (EVar "onCancel") (EApp (EApp (EVar "connectLimited") (EVar "limit")) (EVar "conn"))) (EApp (EVar "closeQuietly") (EVar "conn"))))
(DTypeSig false "connectLimited" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h")))))))
(DFunDef false "connectLimited" ((PVar "limit") (PVar "conn")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EVar "netConnectCheck") (EVar "conn"))))) (ELam ((PVar "step")) (EApp (EApp (EApp (EVar "connectLimitedStep") (EVar "limit")) (EVar "conn")) (EVar "step")))))
(DTypeSig false "connectLimitedStep" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Unit"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h"))))))))
(DFunDef false "connectLimitedStep" ((PVar "limit") (PVar "conn") (PCon "Ok" (PCon "None"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "stopped") (EVar "limit"))) (ELam ((PVar "reason")) (EMatch (EVar "reason") (arm (PCon "Some" (PVar "err")) () (EApp (EApp (EVar "abandonConnect") (EVar "conn")) (EVar "err"))) (arm (PCon "None") () (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "parkLimited") (EVar "limit")) (EApp (EVar "waitWrite") (EApp (EVar "socketFd") (EVar "conn"))))) (ELam (PWild) (EApp (EApp (EVar "connectLimited") (EVar "limit")) (EVar "conn")))))))))
(DFunDef false "connectLimitedStep" (PWild (PVar "conn") (PCon "Ok" (PCon "Some" PWild))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "conn"))))
(DFunDef false "connectLimitedStep" (PWild (PVar "conn") (PCon "Err" (PVar "e"))) (EApp (EApp (EVar "abandonConnect") (EVar "conn")) (EApp (EVar "fromHostText") (EVar "e"))))
(DTypeSig false "abandonConnect" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "IoError") (TyApp (TyApp (TyCon "Async") (TyRow ((atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h")))))))
(DFunDef false "abandonConnect" ((PVar "conn") (PVar "why")) (EApp (EApp (EVar "deferThen") (EApp (EVar "close") (EVar "conn"))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "why"))))))
(DTypeSig true "accept" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "a"))))))
(DFunDef false "accept" ((PVar "lis")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EVar "tryAccept") (EVar "lis"))))) (ELam ((PVar "step")) (EApp (EApp (EVar "acceptStep") (EVar "lis")) (EVar "step")))))
(DTypeSig false "tryAccept" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "Connection") (TyVar "a")))))))
(DFunDef false "tryAccept" ((PVar "lis")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "netSetNonblockListener") (EVar "lis")) (EVar "True"))) (ELam (PWild) (EMatch (EApp (EVar "netTryAccept") (EVar "lis")) (arm (PCon "Ok" (PCon "Some" (PVar "c"))) () (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EVar "Some") (EVar "c")))) (EApp (EApp (EVar "netSetNonblock") (EVar "c")) (EVar "True")))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e")))))))
(DTypeSig false "acceptStep" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "Connection") (TyVar "a")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "a")))))))
(DFunDef false "acceptStep" ((PVar "lis") (PCon "Ok" (PCon "None"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitRead") (EApp (EVar "listenSocketFd") (EVar "lis")))))) (ELam (PWild) (EApp (EVar "accept") (EVar "lis")))))
(DFunDef false "acceptStep" (PWild (PCon "Ok" (PCon "Some" (PVar "c")))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "c"))))
(DFunDef false "acceptStep" (PWild (PCon "Err" (PVar "e"))) (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DTypeSig true "recv" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes"))))))
(DFunDef false "recv" ((PVar "conn") (PVar "n")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "pendingRecv") (EVar "conn")) (EVar "n"))) (ELam ((PVar "step")) (EApp (EApp (EApp (EVar "recvStep") (EVar "conn")) (EVar "n")) (EVar "step")))))
(DTypeSig false "pendingRecv" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ((atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Bytes")))))))
(DFunDef false "pendingRecv" ((PVar "conn") (PVar "n")) (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EApp (EVar "tryRecv") (EVar "conn")) (EVar "n")))))
(DTypeSig false "tryRecv" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Bytes")))))))
(DFunDef false "tryRecv" ((PVar "conn") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "netSetNonblock") (EVar "conn")) (EVar "True"))) (ELam (PWild) (EMatch (EApp (EApp (EVar "netTryRecvBytes") (EVar "conn")) (EVar "n")) (arm (PCon "Ok" (PCon "Some" (PVar "bb"))) () (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EVar "adoptByteBlockUnsafe") (EVar "bb"))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e")))))))
(DTypeSig false "recvStep" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Bytes"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")))))))
(DFunDef false "recvStep" ((PVar "conn") (PVar "n") (PCon "Ok" (PCon "None"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitRead") (EApp (EVar "socketFd") (EVar "conn")))))) (ELam (PWild) (EApp (EApp (EVar "recv") (EVar "conn")) (EVar "n")))))
(DFunDef false "recvStep" (PWild PWild (PCon "Ok" (PCon "Some" (PVar "bs")))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "bs"))))
(DFunDef false "recvStep" (PWild PWild (PCon "Err" (PVar "e"))) (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DTypeSig true "recvWithin" (TyFun (TyCon "Duration") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")))))))
(DFunDef false "recvWithin" ((PVar "d") (PVar "conn") (PVar "n")) (EApp (EApp (EVar "deferThen") (EApp (EVar "within") (EVar "d"))) (ELam ((PVar "limit")) (EApp (EApp (EApp (EVar "recvLimited") (EVar "limit")) (EVar "conn")) (EVar "n")))))
(DTypeSig true "recvUntil" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes"))))))))
(DFunDef false "recvUntil" ((PVar "deadline") (PVar "token") (PVar "conn") (PVar "n")) (EApp (EApp (EApp (EVar "recvLimited") (EApp (EApp (EVar "Limit") (EVar "deadline")) (EVar "token"))) (EVar "conn")) (EVar "n")))
(DTypeSig false "recvLimited" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")))))))
(DFunDef false "recvLimited" ((PVar "limit") (PVar "conn") (PVar "n")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "pendingRecv") (EVar "conn")) (EVar "n"))) (ELam ((PVar "step")) (EApp (EApp (EApp (EApp (EVar "recvLimitedStep") (EVar "limit")) (EVar "conn")) (EVar "n")) (EVar "step")))))
(DTypeSig false "recvLimitedStep" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Bytes"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes"))))))))
(DFunDef false "recvLimitedStep" ((PVar "limit") (PVar "conn") (PVar "n") (PCon "Ok" (PCon "None"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "stopped") (EVar "limit"))) (ELam ((PVar "reason")) (EApp (EApp (EApp (EApp (EVar "recvWake") (EVar "limit")) (EVar "conn")) (EVar "n")) (EVar "reason")))))
(DFunDef false "recvLimitedStep" (PWild PWild PWild (PCon "Ok" (PCon "Some" (PVar "bs")))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "bs"))))
(DFunDef false "recvLimitedStep" (PWild PWild PWild (PCon "Err" (PVar "e"))) (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DTypeSig false "recvWake" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "IoError")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes"))))))))
(DFunDef false "recvWake" (PWild PWild PWild (PCon "Some" (PVar "err"))) (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err"))))
(DFunDef false "recvWake" ((PVar "limit") (PVar "conn") (PVar "n") (PCon "None")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "parkLimited") (EVar "limit")) (EApp (EVar "waitRead") (EApp (EVar "socketFd") (EVar "conn"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "recvLimited") (EVar "limit")) (EVar "conn")) (EVar "n")))))
(DTypeSig true "send" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int"))))))
(DFunDef false "send" ((PVar "conn") (PVar "bytes")) (EApp (EApp (EApp (EApp (EVar "sendWindow") (EVar "conn")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes"))))
(DTypeSig false "sendWindow" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int"))))))))
(DFunDef false "sendWindow" ((PVar "conn") (PVar "bb") (PVar "off") (PVar "end")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EApp (EApp (EApp (EVar "trySend") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end"))))) (ELam ((PVar "step")) (EApp (EApp (EApp (EApp (EApp (EVar "sendStep") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")) (EVar "step")))))
(DTypeSig false "trySend" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DFunDef false "trySend" ((PVar "conn") (PVar "bb") (PVar "off") (PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "netSetNonblock") (EVar "conn")) (EVar "True"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "netTrySendBytesFrom") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")))))
(DTypeSig false "sendStep" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))))))))
(DFunDef false "sendStep" ((PVar "conn") (PVar "bb") (PVar "off") (PVar "end") (PCon "Ok" (PCon "None"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitWrite") (EApp (EVar "socketFd") (EVar "conn")))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "sendWindow") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")))))
(DFunDef false "sendStep" (PWild PWild PWild PWild (PCon "Ok" (PCon "Some" (PVar "n")))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "n"))))
(DFunDef false "sendStep" (PWild PWild PWild PWild (PCon "Err" (PVar "e"))) (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DTypeSig true "sendAll" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "sendAll" ((PVar "conn") (PVar "bytes")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EApp (EVar "sendFrom") (EVar "conn")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes")))))
(DTypeSig false "sendFrom" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))))
(DFunDef false "sendFrom" ((PVar "conn") (PVar "bb") (PVar "off") (PVar "end")) (EIf (EBinOp ">=" (EVar "off") (EVar "end")) (EApp (EVar "deferPure") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EApp (EApp (EApp (EVar "trySend") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end"))))) (ELam ((PVar "step")) (EApp (EApp (EApp (EApp (EApp (EVar "sendFromStep") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")) (EVar "step"))))))
(DTypeSig false "sendFromStep" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))))
(DFunDef false "sendFromStep" ((PVar "conn") (PVar "bb") (PVar "off") (PVar "end") (PCon "Ok" (PCon "None"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitWrite") (EApp (EVar "socketFd") (EVar "conn")))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "sendFrom") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")))))
(DFunDef false "sendFromStep" ((PVar "conn") (PVar "bb") (PVar "off") (PVar "end") (PCon "Ok" (PCon "Some" (PVar "n")))) (EApp (EApp (EApp (EApp (EVar "sendFrom") (EVar "conn")) (EVar "bb")) (EBinOp "+" (EVar "off") (EVar "n"))) (EVar "end")))
(DFunDef false "sendFromStep" (PWild PWild PWild PWild (PCon "Err" (PVar "e"))) (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DTypeSig true "sendAllWithin" (TyFun (TyCon "Duration") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "sendAllWithin" ((PVar "d") (PVar "conn") (PVar "bytes")) (EApp (EApp (EVar "deferThen") (EApp (EVar "within") (EVar "d"))) (ELam ((PVar "limit")) (EApp (EApp (EApp (EVar "sendAllLimited") (EVar "limit")) (EVar "conn")) (EVar "bytes")))))
(DTypeSig true "sendAllUntil" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))))
(DFunDef false "sendAllUntil" ((PVar "deadline") (PVar "token") (PVar "conn") (PVar "bytes")) (EApp (EApp (EApp (EVar "sendAllLimited") (EApp (EApp (EVar "Limit") (EVar "deadline")) (EVar "token"))) (EVar "conn")) (EVar "bytes")))
(DTypeSig false "sendAllLimited" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "sendAllLimited" ((PVar "limit") (PVar "conn") (PVar "bytes")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EApp (EApp (EVar "sendLimited") (EVar "limit")) (EVar "conn")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes")))))
(DTypeSig false "sendLimited" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))))
(DFunDef false "sendLimited" ((PVar "limit") (PVar "conn") (PVar "bb") (PVar "off") (PVar "end")) (EIf (EBinOp ">=" (EVar "off") (EVar "end")) (EApp (EVar "deferPure") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "deferThen") (EApp (EVar "stopped") (EVar "limit"))) (ELam ((PVar "reason")) (EMatch (EVar "reason") (arm (PCon "Some" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "sendLimitedTry") (EVar "limit")) (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end"))))))))
(DTypeSig false "sendLimitedTry" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))))
(DFunDef false "sendLimitedTry" ((PVar "limit") (PVar "conn") (PVar "bb") (PVar "off") (PVar "end")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EApp (EApp (EApp (EVar "trySend") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end"))))) (ELam ((PVar "step")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sendLimitedStep") (EVar "limit")) (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")) (EVar "step")))))
(DTypeSig false "sendLimitedStep" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))))))
(DFunDef false "sendLimitedStep" ((PVar "limit") (PVar "conn") (PVar "bb") (PVar "off") (PVar "end") (PCon "Ok" (PCon "None"))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "parkLimited") (EVar "limit")) (EApp (EVar "waitWrite") (EApp (EVar "socketFd") (EVar "conn"))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "sendLimited") (EVar "limit")) (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")))))
(DFunDef false "sendLimitedStep" ((PVar "limit") (PVar "conn") (PVar "bb") (PVar "off") (PVar "end") (PCon "Ok" (PCon "Some" (PVar "n")))) (EApp (EApp (EApp (EApp (EApp (EVar "sendLimited") (EVar "limit")) (EVar "conn")) (EVar "bb")) (EBinOp "+" (EVar "off") (EVar "n"))) (EVar "end")))
(DFunDef false "sendLimitedStep" (PWild PWild PWild PWild PWild (PCon "Err" (PVar "e"))) (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DTypeSig true "sendString" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "sendString" ((PVar "conn") (PVar "s")) (EApp (EApp (EVar "sendAll") (EVar "conn")) (EApp (EVar "B.encodeUtf8") (EVar "s"))))
(DTypeSig true "close" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyApp (TyApp (TyCon "Async") (TyRow ((atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "close" ((PVar "conn")) (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EVar "N.close") (EVar "conn")))))
(DTypeSig true "closeListener" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ((atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "closeListener" ((PVar "lis")) (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EVar "N.closeListener") (EVar "lis")))))
(DTypeSig true "serve" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyFun (TyFun (TyApp (TyCon "Connection") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "serve" ((PVar "lis") (PVar "handle")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EVar "serveIn") (EVar "owner")) (EVar "lis")) (EVar "handle")))))
(DTypeSig true "serveIn" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyFun (TyFun (TyApp (TyCon "Connection") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "serveIn" ((PVar "owner") (PVar "lis") (PVar "handle")) (EApp (EApp (EVar "deferThen") (EApp (EVar "accept") (EVar "lis"))) (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EVar "serveStep") (EVar "owner")) (EVar "lis")) (EVar "handle")) (EVar "r")))))
(DTypeSig false "serveStep" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyFun (TyFun (TyApp (TyCon "Connection") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))))
(DFunDef false "serveStep" ((PVar "owner") (PVar "lis") (PVar "handle") (PCon "Ok" (PVar "conn"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "handleThenClose") (EVar "handle")) (EVar "conn")))) (ELam (PWild) (EApp (EApp (EApp (EVar "serveIn") (EVar "owner")) (EVar "lis")) (EVar "handle")))))
(DFunDef false "serveStep" ((PVar "owner") (PVar "lis") (PVar "handle") (PCon "Err" (PVar "e"))) (EIf (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "TooManyOpenFiles")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EApp (EApp (EVar "serveIn") (EVar "owner")) (EVar "lis")) (EVar "handle")))) (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "e")))))
(DTypeSig false "handleThenClose" (TyFun (TyFun (TyApp (TyCon "Connection") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Connection") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyCon "Unit")))))
(DFunDef false "handleThenClose" ((PVar "handle") (PVar "conn")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "onCancel") (EApp (EVar "handle") (EVar "conn"))) (EApp (EVar "closeQuietly") (EVar "conn")))) (ELam (PWild) (EApp (EVar "closeQuietly") (EVar "conn")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "onCancel" false) (mem "sleep" false) (mem "awaitAny" false) (mem "attempt" false) (mem "checkpoint" false) (mem "waitRead" false) (mem "waitWrite" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "fromHostText" false) (mem "new" false))))
(DUse false (UseGroup ("net") ((mem "Connection" false) (mem "Listener" false) (mem "joinHostPort" false))))
(DUse false (UseAlias ("net") "N"))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "millis" false))))
(DTypeSig false "timedOutError" (TyCon "IoError"))
(DFunDef false "timedOutError" () (EApp (EApp (EVar "new") (EVar "TimedOut")) (ELit (LString "timed out"))))
(DTypeSig false "cancelledError" (TyCon "IoError"))
(DFunDef false "cancelledError" () (EApp (EApp (EVar "new") (EVar "Interrupted")) (ELit (LString "cancelled"))))
(DData Private "Limit" () ((variant "Limit" (ConPos (TyCon "Deadline") (TyCon "CancelToken")))) ())
(DTypeSig false "within" (TyFun (TyCon "Duration") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Limit"))))
(DFunDef false "within" ((PVar "d")) (EApp (EApp (EMethodRef "deferMap") (ELam ((PVar "deadline")) (EApp (EApp (EVar "Limit") (EVar "deadline")) (EVar "CancelToken.never")))) (EApp (EVar "Deadline.after") (EVar "d"))))
(DTypeSig false "stopped" (TyFun (TyCon "Limit") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyApp (TyCon "Option") (TyCon "IoError")))))
(DFunDef false "stopped" ((PVar "limit")) (EApp (EVar "attempt") (ELam (PWild) (EApp (EVar "stoppedNow") (EVar "limit")))))
(DTypeSig false "stoppedNow" (TyFun (TyCon "Limit") (TyEffect ("Clock") None (TyApp (TyCon "Option") (TyCon "IoError")))))
(DFunDef false "stoppedNow" ((PCon "Limit" (PVar "deadline") (PVar "token"))) (EIf (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")) (EApp (EVar "Some") (EVar "cancelledError")) (EIf (EApp (EVar "Deadline.expiredNow") (EVar "deadline")) (EApp (EVar "Some") (EVar "timedOutError")) (EVar "None"))))
(DTypeSig false "parkLimited" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "parkLimited" ((PCon "Limit" (PVar "deadline") (PVar "token")) (PVar "ready")) (EApp (EVar "awaitAny") (EListLit (EVar "ready") (EApp (EVar "Deadline.wait") (EVar "deadline")) (EApp (EVar "CancelToken.wait") (EVar "token")))))
(DTypeSig false "about" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))))
(DFunDef false "about" ((PVar "subject") (PCon "Err" (PVar "e"))) (EApp (EVar "Err") (ERecordUpdate (EVar "e") ((fa "subject" (EApp (EVar "Some") (EVar "subject")))))))
(DFunDef false "about" (PWild (PVar "ok")) (EVar "ok"))
(DTypeSig true "connect" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "host"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "host")))))))
(DFunDef false "connect" ((PVar "host") (PVar "port")) (EApp (EApp (EMethodRef "deferMap") (EApp (EVar "about") (EApp (EApp (EVar "joinHostPort") (EVar "host")) (EVar "port")))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "startConnect") (EVar "host")) (EVar "port"))) (ELam ((PVar "started")) (EApp (EVar "connectStarted") (EVar "started"))))))
(DTypeSig false "startConnect" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ((atom "Net" (name "host"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Connection") (TyVar "host")))))))
(DFunDef false "startConnect" ((PVar "host") (PVar "port")) (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EApp (EVar "netConnectStart") (EVar "host")) (EVar "port")))))
(DTypeSig false "connectStarted" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Connection") (TyVar "h"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h"))))))
(DFunDef false "connectStarted" ((PCon "Err" (PVar "e"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DFunDef false "connectStarted" ((PCon "Ok" (PVar "conn"))) (EApp (EApp (EVar "onCancel") (EApp (EVar "connectPending") (EVar "conn"))) (EApp (EVar "closeQuietly") (EVar "conn"))))
(DTypeSig false "closeQuietly" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyApp (TyApp (TyCon "Async") (TyRow ((atom "Net" (name "h"))) (Some "e"))) (TyCon "Unit"))))
(DFunDef false "closeQuietly" ((PVar "conn")) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EVar "close") (EVar "conn"))))
(DTypeSig false "connectPending" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h"))))))
(DFunDef false "connectPending" ((PVar "conn")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EVar "netConnectCheck") (EVar "conn"))))) (ELam ((PVar "step")) (EApp (EApp (EVar "connectStep") (EVar "conn")) (EVar "step")))))
(DTypeSig false "connectStep" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Unit"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h")))))))
(DFunDef false "connectStep" ((PVar "conn") (PCon "Ok" (PCon "None"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitWrite") (EApp (EVar "socketFd") (EVar "conn")))))) (ELam (PWild) (EApp (EVar "connectPending") (EVar "conn")))))
(DFunDef false "connectStep" ((PVar "conn") (PCon "Ok" (PCon "Some" PWild))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "conn"))))
(DFunDef false "connectStep" ((PVar "conn") (PCon "Err" (PVar "e"))) (EApp (EApp (EVar "abandonConnect") (EVar "conn")) (EApp (EVar "fromHostText") (EVar "e"))))
(DTypeSig true "connectWithin" (TyFun (TyCon "Duration") (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "host"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "host"))))))))
(DFunDef false "connectWithin" ((PVar "d") (PVar "host") (PVar "port")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "within") (EVar "d"))) (ELam ((PVar "limit")) (EApp (EApp (EApp (EVar "connectFrom") (EVar "limit")) (EVar "host")) (EVar "port")))))
(DTypeSig true "connectUntil" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "host"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "host")))))))))
(DFunDef false "connectUntil" ((PVar "deadline") (PVar "token") (PVar "host") (PVar "port")) (EApp (EApp (EApp (EVar "connectFrom") (EApp (EApp (EVar "Limit") (EVar "deadline")) (EVar "token"))) (EVar "host")) (EVar "port")))
(DTypeSig false "connectFrom" (TyFun (TyCon "Limit") (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "host"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "host"))))))))
(DFunDef false "connectFrom" ((PVar "limit") (PVar "host") (PVar "port")) (EApp (EApp (EMethodRef "deferMap") (EApp (EVar "about") (EApp (EApp (EVar "joinHostPort") (EVar "host")) (EVar "port")))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "startConnect") (EVar "host")) (EVar "port"))) (ELam ((PVar "started")) (EApp (EApp (EVar "connectLimitedStarted") (EVar "limit")) (EVar "started"))))))
(DTypeSig false "connectLimitedStarted" (TyFun (TyCon "Limit") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Connection") (TyVar "h"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h")))))))
(DFunDef false "connectLimitedStarted" (PWild (PCon "Err" (PVar "e"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DFunDef false "connectLimitedStarted" ((PVar "limit") (PCon "Ok" (PVar "conn"))) (EApp (EApp (EVar "onCancel") (EApp (EApp (EVar "connectLimited") (EVar "limit")) (EVar "conn"))) (EApp (EVar "closeQuietly") (EVar "conn"))))
(DTypeSig false "connectLimited" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h")))))))
(DFunDef false "connectLimited" ((PVar "limit") (PVar "conn")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EVar "netConnectCheck") (EVar "conn"))))) (ELam ((PVar "step")) (EApp (EApp (EApp (EVar "connectLimitedStep") (EVar "limit")) (EVar "conn")) (EVar "step")))))
(DTypeSig false "connectLimitedStep" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Unit"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h"))))))))
(DFunDef false "connectLimitedStep" ((PVar "limit") (PVar "conn") (PCon "Ok" (PCon "None"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "stopped") (EVar "limit"))) (ELam ((PVar "reason")) (EMatch (EVar "reason") (arm (PCon "Some" (PVar "err")) () (EApp (EApp (EVar "abandonConnect") (EVar "conn")) (EVar "err"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "parkLimited") (EVar "limit")) (EApp (EVar "waitWrite") (EApp (EVar "socketFd") (EVar "conn"))))) (ELam (PWild) (EApp (EApp (EVar "connectLimited") (EVar "limit")) (EVar "conn")))))))))
(DFunDef false "connectLimitedStep" (PWild (PVar "conn") (PCon "Ok" (PCon "Some" PWild))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "conn"))))
(DFunDef false "connectLimitedStep" (PWild (PVar "conn") (PCon "Err" (PVar "e"))) (EApp (EApp (EVar "abandonConnect") (EVar "conn")) (EApp (EVar "fromHostText") (EVar "e"))))
(DTypeSig false "abandonConnect" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "IoError") (TyApp (TyApp (TyCon "Async") (TyRow ((atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "h")))))))
(DFunDef false "abandonConnect" ((PVar "conn") (PVar "why")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "close") (EVar "conn"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "why"))))))
(DTypeSig true "accept" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "a"))))))
(DFunDef false "accept" ((PVar "lis")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EVar "tryAccept") (EVar "lis"))))) (ELam ((PVar "step")) (EApp (EApp (EVar "acceptStep") (EVar "lis")) (EVar "step")))))
(DTypeSig false "tryAccept" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "Connection") (TyVar "a")))))))
(DFunDef false "tryAccept" ((PVar "lis")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "netSetNonblockListener") (EVar "lis")) (EVar "True"))) (ELam (PWild) (EMatch (EApp (EVar "netTryAccept") (EVar "lis")) (arm (PCon "Ok" (PCon "Some" (PVar "c"))) () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EVar "Some") (EVar "c")))) (EApp (EApp (EVar "netSetNonblock") (EVar "c")) (EVar "True")))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e")))))))
(DTypeSig false "acceptStep" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "Connection") (TyVar "a")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "a")))))))
(DFunDef false "acceptStep" ((PVar "lis") (PCon "Ok" (PCon "None"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitRead") (EApp (EVar "listenSocketFd") (EVar "lis")))))) (ELam (PWild) (EApp (EVar "accept") (EVar "lis")))))
(DFunDef false "acceptStep" (PWild (PCon "Ok" (PCon "Some" (PVar "c")))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "c"))))
(DFunDef false "acceptStep" (PWild (PCon "Err" (PVar "e"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DTypeSig true "recv" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes"))))))
(DFunDef false "recv" ((PVar "conn") (PVar "n")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "pendingRecv") (EVar "conn")) (EVar "n"))) (ELam ((PVar "step")) (EApp (EApp (EApp (EVar "recvStep") (EVar "conn")) (EVar "n")) (EVar "step")))))
(DTypeSig false "pendingRecv" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ((atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Bytes")))))))
(DFunDef false "pendingRecv" ((PVar "conn") (PVar "n")) (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EApp (EVar "tryRecv") (EVar "conn")) (EVar "n")))))
(DTypeSig false "tryRecv" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Bytes")))))))
(DFunDef false "tryRecv" ((PVar "conn") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "netSetNonblock") (EVar "conn")) (EVar "True"))) (ELam (PWild) (EMatch (EApp (EApp (EVar "netTryRecvBytes") (EVar "conn")) (EVar "n")) (arm (PCon "Ok" (PCon "Some" (PVar "bb"))) () (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EVar "adoptByteBlockUnsafe") (EVar "bb"))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e")))))))
(DTypeSig false "recvStep" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Bytes"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")))))))
(DFunDef false "recvStep" ((PVar "conn") (PVar "n") (PCon "Ok" (PCon "None"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitRead") (EApp (EVar "socketFd") (EVar "conn")))))) (ELam (PWild) (EApp (EApp (EVar "recv") (EVar "conn")) (EVar "n")))))
(DFunDef false "recvStep" (PWild PWild (PCon "Ok" (PCon "Some" (PVar "bs")))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "bs"))))
(DFunDef false "recvStep" (PWild PWild (PCon "Err" (PVar "e"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DTypeSig true "recvWithin" (TyFun (TyCon "Duration") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")))))))
(DFunDef false "recvWithin" ((PVar "d") (PVar "conn") (PVar "n")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "within") (EVar "d"))) (ELam ((PVar "limit")) (EApp (EApp (EApp (EVar "recvLimited") (EVar "limit")) (EVar "conn")) (EVar "n")))))
(DTypeSig true "recvUntil" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes"))))))))
(DFunDef false "recvUntil" ((PVar "deadline") (PVar "token") (PVar "conn") (PVar "n")) (EApp (EApp (EApp (EVar "recvLimited") (EApp (EApp (EVar "Limit") (EVar "deadline")) (EVar "token"))) (EVar "conn")) (EVar "n")))
(DTypeSig false "recvLimited" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")))))))
(DFunDef false "recvLimited" ((PVar "limit") (PVar "conn") (PVar "n")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "pendingRecv") (EVar "conn")) (EVar "n"))) (ELam ((PVar "step")) (EApp (EApp (EApp (EApp (EVar "recvLimitedStep") (EVar "limit")) (EVar "conn")) (EVar "n")) (EVar "step")))))
(DTypeSig false "recvLimitedStep" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Bytes"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes"))))))))
(DFunDef false "recvLimitedStep" ((PVar "limit") (PVar "conn") (PVar "n") (PCon "Ok" (PCon "None"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "stopped") (EVar "limit"))) (ELam ((PVar "reason")) (EApp (EApp (EApp (EApp (EVar "recvWake") (EVar "limit")) (EVar "conn")) (EVar "n")) (EVar "reason")))))
(DFunDef false "recvLimitedStep" (PWild PWild PWild (PCon "Ok" (PCon "Some" (PVar "bs")))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "bs"))))
(DFunDef false "recvLimitedStep" (PWild PWild PWild (PCon "Err" (PVar "e"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DTypeSig false "recvWake" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "IoError")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes"))))))))
(DFunDef false "recvWake" (PWild PWild PWild (PCon "Some" (PVar "err"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err"))))
(DFunDef false "recvWake" ((PVar "limit") (PVar "conn") (PVar "n") (PCon "None")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "parkLimited") (EVar "limit")) (EApp (EVar "waitRead") (EApp (EVar "socketFd") (EVar "conn"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "recvLimited") (EVar "limit")) (EVar "conn")) (EVar "n")))))
(DTypeSig true "send" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int"))))))
(DFunDef false "send" ((PVar "conn") (PVar "bytes")) (EApp (EApp (EApp (EApp (EVar "sendWindow") (EVar "conn")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes"))))
(DTypeSig false "sendWindow" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int"))))))))
(DFunDef false "sendWindow" ((PVar "conn") (PVar "bb") (PVar "off") (PVar "end")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EApp (EApp (EApp (EVar "trySend") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end"))))) (ELam ((PVar "step")) (EApp (EApp (EApp (EApp (EApp (EVar "sendStep") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")) (EVar "step")))))
(DTypeSig false "trySend" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DFunDef false "trySend" ((PVar "conn") (PVar "bb") (PVar "off") (PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "netSetNonblock") (EVar "conn")) (EVar "True"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "netTrySendBytesFrom") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")))))
(DTypeSig false "sendStep" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))))))))
(DFunDef false "sendStep" ((PVar "conn") (PVar "bb") (PVar "off") (PVar "end") (PCon "Ok" (PCon "None"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitWrite") (EApp (EVar "socketFd") (EVar "conn")))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "sendWindow") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")))))
(DFunDef false "sendStep" (PWild PWild PWild PWild (PCon "Ok" (PCon "Some" (PVar "n")))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "n"))))
(DFunDef false "sendStep" (PWild PWild PWild PWild (PCon "Err" (PVar "e"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DTypeSig true "sendAll" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "sendAll" ((PVar "conn") (PVar "bytes")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EApp (EVar "sendFrom") (EVar "conn")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes")))))
(DTypeSig false "sendFrom" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))))
(DFunDef false "sendFrom" ((PVar "conn") (PVar "bb") (PVar "off") (PVar "end")) (EIf (EBinOp ">=" (EVar "off") (EVar "end")) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EApp (EApp (EApp (EVar "trySend") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end"))))) (ELam ((PVar "step")) (EApp (EApp (EApp (EApp (EApp (EVar "sendFromStep") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")) (EVar "step"))))))
(DTypeSig false "sendFromStep" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))))
(DFunDef false "sendFromStep" ((PVar "conn") (PVar "bb") (PVar "off") (PVar "end") (PCon "Ok" (PCon "None"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitWrite") (EApp (EVar "socketFd") (EVar "conn")))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "sendFrom") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")))))
(DFunDef false "sendFromStep" ((PVar "conn") (PVar "bb") (PVar "off") (PVar "end") (PCon "Ok" (PCon "Some" (PVar "n")))) (EApp (EApp (EApp (EApp (EVar "sendFrom") (EVar "conn")) (EVar "bb")) (EBinOp "+" (EVar "off") (EVar "n"))) (EVar "end")))
(DFunDef false "sendFromStep" (PWild PWild PWild PWild (PCon "Err" (PVar "e"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DTypeSig true "sendAllWithin" (TyFun (TyCon "Duration") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "sendAllWithin" ((PVar "d") (PVar "conn") (PVar "bytes")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "within") (EVar "d"))) (ELam ((PVar "limit")) (EApp (EApp (EApp (EVar "sendAllLimited") (EVar "limit")) (EVar "conn")) (EVar "bytes")))))
(DTypeSig true "sendAllUntil" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))))
(DFunDef false "sendAllUntil" ((PVar "deadline") (PVar "token") (PVar "conn") (PVar "bytes")) (EApp (EApp (EApp (EVar "sendAllLimited") (EApp (EApp (EVar "Limit") (EVar "deadline")) (EVar "token"))) (EVar "conn")) (EVar "bytes")))
(DTypeSig false "sendAllLimited" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "sendAllLimited" ((PVar "limit") (PVar "conn") (PVar "bytes")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EApp (EApp (EVar "sendLimited") (EVar "limit")) (EVar "conn")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes")))))
(DTypeSig false "sendLimited" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))))
(DFunDef false "sendLimited" ((PVar "limit") (PVar "conn") (PVar "bb") (PVar "off") (PVar "end")) (EIf (EBinOp ">=" (EVar "off") (EVar "end")) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "stopped") (EVar "limit"))) (ELam ((PVar "reason")) (EMatch (EVar "reason") (arm (PCon "Some" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "sendLimitedTry") (EVar "limit")) (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end"))))))))
(DTypeSig false "sendLimitedTry" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))))
(DFunDef false "sendLimitedTry" ((PVar "limit") (PVar "conn") (PVar "bb") (PVar "off") (PVar "end")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam ((PVar "u")) (EApp (EApp (EApp (EApp (EVar "trySend") (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end"))))) (ELam ((PVar "step")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sendLimitedStep") (EVar "limit")) (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")) (EVar "step")))))
(DTypeSig false "sendLimitedStep" (TyFun (TyCon "Limit") (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))))))
(DFunDef false "sendLimitedStep" ((PVar "limit") (PVar "conn") (PVar "bb") (PVar "off") (PVar "end") (PCon "Ok" (PCon "None"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "parkLimited") (EVar "limit")) (EApp (EVar "waitWrite") (EApp (EVar "socketFd") (EVar "conn"))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "sendLimited") (EVar "limit")) (EVar "conn")) (EVar "bb")) (EVar "off")) (EVar "end")))))
(DFunDef false "sendLimitedStep" ((PVar "limit") (PVar "conn") (PVar "bb") (PVar "off") (PVar "end") (PCon "Ok" (PCon "Some" (PVar "n")))) (EApp (EApp (EApp (EApp (EApp (EVar "sendLimited") (EVar "limit")) (EVar "conn")) (EVar "bb")) (EBinOp "+" (EVar "off") (EVar "n"))) (EVar "end")))
(DFunDef false "sendLimitedStep" (PWild PWild PWild PWild PWild (PCon "Err" (PVar "e"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "fromHostText") (EVar "e")))))
(DTypeSig true "sendString" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "sendString" ((PVar "conn") (PVar "s")) (EApp (EApp (EVar "sendAll") (EVar "conn")) (EApp (EVar "B.encodeUtf8") (EVar "s"))))
(DTypeSig true "close" (TyFun (TyApp (TyCon "Connection") (TyVar "h")) (TyApp (TyApp (TyCon "Async") (TyRow ((atom "Net" (name "h"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "close" ((PVar "conn")) (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EVar "N.close") (EVar "conn")))))
(DTypeSig true "closeListener" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ((atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "closeListener" ((PVar "lis")) (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EVar "N.closeListener") (EVar "lis")))))
(DTypeSig true "serve" (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyFun (TyFun (TyApp (TyCon "Connection") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "serve" ((PVar "lis") (PVar "handle")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EVar "serveIn") (EVar "owner")) (EVar "lis")) (EVar "handle")))))
(DTypeSig true "serveIn" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyFun (TyFun (TyApp (TyCon "Connection") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "serveIn" ((PVar "owner") (PVar "lis") (PVar "handle")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "accept") (EVar "lis"))) (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EVar "serveStep") (EVar "owner")) (EVar "lis")) (EVar "handle")) (EVar "r")))))
(DTypeSig false "serveStep" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Listener") (TyVar "a")) (TyFun (TyFun (TyApp (TyCon "Connection") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "Connection") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))))
(DFunDef false "serveStep" ((PVar "owner") (PVar "lis") (PVar "handle") (PCon "Ok" (PVar "conn"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "handleThenClose") (EVar "handle")) (EVar "conn")))) (ELam (PWild) (EApp (EApp (EApp (EVar "serveIn") (EVar "owner")) (EVar "lis")) (EVar "handle")))))
(DFunDef false "serveStep" ((PVar "owner") (PVar "lis") (PVar "handle") (PCon "Err" (PVar "e"))) (EIf (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "TooManyOpenFiles")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EApp (EApp (EVar "serveIn") (EVar "owner")) (EVar "lis")) (EVar "handle")))) (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "e")))))
(DTypeSig false "handleThenClose" (TyFun (TyFun (TyApp (TyCon "Connection") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Connection") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "a"))) (Some "e"))) (TyCon "Unit")))))
(DFunDef false "handleThenClose" ((PVar "handle") (PVar "conn")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "onCancel") (EApp (EVar "handle") (EVar "conn"))) (EApp (EVar "closeQuietly") (EVar "conn")))) (ELam (PWild) (EApp (EVar "closeQuietly") (EVar "conn")))))
