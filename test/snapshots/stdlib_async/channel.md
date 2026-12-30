# META
source_lines=423
stages=DESUGAR,MARK
# SOURCE
{- | Channels between tasks: a `Channel` is a bounded first-in first-out
   queue that one task sends values into and another receives them from.

   Use a channel when tasks of one `async` program hand work or results to
   each other: a producer and a consumer, a pool of workers taking jobs, a
   task reporting progress. Make one with `new`, giving the most values it
   holds. `send` parks the sending task while the channel is full and `recv`
   parks the receiving task while it is empty, so a fast producer waits for
   a slow consumer instead of piling values up. Any number of tasks may send
   and receive on one channel. Tasks that wait are served in the order they
   began to wait.

   ```medaka
   import async.{Async, run, spawn}
   import async.channel.{Channel}

   produce : Channel Int -> Int -> Async e Unit
   produce ch k =
     if k > 3 then Channel.close ch
     else deferThen (Channel.send ch k) (_ => produce ch (k + 1))

   consume : Channel Int -> Int -> Async e Int
   consume ch total = deferThen (Channel.recv ch) (got => match got
     Some k => consume ch (total + k)
     None => deferPure total)

   main = println (debug (run (deferThen (Channel.new 2) (ch =>
     deferThen (spawn (produce ch 1)) (_ => consume ch 0)))))
   ```

   This prints 6. Closing is how a sender says it is done: after `close`
   no more values go in, the values already queued still come out, and
   then `recv` answers `None`. `sendUntil` and `recvUntil` also stop at a
   `Deadline` of the `async.deadline` module or a `CancelToken` of the
   `async.cancel_token` module. -}

import async.{
  Async, Event, Wait, awaitHandOff, checkpoint, isEventSet, liftIO, newEvent,
  onCancel, setEventInPlace, waitEvent
}
import async.cancel_token.{CancelToken}
import async.deadline.{Deadline}
import deque as D

-- # Channels

-- A task parked on one side of a channel.  The event is set when the task is
-- served, when the channel closes, or when the task gives up, so a parked
-- task whose event is set is no longer waiting.  The slot of a receiver starts
-- empty and is filled by the sender that serves it; the slot of a sender
-- holds its value until a receiver moves it into the queue.
data Parked a = Parked Event (Ref (Option a))

-- The tasks parked on one side, oldest first, and how many of them have
-- given up but are still in the line.  A task that gives up only sets its
-- event; the line is rebuilt without those tasks once they are half of it, so
-- giving up costs constant time on average and the line does not grow with
-- tasks that timed out.
data Line a = Line (Ref (D.Deque (Parked a))) (Ref Int)

-- The capacity, the queued values, whether the channel is closed, the
-- waiting senders and the waiting receivers.  While a sender waits the queue
-- is full, and while a receiver waits the queue is empty: a receiver that
-- takes a value moves the first waiting sender's value in behind it, and a
-- sender hands its value straight to the first waiting receiver.

{- | A bounded first-in first-out queue of values between tasks.

   Build one with `new`. The type is abstract: a channel is made, shared
   among tasks, and passed to the operations of this module. -}
export data Channel a =
  Channel Int (Ref (D.Deque a)) (Ref Bool) (Line a) (Line a)

{- | That the channel was closed, so the value was not sent. -}
public export data ChannelClosed = ChannelClosed deriving (Eq, Debug)

{- | How `sendUntil` ended: `Sent` once the value is in the channel, or the
   reason it was not sent. -}
public export data SendResult =
  | Sent
  | SendClosed
  | SendTimedOut
  | SendCancelled
  deriving (Eq, Debug)

{- | How `recvUntil` ended: `Received` with the oldest value, or the reason
   there was none. -}
public export data RecvResult a =
  | Received a
  | RecvClosed
  | RecvTimedOut
  | RecvCancelled
  deriving (Eq, Debug)

{- | A channel holding at most `n` values, made when the step runs.

   An `n` below 1 is taken as 1. One `Async` value run twice makes a new
   channel each time.

   > Async.run (deferThen (new 2) (ch => deferThen (send ch "hi") (_ => recv ch)))
   Some "hi" -}
export
new : Int -> Async e (Channel a)
new n = liftIO (_ => fresh (max 1 n))

fresh : Int -> Channel a
fresh n =
  Channel n (Ref (D.fromList [])) (Ref False) (freshLine ()) (freshLine ())

freshLine : Unit -> Line a
freshLine _ = Line (Ref (D.fromList [])) (Ref 0)

-- # Sending and receiving

{- | Puts `x` at the back of the channel, parking while the channel is full.

   The answer is `Err ChannelClosed` when the channel is closed, whether
   before the call or while the task was parked, and the value is then not
   in the channel. Tasks parked on a full channel put their values in the
   order they began to wait. -}
export
send : Channel a -> a -> Async e (Result ChannelClosed Unit)
send ch x = deferMap sentOrClosed (sendWith (_ => None) [] ch x)

sentOrClosed : SendResult -> Result ChannelClosed Unit
sentOrClosed Sent = Ok ()
sentOrClosed _ = Err ChannelClosed

{- | The oldest value in the channel, parking while the channel is empty.

   The answer is `None` once the channel is closed and every value sent
   before the close has been received. Tasks parked on an empty channel
   receive in the order they began to wait.

   > Async.run (deferThen (new 4) (ch => deferThen (send ch 7) (_ => deferThen (close ch) (_ => deferThen (recv ch) (a => deferMap (b => (a, b)) (recv ch))))))
   (Some 7, None) -}
export
recv : Channel a -> Async e (Option a)
recv ch = deferMap receivedValue (recvWith (_ => None) [] ch)

receivedValue : RecvResult a -> Option a
receivedValue (Received x) = Some x
receivedValue _ = None

{- | Puts `x` at the back of the channel, parking while it is full, and
   gives up once `deadline` passes or `token` is cancelled.

   A value that can go into the channel is sent even when the deadline has
   passed or the token is cancelled. Otherwise a closed channel is reported
   first, then cancellation, then the deadline. A send that gives up leaves
   nothing in the channel and does not hold up the tasks that wait after
   it. -}
export
sendUntil : Channel a ->
  a ->
  Deadline ->
  CancelToken ->
  Async <Clock | e> SendResult
sendUntil ch x deadline token =
  sendWith
    (_ => giveUp SendCancelled SendTimedOut deadline token)
    [Deadline.wait deadline, CancelToken.wait token]
    ch
    x

{- | The oldest value in the channel, parking while it is empty, or the
   reason there was none once `deadline` passes or `token` is cancelled.

   A value that is in the channel is received even when the deadline has
   passed, the token is cancelled or the channel is closed. Otherwise a
   closed channel is reported first, then cancellation, then the deadline.
   A receive that gives up takes nothing, and the next value goes to the
   task that waits after it.

   > Async.run (deferThen (new 1) (ch => deferThen (send ch 5) (_ => recvUntil ch Deadline.never CancelToken.never)))
   Received 5 -}
export
recvUntil : Channel a ->
  Deadline ->
  CancelToken ->
  Async <Clock | e> (RecvResult a)
recvUntil ch deadline token =
  recvWith
    (_ => giveUp RecvCancelled RecvTimedOut deadline token)
    [Deadline.wait deadline, CancelToken.wait token]
    ch

{- | Closes the channel: no more values go in, and every parked task wakes.

   Values already in the channel can still be received. A sender parked on
   the full channel wakes with the channel closed, and a receiver parked on
   the empty channel wakes with nothing to receive. Closing a closed channel
   does nothing. -}
export
close : Channel a -> Async e Unit
close ch = liftIO (_ => shut ch)

shut : Channel a -> Unit
shut (Channel _ _ closed senders receivers) =
  closed := True
  wakeAll senders
  wakeAll receivers

-- Why an operation that may give up must stop now, cancellation first.
giveUp : r -> r -> Deadline -> CancelToken -> <Clock> Option r
giveUp cancelled timedOut deadline token =
  if CancelToken.isCancelledNow token then
    Some cancelled
  else if Deadline.expiredNow deadline then
    Some timedOut
  else
    None

-- `send` with `stop` saying when to give up and `extra` the waits that wake
-- the task to ask it.
sendWith : (Unit -> <e> Option SendResult) ->
  List (Wait e) ->
  Channel a ->
  a ->
  Async e SendResult
sendWith stop extra ch x =
  checkpoint (deferThen (liftIO (_ => sendNow stop extra ch x)) identity)

sendNow : (Unit -> <e> Option SendResult) ->
  List (Wait e) ->
  Channel a ->
  a ->
  <e> Async e SendResult
sendNow stop extra (Channel cap queue closed senders receivers) x =
  if !closed then
    deferPure SendClosed
  else if offer cap queue receivers x then
    deferPure Sent
  else match stop ()
    Some given => deferPure given
    None =>
      let turn = newEvent ()
      let slot = Ref (Some x)
      join senders (Parked turn slot)
      onCancel
        (parkUntil
          (_ => isNone !slot)
          turn
          extra
          (_ =>
            sendSettled
              stop
              (Channel cap queue closed senders receivers)
              turn
              slot))
        (liftIO (_ => leaveUnlessWoken senders turn))

-- What a parked sender answers once it wakes, or `None` to park again.
sendSettled : (Unit -> <e> Option SendResult) ->
  Channel a ->
  Event ->
  Ref (Option a) ->
  <e> Option SendResult
sendSettled stop (Channel _ _ closed senders _) turn slot = match !slot
  None => Some Sent
  Some _ =>
    if !closed then
      Some SendClosed
    else do
      given <- stop ()
      let _ = leave senders turn
      pure given

-- `recv` with `stop` saying when to give up and `extra` the waits that wake
-- the task to ask it.
recvWith : (Unit -> <e> Option (RecvResult a)) ->
  List (Wait e) ->
  Channel a ->
  Async e (RecvResult a)
recvWith stop extra ch =
  checkpoint (deferThen (liftIO (_ => recvNow stop extra ch)) identity)

recvNow : (Unit -> <e> Option (RecvResult a)) ->
  List (Wait e) ->
  Channel a ->
  <e> Async e (RecvResult a)
recvNow stop extra (Channel cap queue closed senders receivers) =
  match takeOldest queue senders
    Some x => deferPure (Received x)
    None =>
      if !closed then
        deferPure RecvClosed
      else match stop ()
        Some given => deferPure given
        None =>
          let turn = newEvent ()
          let slot = Ref None
          join receivers (Parked turn slot)
          onCancel
            (parkUntil
              (_ => isSome !slot)
              turn
              extra
              (_ =>
                recvSettled
                  stop
                  (Channel cap queue closed senders receivers)
                  turn
                  slot))
            (liftIO (_ => leaveUnlessWoken receivers turn))

-- What a parked receiver answers once it wakes, or `None` to park again.
recvSettled : (Unit -> <e> Option (RecvResult a)) ->
  Channel a ->
  Event ->
  Ref (Option a) ->
  <e> Option (RecvResult a)
recvSettled stop (Channel _ _ closed _ receivers) turn slot = match !slot
  Some x => Some (Received x)
  None =>
    if !closed then
      Some RecvClosed
    else do
      given <- stop ()
      let _ = leave receivers turn
      pure given

-- Parks on `turn` and `extra` until `settle` has an answer.  The task keeps
-- its place in its line while it parks again.  `served` says whether the
-- other side has moved the task's value: a task cancelled here ends unless it
-- has, and its caller's hook takes it out of the line.  A channel that closed
-- under a cancelled task has not served it, so the task does not go on to
-- read the close as the end of the stream.
parkUntil : (Unit -> Bool) ->
  Event ->
  List (Wait e) ->
  (Unit -> <e> Option r) ->
  Async e r
parkUntil served turn extra settle = go ()
  where
    go _ = deferThen (awaitHandOff
      served
      (waitEvent turn :: extra)) (_ => deferThen (liftIO (_ =>
      settle ())) (seen => match seen
      Some r => deferPure r
      None => go ()))

-- Gives `x` to the first waiting receiver, or queues it when there is room.
-- `False` when the channel is full.
offer : Int -> Ref (D.Deque a) -> Line a -> a -> Bool
offer cap queue receivers x = match nextWaiting receivers
  Some (Parked turn slot) =>
    slot := Some x
    setEventInPlace turn
    True
  None =>
    if D.size !queue < cap then
      queue := D.pushBack x !queue
      True
    else
      False

-- Takes the oldest queued value and moves the first waiting sender's value
-- in behind it.
takeOldest : Ref (D.Deque a) -> Line a -> Option a
takeOldest queue senders = do
  (x, rest) <- D.popFront !queue
  let _ = queue := moveSenderIn senders rest
  pure x

-- `rest` with the value of the first waiting sender pushed on its back.
moveSenderIn : Line a -> D.Deque a -> D.Deque a
moveSenderIn senders rest = match nextWaiting senders
  Some (Parked turn slot) =>
    let held = !slot
    slot := None
    setEventInPlace turn
    pushSome held rest
  None => rest

pushSome : Option a -> D.Deque a -> D.Deque a
pushSome (Some x) q = D.pushBack x q
pushSome None q = q

-- Removes and answers the oldest task in the line that is still waiting.
nextWaiting : Line a -> Option (Parked a)
nextWaiting (Line waiting gaveUp) = match D.popFront !waiting
  None => None
  Some (Parked turn slot, rest) =>
    waiting := rest
    if isEventSet turn then
      gaveUp := !gaveUp - 1
      nextWaiting (Line waiting gaveUp)
    else
      Some (Parked turn slot)

join : Line a -> Parked a -> Unit
join (Line waiting _) p = waiting := D.pushBack p !waiting

-- Marks the task with `turn` as no longer waiting, and rebuilds the line once
-- half of it has given up.
leave : Line a -> Event -> Unit
leave (Line waiting gaveUp) turn =
  setEventInPlace turn
  gaveUp := !gaveUp + 1
  if !gaveUp * 2 > D.size !waiting then
    waiting := D.fromList (filter stillWaiting (toList !waiting))
    gaveUp := 0

-- For a task that ends in its wait.  One whose event is set is in no line:
-- the channel closed and emptied it.
leaveUnlessWoken : Line a -> Event -> Unit
leaveUnlessWoken line turn = if isEventSet turn then () else leave line turn

stillWaiting : Parked a -> Bool
stillWaiting (Parked turn _) = not (isEventSet turn)

wakeAll : Line a -> Unit
wakeAll (Line waiting gaveUp) =
  wakeEach (toList !waiting)
  waiting := D.fromList []
  gaveUp := 0

wakeEach : List (Parked a) -> Unit
wakeEach [] = ()
wakeEach ((Parked turn _) :: rest) =
  setEventInPlace turn
  wakeEach rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "Wait" false) (mem "awaitHandOff" false) (mem "checkpoint" false) (mem "isEventSet" false) (mem "liftIO" false) (mem "newEvent" false) (mem "onCancel" false) (mem "setEventInPlace" false) (mem "waitEvent" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseAlias ("deque") "D"))
(DData Private "Parked" ("a") ((variant "Parked" (ConPos (TyCon "Event") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) ())
(DData Private "Line" ("a") ((variant "Line" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "D.Deque") (TyApp (TyCon "Parked") (TyVar "a")))) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DData Abstract "Channel" ("a") ((variant "Channel" (ConPos (TyCon "Int") (TyApp (TyCon "Ref") (TyApp (TyCon "D.Deque") (TyVar "a"))) (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyCon "Line") (TyVar "a")) (TyApp (TyCon "Line") (TyVar "a"))))) ())
(DData Public "ChannelClosed" () ((variant "ChannelClosed" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ChannelClosed")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ChannelClosed") (PCon "ChannelClosed")) () (EVar "True"))))))
(DImpl true "Debug" ((TyCon "ChannelClosed")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ChannelClosed") () (ELit (LString "ChannelClosed")))))))
(DData Public "SendResult" () ((variant "Sent" (ConPos)) (variant "SendClosed" (ConPos)) (variant "SendTimedOut" (ConPos)) (variant "SendCancelled" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SendResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Sent") (PCon "Sent")) () (EVar "True")) (arm (PTuple (PCon "SendClosed") (PCon "SendClosed")) () (EVar "True")) (arm (PTuple (PCon "SendTimedOut") (PCon "SendTimedOut")) () (EVar "True")) (arm (PTuple (PCon "SendCancelled") (PCon "SendCancelled")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SendResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Sent") () (ELit (LString "Sent"))) (arm (PCon "SendClosed") () (ELit (LString "SendClosed"))) (arm (PCon "SendTimedOut") () (ELit (LString "SendTimedOut"))) (arm (PCon "SendCancelled") () (ELit (LString "SendCancelled")))))))
(DData Public "RecvResult" ("a") ((variant "Received" (ConPos (TyVar "a"))) (variant "RecvClosed" (ConPos)) (variant "RecvTimedOut" (ConPos)) (variant "RecvCancelled" (ConPos))) ())
(DImpl true "Eq" ((TyApp (TyCon "RecvResult") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Received" (PVar "$der$a0")) (PCon "Received" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "RecvClosed") (PCon "RecvClosed")) () (EVar "True")) (arm (PTuple (PCon "RecvTimedOut") (PCon "RecvTimedOut")) () (EVar "True")) (arm (PTuple (PCon "RecvCancelled") (PCon "RecvCancelled")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyApp (TyCon "RecvResult") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Received" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Received ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "RecvClosed") () (ELit (LString "RecvClosed"))) (arm (PCon "RecvTimedOut") () (ELit (LString "RecvTimedOut"))) (arm (PCon "RecvCancelled") () (ELit (LString "RecvCancelled")))))))
(DTypeSig true "new" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Channel") (TyVar "a")))))
(DFunDef false "new" ((PVar "n")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "fresh") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EVar "n"))))))
(DTypeSig false "fresh" (TyFun (TyCon "Int") (TyApp (TyCon "Channel") (TyVar "a"))))
(DFunDef false "fresh" ((PVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "Channel") (EVar "n")) (EApp (EVar "Ref") (EApp (EVar "D.fromList") (EListLit)))) (EApp (EVar "Ref") (EVar "False"))) (EApp (EVar "freshLine") (ELit LUnit))) (EApp (EVar "freshLine") (ELit LUnit))))
(DTypeSig false "freshLine" (TyFun (TyCon "Unit") (TyApp (TyCon "Line") (TyVar "a"))))
(DFunDef false "freshLine" (PWild) (EApp (EApp (EVar "Line") (EApp (EVar "Ref") (EApp (EVar "D.fromList") (EListLit)))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "send" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))))))
(DFunDef false "send" ((PVar "ch") (PVar "x")) (EApp (EApp (EVar "deferMap") (EVar "sentOrClosed")) (EApp (EApp (EApp (EApp (EVar "sendWith") (ELam (PWild) (EVar "None"))) (EListLit)) (EVar "ch")) (EVar "x"))))
(DTypeSig false "sentOrClosed" (TyFun (TyCon "SendResult") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))))
(DFunDef false "sentOrClosed" ((PCon "Sent")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "sentOrClosed" (PWild) (EApp (EVar "Err") (EVar "ChannelClosed")))
(DTypeSig true "recv" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "recv" ((PVar "ch")) (EApp (EApp (EVar "deferMap") (EVar "receivedValue")) (EApp (EApp (EApp (EVar "recvWith") (ELam (PWild) (EVar "None"))) (EListLit)) (EVar "ch"))))
(DTypeSig false "receivedValue" (TyFun (TyApp (TyCon "RecvResult") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "receivedValue" ((PCon "Received" (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "receivedValue" (PWild) (EVar "None"))
(DTypeSig true "sendUntil" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyVar "a") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "SendResult")))))))
(DFunDef false "sendUntil" ((PVar "ch") (PVar "x") (PVar "deadline") (PVar "token")) (EApp (EApp (EApp (EApp (EVar "sendWith") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "giveUp") (EVar "SendCancelled")) (EVar "SendTimedOut")) (EVar "deadline")) (EVar "token")))) (EListLit (EApp (EVar "Deadline.wait") (EVar "deadline")) (EApp (EVar "CancelToken.wait") (EVar "token")))) (EVar "ch")) (EVar "x")))
(DTypeSig true "recvUntil" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyApp (TyCon "RecvResult") (TyVar "a")))))))
(DFunDef false "recvUntil" ((PVar "ch") (PVar "deadline") (PVar "token")) (EApp (EApp (EApp (EVar "recvWith") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "giveUp") (EVar "RecvCancelled")) (EVar "RecvTimedOut")) (EVar "deadline")) (EVar "token")))) (EListLit (EApp (EVar "Deadline.wait") (EVar "deadline")) (EApp (EVar "CancelToken.wait") (EVar "token")))) (EVar "ch")))
(DTypeSig true "close" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "close" ((PVar "ch")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "shut") (EVar "ch")))))
(DTypeSig false "shut" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyCon "Unit")))
(DFunDef false "shut" ((PCon "Channel" PWild PWild (PVar "closed") (PVar "senders") (PVar "receivers"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "closed")) (EVar "True"))) (DoExpr (EApp (EVar "wakeAll") (EVar "senders"))) (DoExpr (EApp (EVar "wakeAll") (EVar "receivers")))))
(DTypeSig false "giveUp" (TyFun (TyVar "r") (TyFun (TyVar "r") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyEffect ("Clock") None (TyApp (TyCon "Option") (TyVar "r"))))))))
(DFunDef false "giveUp" ((PVar "cancelled") (PVar "timedOut") (PVar "deadline") (PVar "token")) (EIf (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")) (EApp (EVar "Some") (EVar "cancelled")) (EIf (EApp (EVar "Deadline.expiredNow") (EVar "deadline")) (EApp (EVar "Some") (EVar "timedOut")) (EVar "None"))))
(DTypeSig false "sendWith" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "SendResult")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "SendResult")))))))
(DFunDef false "sendWith" ((PVar "stop") (PVar "extra") (PVar "ch") (PVar "x")) (EApp (EVar "checkpoint") (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "sendNow") (EVar "stop")) (EVar "extra")) (EVar "ch")) (EVar "x"))))) (EVar "identity"))))
(DTypeSig false "sendNow" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "SendResult")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "SendResult"))))))))
(DFunDef false "sendNow" ((PVar "stop") (PVar "extra") (PCon "Channel" (PVar "cap") (PVar "queue") (PVar "closed") (PVar "senders") (PVar "receivers")) (PVar "x")) (EIf (EUnOp "!" (EVar "closed")) (EApp (EVar "deferPure") (EVar "SendClosed")) (EIf (EApp (EApp (EApp (EApp (EVar "offer") (EVar "cap")) (EVar "queue")) (EVar "receivers")) (EVar "x")) (EApp (EVar "deferPure") (EVar "Sent")) (EMatch (EApp (EVar "stop") (ELit LUnit)) (arm (PCon "Some" (PVar "given")) () (EApp (EVar "deferPure") (EVar "given"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "turn") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "slot") (EApp (EVar "Ref") (EApp (EVar "Some") (EVar "x")))) (DoExpr (EApp (EApp (EVar "join") (EVar "senders")) (EApp (EApp (EVar "Parked") (EVar "turn")) (EVar "slot")))) (DoExpr (EApp (EApp (EVar "onCancel") (EApp (EApp (EApp (EApp (EVar "parkUntil") (ELam (PWild) (EApp (EVar "isNone") (EUnOp "!" (EVar "slot"))))) (EVar "turn")) (EVar "extra")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "sendSettled") (EVar "stop")) (EApp (EApp (EApp (EApp (EApp (EVar "Channel") (EVar "cap")) (EVar "queue")) (EVar "closed")) (EVar "senders")) (EVar "receivers"))) (EVar "turn")) (EVar "slot"))))) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "leaveUnlessWoken") (EVar "senders")) (EVar "turn"))))))))))))
(DTypeSig false "sendSettled" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "SendResult")))) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "SendResult"))))))))
(DFunDef false "sendSettled" ((PVar "stop") (PCon "Channel" PWild PWild (PVar "closed") (PVar "senders") PWild) (PVar "turn") (PVar "slot")) (EMatch (EUnOp "!" (EVar "slot")) (arm (PCon "None") () (EApp (EVar "Some") (EVar "Sent"))) (arm (PCon "Some" PWild) () (EIf (EUnOp "!" (EVar "closed")) (EApp (EVar "Some") (EVar "SendClosed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stop") (ELit LUnit))) (ELam ((PVar "given")) (ELet false PWild (EApp (EApp (EVar "leave") (EVar "senders")) (EVar "turn")) (EApp (EVar "pure") (EVar "given")))))))))
(DTypeSig false "recvWith" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "RecvResult") (TyVar "a"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "RecvResult") (TyVar "a")))))))
(DFunDef false "recvWith" ((PVar "stop") (PVar "extra") (PVar "ch")) (EApp (EVar "checkpoint") (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EApp (EVar "recvNow") (EVar "stop")) (EVar "extra")) (EVar "ch"))))) (EVar "identity"))))
(DTypeSig false "recvNow" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "RecvResult") (TyVar "a"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "RecvResult") (TyVar "a"))))))))
(DFunDef false "recvNow" ((PVar "stop") (PVar "extra") (PCon "Channel" (PVar "cap") (PVar "queue") (PVar "closed") (PVar "senders") (PVar "receivers"))) (EMatch (EApp (EApp (EVar "takeOldest") (EVar "queue")) (EVar "senders")) (arm (PCon "Some" (PVar "x")) () (EApp (EVar "deferPure") (EApp (EVar "Received") (EVar "x")))) (arm (PCon "None") () (EIf (EUnOp "!" (EVar "closed")) (EApp (EVar "deferPure") (EVar "RecvClosed")) (EMatch (EApp (EVar "stop") (ELit LUnit)) (arm (PCon "Some" (PVar "given")) () (EApp (EVar "deferPure") (EVar "given"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "turn") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "slot") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (EApp (EApp (EVar "join") (EVar "receivers")) (EApp (EApp (EVar "Parked") (EVar "turn")) (EVar "slot")))) (DoExpr (EApp (EApp (EVar "onCancel") (EApp (EApp (EApp (EApp (EVar "parkUntil") (ELam (PWild) (EApp (EVar "isSome") (EUnOp "!" (EVar "slot"))))) (EVar "turn")) (EVar "extra")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "recvSettled") (EVar "stop")) (EApp (EApp (EApp (EApp (EApp (EVar "Channel") (EVar "cap")) (EVar "queue")) (EVar "closed")) (EVar "senders")) (EVar "receivers"))) (EVar "turn")) (EVar "slot"))))) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "leaveUnlessWoken") (EVar "receivers")) (EVar "turn")))))))))))))
(DTypeSig false "recvSettled" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "RecvResult") (TyVar "a"))))) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "RecvResult") (TyVar "a")))))))))
(DFunDef false "recvSettled" ((PVar "stop") (PCon "Channel" PWild PWild (PVar "closed") PWild (PVar "receivers")) (PVar "turn") (PVar "slot")) (EMatch (EUnOp "!" (EVar "slot")) (arm (PCon "Some" (PVar "x")) () (EApp (EVar "Some") (EApp (EVar "Received") (EVar "x")))) (arm (PCon "None") () (EIf (EUnOp "!" (EVar "closed")) (EApp (EVar "Some") (EVar "RecvClosed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stop") (ELit LUnit))) (ELam ((PVar "given")) (ELet false PWild (EApp (EApp (EVar "leave") (EVar "receivers")) (EVar "turn")) (EApp (EVar "pure") (EVar "given")))))))))
(DTypeSig false "parkUntil" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "r")))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "r")))))))
(DFunDef false "parkUntil" ((PVar "served") (PVar "turn") (PVar "extra") (PVar "settle")) (ELetGroup ((lgb "go" (clause (PWild) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "awaitHandOff") (EVar "served")) (EBinOp "::" (EApp (EVar "waitEvent") (EVar "turn")) (EVar "extra")))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "settle") (ELit LUnit))))) (ELam ((PVar "seen")) (EMatch (EVar "seen") (arm (PCon "Some" (PVar "r")) () (EApp (EVar "deferPure") (EVar "r"))) (arm (PCon "None") () (EApp (EVar "go") (ELit LUnit))))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "offer" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "D.Deque") (TyVar "a"))) (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyFun (TyVar "a") (TyCon "Bool"))))))
(DFunDef false "offer" ((PVar "cap") (PVar "queue") (PVar "receivers") (PVar "x")) (EMatch (EApp (EVar "nextWaiting") (EVar "receivers")) (arm (PCon "Some" (PCon "Parked" (PVar "turn") (PVar "slot"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EApp (EVar "Some") (EVar "x")))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "turn"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EIf (EBinOp "<" (EApp (EVar "D.size") (EUnOp "!" (EVar "queue"))) (EVar "cap")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "queue")) (EApp (EApp (EVar "D.pushBack") (EVar "x")) (EUnOp "!" (EVar "queue"))))) (DoExpr (EVar "True"))) (EVar "False")))))
(DTypeSig false "takeOldest" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "D.Deque") (TyVar "a"))) (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "takeOldest" ((PVar "queue") (PVar "senders")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "D.popFront") (EUnOp "!" (EVar "queue")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "x") (PVar "rest")) () (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "queue")) (EApp (EApp (EVar "moveSenderIn") (EVar "senders")) (EVar "rest"))) (EApp (EVar "pure") (EVar "x"))))))))
(DTypeSig false "moveSenderIn" (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyFun (TyApp (TyCon "D.Deque") (TyVar "a")) (TyApp (TyCon "D.Deque") (TyVar "a")))))
(DFunDef false "moveSenderIn" ((PVar "senders") (PVar "rest")) (EMatch (EApp (EVar "nextWaiting") (EVar "senders")) (arm (PCon "Some" (PCon "Parked" (PVar "turn") (PVar "slot"))) () (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "slot"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EVar "None"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "turn"))) (DoExpr (EApp (EApp (EVar "pushSome") (EVar "held")) (EVar "rest"))))) (arm (PCon "None") () (EVar "rest"))))
(DTypeSig false "pushSome" (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyFun (TyApp (TyCon "D.Deque") (TyVar "a")) (TyApp (TyCon "D.Deque") (TyVar "a")))))
(DFunDef false "pushSome" ((PCon "Some" (PVar "x")) (PVar "q")) (EApp (EApp (EVar "D.pushBack") (EVar "x")) (EVar "q")))
(DFunDef false "pushSome" ((PCon "None") (PVar "q")) (EVar "q"))
(DTypeSig false "nextWaiting" (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "Parked") (TyVar "a")))))
(DFunDef false "nextWaiting" ((PCon "Line" (PVar "waiting") (PVar "gaveUp"))) (EMatch (EApp (EVar "D.popFront") (EUnOp "!" (EVar "waiting"))) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PTuple (PCon "Parked" (PVar "turn") (PVar "slot")) (PVar "rest"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EVar "rest"))) (DoExpr (EIf (EApp (EVar "isEventSet") (EVar "turn")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (EBinOp "-" (EUnOp "!" (EVar "gaveUp")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "nextWaiting") (EApp (EApp (EVar "Line") (EVar "waiting")) (EVar "gaveUp"))))) (EApp (EVar "Some") (EApp (EApp (EVar "Parked") (EVar "turn")) (EVar "slot")))))))))
(DTypeSig false "join" (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyFun (TyApp (TyCon "Parked") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "join" ((PCon "Line" (PVar "waiting") PWild) (PVar "p")) (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EApp (EApp (EVar "D.pushBack") (EVar "p")) (EUnOp "!" (EVar "waiting")))))
(DTypeSig false "leave" (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyFun (TyCon "Event") (TyCon "Unit"))))
(DFunDef false "leave" ((PCon "Line" (PVar "waiting") (PVar "gaveUp")) (PVar "turn")) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "turn"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (EBinOp "+" (EUnOp "!" (EVar "gaveUp")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp ">" (EBinOp "*" (EUnOp "!" (EVar "gaveUp")) (ELit (LInt 2))) (EApp (EVar "D.size") (EUnOp "!" (EVar "waiting")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EApp (EVar "D.fromList") (EApp (EApp (EVar "filter") (EVar "stillWaiting")) (EApp (EVar "toList") (EUnOp "!" (EVar "waiting"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (ELit (LInt 0))))) (ELit LUnit)))))
(DTypeSig false "leaveUnlessWoken" (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyFun (TyCon "Event") (TyCon "Unit"))))
(DFunDef false "leaveUnlessWoken" ((PVar "line") (PVar "turn")) (EIf (EApp (EVar "isEventSet") (EVar "turn")) (ELit LUnit) (EApp (EApp (EVar "leave") (EVar "line")) (EVar "turn"))))
(DTypeSig false "stillWaiting" (TyFun (TyApp (TyCon "Parked") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "stillWaiting" ((PCon "Parked" (PVar "turn") PWild)) (EApp (EVar "not") (EApp (EVar "isEventSet") (EVar "turn"))))
(DTypeSig false "wakeAll" (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyCon "Unit")))
(DFunDef false "wakeAll" ((PCon "Line" (PVar "waiting") (PVar "gaveUp"))) (EBlock (DoExpr (EApp (EVar "wakeEach") (EApp (EVar "toList") (EUnOp "!" (EVar "waiting"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EApp (EVar "D.fromList") (EListLit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (ELit (LInt 0))))))
(DTypeSig false "wakeEach" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "a"))) (TyCon "Unit")))
(DFunDef false "wakeEach" ((PList)) (ELit LUnit))
(DFunDef false "wakeEach" ((PCons (PCon "Parked" (PVar "turn") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "turn"))) (DoExpr (EApp (EVar "wakeEach") (EVar "rest")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "Wait" false) (mem "awaitHandOff" false) (mem "checkpoint" false) (mem "isEventSet" false) (mem "liftIO" false) (mem "newEvent" false) (mem "onCancel" false) (mem "setEventInPlace" false) (mem "waitEvent" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseAlias ("deque") "D"))
(DData Private "Parked" ("a") ((variant "Parked" (ConPos (TyCon "Event") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) ())
(DData Private "Line" ("a") ((variant "Line" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "D.Deque") (TyApp (TyCon "Parked") (TyVar "a")))) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DData Abstract "Channel" ("a") ((variant "Channel" (ConPos (TyCon "Int") (TyApp (TyCon "Ref") (TyApp (TyCon "D.Deque") (TyVar "a"))) (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyCon "Line") (TyVar "a")) (TyApp (TyCon "Line") (TyVar "a"))))) ())
(DData Public "ChannelClosed" () ((variant "ChannelClosed" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ChannelClosed")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ChannelClosed") (PCon "ChannelClosed")) () (EVar "True"))))))
(DImpl true "Debug" ((TyCon "ChannelClosed")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ChannelClosed") () (ELit (LString "ChannelClosed")))))))
(DData Public "SendResult" () ((variant "Sent" (ConPos)) (variant "SendClosed" (ConPos)) (variant "SendTimedOut" (ConPos)) (variant "SendCancelled" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SendResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Sent") (PCon "Sent")) () (EVar "True")) (arm (PTuple (PCon "SendClosed") (PCon "SendClosed")) () (EVar "True")) (arm (PTuple (PCon "SendTimedOut") (PCon "SendTimedOut")) () (EVar "True")) (arm (PTuple (PCon "SendCancelled") (PCon "SendCancelled")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SendResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Sent") () (ELit (LString "Sent"))) (arm (PCon "SendClosed") () (ELit (LString "SendClosed"))) (arm (PCon "SendTimedOut") () (ELit (LString "SendTimedOut"))) (arm (PCon "SendCancelled") () (ELit (LString "SendCancelled")))))))
(DData Public "RecvResult" ("a") ((variant "Received" (ConPos (TyVar "a"))) (variant "RecvClosed" (ConPos)) (variant "RecvTimedOut" (ConPos)) (variant "RecvCancelled" (ConPos))) ())
(DImpl true "Eq" ((TyApp (TyCon "RecvResult") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Received" (PVar "$der$a0")) (PCon "Received" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "RecvClosed") (PCon "RecvClosed")) () (EVar "True")) (arm (PTuple (PCon "RecvTimedOut") (PCon "RecvTimedOut")) () (EVar "True")) (arm (PTuple (PCon "RecvCancelled") (PCon "RecvCancelled")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyApp (TyCon "RecvResult") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Received" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Received ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "RecvClosed") () (ELit (LString "RecvClosed"))) (arm (PCon "RecvTimedOut") () (ELit (LString "RecvTimedOut"))) (arm (PCon "RecvCancelled") () (ELit (LString "RecvCancelled")))))))
(DTypeSig true "new" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Channel") (TyVar "a")))))
(DFunDef false "new" ((PVar "n")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "fresh") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EVar "n"))))))
(DTypeSig false "fresh" (TyFun (TyCon "Int") (TyApp (TyCon "Channel") (TyVar "a"))))
(DFunDef false "fresh" ((PVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "Channel") (EVar "n")) (EApp (EVar "Ref") (EApp (EVar "D.fromList") (EListLit)))) (EApp (EVar "Ref") (EVar "False"))) (EApp (EVar "freshLine") (ELit LUnit))) (EApp (EVar "freshLine") (ELit LUnit))))
(DTypeSig false "freshLine" (TyFun (TyCon "Unit") (TyApp (TyCon "Line") (TyVar "a"))))
(DFunDef false "freshLine" (PWild) (EApp (EApp (EVar "Line") (EApp (EVar "Ref") (EApp (EVar "D.fromList") (EListLit)))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "send" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))))))
(DFunDef false "send" ((PVar "ch") (PVar "x")) (EApp (EApp (EMethodRef "deferMap") (EVar "sentOrClosed")) (EApp (EApp (EApp (EApp (EVar "sendWith") (ELam (PWild) (EVar "None"))) (EListLit)) (EVar "ch")) (EVar "x"))))
(DTypeSig false "sentOrClosed" (TyFun (TyCon "SendResult") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))))
(DFunDef false "sentOrClosed" ((PCon "Sent")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "sentOrClosed" (PWild) (EApp (EVar "Err") (EVar "ChannelClosed")))
(DTypeSig true "recv" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "recv" ((PVar "ch")) (EApp (EApp (EMethodRef "deferMap") (EVar "receivedValue")) (EApp (EApp (EApp (EVar "recvWith") (ELam (PWild) (EVar "None"))) (EListLit)) (EVar "ch"))))
(DTypeSig false "receivedValue" (TyFun (TyApp (TyCon "RecvResult") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "receivedValue" ((PCon "Received" (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "receivedValue" (PWild) (EVar "None"))
(DTypeSig true "sendUntil" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyVar "a") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "SendResult")))))))
(DFunDef false "sendUntil" ((PVar "ch") (PVar "x") (PVar "deadline") (PVar "token")) (EApp (EApp (EApp (EApp (EVar "sendWith") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "giveUp") (EVar "SendCancelled")) (EVar "SendTimedOut")) (EVar "deadline")) (EVar "token")))) (EListLit (EApp (EVar "Deadline.wait") (EVar "deadline")) (EApp (EVar "CancelToken.wait") (EVar "token")))) (EVar "ch")) (EVar "x")))
(DTypeSig true "recvUntil" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyApp (TyCon "RecvResult") (TyVar "a")))))))
(DFunDef false "recvUntil" ((PVar "ch") (PVar "deadline") (PVar "token")) (EApp (EApp (EApp (EVar "recvWith") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "giveUp") (EVar "RecvCancelled")) (EVar "RecvTimedOut")) (EVar "deadline")) (EVar "token")))) (EListLit (EApp (EVar "Deadline.wait") (EVar "deadline")) (EApp (EVar "CancelToken.wait") (EVar "token")))) (EVar "ch")))
(DTypeSig true "close" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "close" ((PVar "ch")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "shut") (EVar "ch")))))
(DTypeSig false "shut" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyCon "Unit")))
(DFunDef false "shut" ((PCon "Channel" PWild PWild (PVar "closed") (PVar "senders") (PVar "receivers"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "closed")) (EVar "True"))) (DoExpr (EApp (EVar "wakeAll") (EVar "senders"))) (DoExpr (EApp (EVar "wakeAll") (EVar "receivers")))))
(DTypeSig false "giveUp" (TyFun (TyVar "r") (TyFun (TyVar "r") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyEffect ("Clock") None (TyApp (TyCon "Option") (TyVar "r"))))))))
(DFunDef false "giveUp" ((PVar "cancelled") (PVar "timedOut") (PVar "deadline") (PVar "token")) (EIf (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")) (EApp (EVar "Some") (EVar "cancelled")) (EIf (EApp (EVar "Deadline.expiredNow") (EVar "deadline")) (EApp (EVar "Some") (EVar "timedOut")) (EVar "None"))))
(DTypeSig false "sendWith" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "SendResult")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "SendResult")))))))
(DFunDef false "sendWith" ((PVar "stop") (PVar "extra") (PVar "ch") (PVar "x")) (EApp (EVar "checkpoint") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "sendNow") (EVar "stop")) (EVar "extra")) (EVar "ch")) (EVar "x"))))) (EVar "identity"))))
(DTypeSig false "sendNow" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "SendResult")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "SendResult"))))))))
(DFunDef false "sendNow" ((PVar "stop") (PVar "extra") (PCon "Channel" (PVar "cap") (PVar "queue") (PVar "closed") (PVar "senders") (PVar "receivers")) (PVar "x")) (EIf (EUnOp "!" (EVar "closed")) (EApp (EMethodRef "deferPure") (EVar "SendClosed")) (EIf (EApp (EApp (EApp (EApp (EVar "offer") (EVar "cap")) (EVar "queue")) (EVar "receivers")) (EVar "x")) (EApp (EMethodRef "deferPure") (EVar "Sent")) (EMatch (EApp (EVar "stop") (ELit LUnit)) (arm (PCon "Some" (PVar "given")) () (EApp (EMethodRef "deferPure") (EVar "given"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "turn") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "slot") (EApp (EVar "Ref") (EApp (EVar "Some") (EVar "x")))) (DoExpr (EApp (EApp (EVar "join") (EVar "senders")) (EApp (EApp (EVar "Parked") (EVar "turn")) (EVar "slot")))) (DoExpr (EApp (EApp (EVar "onCancel") (EApp (EApp (EApp (EApp (EVar "parkUntil") (ELam (PWild) (EApp (EVar "isNone") (EUnOp "!" (EVar "slot"))))) (EVar "turn")) (EVar "extra")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "sendSettled") (EVar "stop")) (EApp (EApp (EApp (EApp (EApp (EVar "Channel") (EVar "cap")) (EVar "queue")) (EVar "closed")) (EVar "senders")) (EVar "receivers"))) (EVar "turn")) (EVar "slot"))))) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "leaveUnlessWoken") (EVar "senders")) (EVar "turn"))))))))))))
(DTypeSig false "sendSettled" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "SendResult")))) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "SendResult"))))))))
(DFunDef false "sendSettled" ((PVar "stop") (PCon "Channel" PWild PWild (PVar "closed") (PVar "senders") PWild) (PVar "turn") (PVar "slot")) (EMatch (EUnOp "!" (EVar "slot")) (arm (PCon "None") () (EApp (EVar "Some") (EVar "Sent"))) (arm (PCon "Some" PWild) () (EIf (EUnOp "!" (EVar "closed")) (EApp (EVar "Some") (EVar "SendClosed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stop") (ELit LUnit))) (ELam ((PVar "given")) (ELet false PWild (EApp (EApp (EVar "leave") (EVar "senders")) (EVar "turn")) (EApp (EMethodRef "pure") (EVar "given")))))))))
(DTypeSig false "recvWith" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "RecvResult") (TyVar "a"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "RecvResult") (TyVar "a")))))))
(DFunDef false "recvWith" ((PVar "stop") (PVar "extra") (PVar "ch")) (EApp (EVar "checkpoint") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EApp (EVar "recvNow") (EVar "stop")) (EVar "extra")) (EVar "ch"))))) (EVar "identity"))))
(DTypeSig false "recvNow" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "RecvResult") (TyVar "a"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "RecvResult") (TyVar "a"))))))))
(DFunDef false "recvNow" ((PVar "stop") (PVar "extra") (PCon "Channel" (PVar "cap") (PVar "queue") (PVar "closed") (PVar "senders") (PVar "receivers"))) (EMatch (EApp (EApp (EVar "takeOldest") (EVar "queue")) (EVar "senders")) (arm (PCon "Some" (PVar "x")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Received") (EVar "x")))) (arm (PCon "None") () (EIf (EUnOp "!" (EVar "closed")) (EApp (EMethodRef "deferPure") (EVar "RecvClosed")) (EMatch (EApp (EVar "stop") (ELit LUnit)) (arm (PCon "Some" (PVar "given")) () (EApp (EMethodRef "deferPure") (EVar "given"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "turn") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "slot") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (EApp (EApp (EVar "join") (EVar "receivers")) (EApp (EApp (EVar "Parked") (EVar "turn")) (EVar "slot")))) (DoExpr (EApp (EApp (EVar "onCancel") (EApp (EApp (EApp (EApp (EVar "parkUntil") (ELam (PWild) (EApp (EVar "isSome") (EUnOp "!" (EVar "slot"))))) (EVar "turn")) (EVar "extra")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "recvSettled") (EVar "stop")) (EApp (EApp (EApp (EApp (EApp (EVar "Channel") (EVar "cap")) (EVar "queue")) (EVar "closed")) (EVar "senders")) (EVar "receivers"))) (EVar "turn")) (EVar "slot"))))) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "leaveUnlessWoken") (EVar "receivers")) (EVar "turn")))))))))))))
(DTypeSig false "recvSettled" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "RecvResult") (TyVar "a"))))) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "RecvResult") (TyVar "a")))))))))
(DFunDef false "recvSettled" ((PVar "stop") (PCon "Channel" PWild PWild (PVar "closed") PWild (PVar "receivers")) (PVar "turn") (PVar "slot")) (EMatch (EUnOp "!" (EVar "slot")) (arm (PCon "Some" (PVar "x")) () (EApp (EVar "Some") (EApp (EVar "Received") (EVar "x")))) (arm (PCon "None") () (EIf (EUnOp "!" (EVar "closed")) (EApp (EVar "Some") (EVar "RecvClosed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stop") (ELit LUnit))) (ELam ((PVar "given")) (ELet false PWild (EApp (EApp (EVar "leave") (EVar "receivers")) (EVar "turn")) (EApp (EMethodRef "pure") (EVar "given")))))))))
(DTypeSig false "parkUntil" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "r")))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "r")))))))
(DFunDef false "parkUntil" ((PVar "served") (PVar "turn") (PVar "extra") (PVar "settle")) (ELetGroup ((lgb "go" (clause (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "awaitHandOff") (EVar "served")) (EBinOp "::" (EApp (EVar "waitEvent") (EVar "turn")) (EVar "extra")))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "settle") (ELit LUnit))))) (ELam ((PVar "seen")) (EMatch (EVar "seen") (arm (PCon "Some" (PVar "r")) () (EApp (EMethodRef "deferPure") (EVar "r"))) (arm (PCon "None") () (EApp (EVar "go") (ELit LUnit))))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "offer" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "D.Deque") (TyVar "a"))) (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyFun (TyVar "a") (TyCon "Bool"))))))
(DFunDef false "offer" ((PVar "cap") (PVar "queue") (PVar "receivers") (PVar "x")) (EMatch (EApp (EVar "nextWaiting") (EVar "receivers")) (arm (PCon "Some" (PCon "Parked" (PVar "turn") (PVar "slot"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EApp (EVar "Some") (EVar "x")))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "turn"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EIf (EBinOp "<" (EApp (EVar "D.size") (EUnOp "!" (EVar "queue"))) (EVar "cap")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "queue")) (EApp (EApp (EVar "D.pushBack") (EVar "x")) (EUnOp "!" (EVar "queue"))))) (DoExpr (EVar "True"))) (EVar "False")))))
(DTypeSig false "takeOldest" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "D.Deque") (TyVar "a"))) (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "takeOldest" ((PVar "queue") (PVar "senders")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "D.popFront") (EUnOp "!" (EVar "queue")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "x") (PVar "rest")) () (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "queue")) (EApp (EApp (EVar "moveSenderIn") (EVar "senders")) (EVar "rest"))) (EApp (EMethodRef "pure") (EVar "x"))))))))
(DTypeSig false "moveSenderIn" (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyFun (TyApp (TyCon "D.Deque") (TyVar "a")) (TyApp (TyCon "D.Deque") (TyVar "a")))))
(DFunDef false "moveSenderIn" ((PVar "senders") (PVar "rest")) (EMatch (EApp (EVar "nextWaiting") (EVar "senders")) (arm (PCon "Some" (PCon "Parked" (PVar "turn") (PVar "slot"))) () (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "slot"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EVar "None"))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "turn"))) (DoExpr (EApp (EApp (EVar "pushSome") (EVar "held")) (EVar "rest"))))) (arm (PCon "None") () (EVar "rest"))))
(DTypeSig false "pushSome" (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyFun (TyApp (TyCon "D.Deque") (TyVar "a")) (TyApp (TyCon "D.Deque") (TyVar "a")))))
(DFunDef false "pushSome" ((PCon "Some" (PVar "x")) (PVar "q")) (EApp (EApp (EVar "D.pushBack") (EVar "x")) (EVar "q")))
(DFunDef false "pushSome" ((PCon "None") (PVar "q")) (EVar "q"))
(DTypeSig false "nextWaiting" (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "Parked") (TyVar "a")))))
(DFunDef false "nextWaiting" ((PCon "Line" (PVar "waiting") (PVar "gaveUp"))) (EMatch (EApp (EVar "D.popFront") (EUnOp "!" (EVar "waiting"))) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PTuple (PCon "Parked" (PVar "turn") (PVar "slot")) (PVar "rest"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EVar "rest"))) (DoExpr (EIf (EApp (EVar "isEventSet") (EVar "turn")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (EBinOp "-" (EUnOp "!" (EVar "gaveUp")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "nextWaiting") (EApp (EApp (EVar "Line") (EVar "waiting")) (EVar "gaveUp"))))) (EApp (EVar "Some") (EApp (EApp (EVar "Parked") (EVar "turn")) (EVar "slot")))))))))
(DTypeSig false "join" (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyFun (TyApp (TyCon "Parked") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "join" ((PCon "Line" (PVar "waiting") PWild) (PVar "p")) (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EApp (EApp (EVar "D.pushBack") (EVar "p")) (EUnOp "!" (EVar "waiting")))))
(DTypeSig false "leave" (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyFun (TyCon "Event") (TyCon "Unit"))))
(DFunDef false "leave" ((PCon "Line" (PVar "waiting") (PVar "gaveUp")) (PVar "turn")) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "turn"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (EBinOp "+" (EUnOp "!" (EVar "gaveUp")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp ">" (EBinOp "*" (EUnOp "!" (EVar "gaveUp")) (ELit (LInt 2))) (EApp (EVar "D.size") (EUnOp "!" (EVar "waiting")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EApp (EVar "D.fromList") (EApp (EApp (EMethodRef "filter") (EVar "stillWaiting")) (EApp (EMethodRef "toList") (EUnOp "!" (EVar "waiting"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (ELit (LInt 0))))) (ELit LUnit)))))
(DTypeSig false "leaveUnlessWoken" (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyFun (TyCon "Event") (TyCon "Unit"))))
(DFunDef false "leaveUnlessWoken" ((PVar "line") (PVar "turn")) (EIf (EApp (EVar "isEventSet") (EVar "turn")) (ELit LUnit) (EApp (EApp (EVar "leave") (EVar "line")) (EVar "turn"))))
(DTypeSig false "stillWaiting" (TyFun (TyApp (TyCon "Parked") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "stillWaiting" ((PCon "Parked" (PVar "turn") PWild)) (EApp (EVar "not") (EApp (EVar "isEventSet") (EVar "turn"))))
(DTypeSig false "wakeAll" (TyFun (TyApp (TyCon "Line") (TyVar "a")) (TyCon "Unit")))
(DFunDef false "wakeAll" ((PCon "Line" (PVar "waiting") (PVar "gaveUp"))) (EBlock (DoExpr (EApp (EVar "wakeEach") (EApp (EMethodRef "toList") (EUnOp "!" (EVar "waiting"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EApp (EVar "D.fromList") (EListLit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (ELit (LInt 0))))))
(DTypeSig false "wakeEach" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "a"))) (TyCon "Unit")))
(DFunDef false "wakeEach" ((PList)) (ELit LUnit))
(DFunDef false "wakeEach" ((PCons (PCon "Parked" (PVar "turn") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "turn"))) (DoExpr (EApp (EVar "wakeEach") (EVar "rest")))))
