# META
source_lines=547
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/async/channel.mdk`.
--
-- Order is read through `Ref`s that tasks write as they go, not through
-- timing: a task that yields a few more times than another reaches the
-- channel later on every run, because the scheduler takes turns in a fixed
-- order.  Only the deadline tests sleep, and they leave wide margins.

import async.{Async, liftIO, run, sleep, yield}
import async.cancel_token.{CancelToken}
import async.channel.{
  Channel(..), ChannelClosed(..), Line(..), RecvResult(..), SendResult(..)
}
import async.deadline.{Deadline}
import async.scope.{Scope, scope}
import list.{lookup, reverse, sort, sortOn}
import time.duration.{millis}
import test.{expectAll, expectAtMost, expectEqual, expectNotEqual}

-- # Helpers

yieldTimes : Int -> Async e Unit
yieldTimes n =
  if n <= 0 then deferPure () else deferThen yield (_ => yieldTimes (n - 1))

note : Ref (List a) -> a -> Async e Unit
note log x = liftIO (_ => log := x :: !log)

spawnEach : Scope -> List (Async e Unit) -> Async e Unit
spawnEach _ [] = deferPure ()
spawnEach owner (t :: rest) =
  deferThen (Scope.spawn owner t) (_ => spawnEach owner rest)

sendAll : Channel a -> List a -> Async e Unit
sendAll _ [] = deferPure ()
sendAll ch (x :: rest) = deferThen (Channel.send ch x) (_ => sendAll ch rest)

-- Receives `n` times, oldest answer first.
recvTimes : Int -> Channel a -> Async e (List (Option a))
recvTimes n ch = recvTimesOnto [] n ch

recvTimesOnto : List (Option a) -> Int -> Channel a -> Async e (List (Option a))
recvTimesOnto acc n ch =
  if n <= 0 then
    deferPure (reverse acc)
  else
    deferThen (Channel.recv ch) (got => recvTimesOnto (got :: acc) (n - 1) ch)

-- Receives until the channel is closed and empty.
drain : Channel a -> Async e (List a)
drain ch = drainOnto [] ch

drainOnto : List a -> Channel a -> Async e (List a)
drainOnto acc ch = deferThen (Channel.recv ch) (got => match got
  Some x => drainOnto (x :: acc) ch
  None => deferPure (reverse acc))

cancelledToken : Unit -> Async e CancelToken
cancelledToken _ = deferThen (CancelToken.new
  ()) (token => deferThen (CancelToken.cancel token) (_ => deferPure token))

-- A deadline that passed a second ago.
passed : Unit -> Async <Clock | e> Deadline
passed _ = Deadline.after (millis (-1000))

-- # Order and capacity

test "values come out in the order they were sent" =
  let prog : Async <> (List (Option Int)) = defer
    ch <- Channel.new 3
    _ <- sendAll ch [1, 2, 3]
    recvTimes 3 ch
  expectEqual [Some 1, Some 2, Some 3] (run prog)

test "a channel refills as it is emptied, keeping the order" =
  let prog : Async <> (List Int) = scope (owner => defer
    ch <- Channel.new 2
    _ <- Scope.spawn
      owner
      (deferThen (sendAll ch [1..=20]) (_ => Channel.close ch))
    drain ch)
  expectEqual [1..=20] (run prog)

-- How many values a channel of capacity `n` takes before a send would park:
-- the sends after the first that fit give up at once on a cancelled token.
roomOf : Int -> <Clock> List SendResult
roomOf n =
  let prog : Async <Clock> (List SendResult) = defer
    ch <- Channel.new n
    token <- cancelledToken ()
    a <- Channel.sendUntil ch 1 Deadline.never token
    b <- Channel.sendUntil ch 2 Deadline.never token
    c <- Channel.sendUntil ch 3 Deadline.never token
    deferPure [a, b, c]
  run prog

test "a capacity below 1 is taken as 1" = expectAll [
  expectEqual [Sent, SendCancelled, SendCancelled] (roomOf 1),
  expectEqual [Sent, SendCancelled, SendCancelled] (roomOf 0),
  expectEqual [Sent, SendCancelled, SendCancelled] (roomOf (-5)),
  expectEqual [Sent, Sent, SendCancelled] (roomOf 2),
]

test "a send on a full channel parks until a receiver takes a value" =
  let log = Ref []
  let prog : Async <> (List Int, Option Int, List Int, Option Int) = scope
    (owner => defer
      ch <- Channel.new 1
      _ <- Scope.spawn owner (defer
        _ <- Channel.send ch 1
        _ <- note log 1
        _ <- Channel.send ch 2
        note log 2)
      _ <- yieldTimes 20
      let before = reverse !log
      first <- Channel.recv ch
      _ <- yieldTimes 20
      let after = reverse !log
      second <- Channel.recv ch
      deferPure (before, first, after, second))
  expectEqual ([1], Some 1, [1, 2], Some 2) (run prog)

-- A task that yields `delay` times, notes that it is about to send, then sends
-- `k`.
arriveAndSend : Channel Int -> Ref (List Int) -> (Int, Int) -> Async e Unit
arriveAndSend ch arrived (k, delay) = defer
  _ <- yieldTimes delay
  _ <- note arrived k
  _ <- Channel.send ch k
  deferPure ()

-- Senders given as (value, turns before sending) on a full channel of one:
-- the order they arrived, and every value received afterwards.
sendersServed : List (Int, Int) -> (List Int, List (Option Int))
sendersServed specs =
  let arrived = Ref []
  let prog : Async <> (List (Option Int)) = scope (owner => defer
    ch <- Channel.new 1
    _ <- Channel.send ch 0
    _ <- spawnEach owner (map (s => arriveAndSend ch arrived s) specs)
    _ <- yieldTimes 40
    recvTimes (length specs + 1) ch)
  let got = run prog
  (reverse !arrived, got)

test "senders waiting on a full channel are served in the order they arrived" =
  let (arrived, got) = sendersServed [(1, 4), (2, 0), (3, 8), (4, 2)]
  expectAll [
    expectEqual [1, 2, 3, 4] (sort arrived),
    expectNotEqual [1, 2, 3, 4] arrived,
    expectEqual (Some 0 :: map Some arrived) got,
  ]

-- A task that yields `delay` times, notes that it is about to receive, then
-- receives and notes what it got.
arriveAndRecv : Channel Int ->
  Ref (List Int) ->
  Ref (List (Int, Option Int)) ->
  (Int, Int) ->
  Async e Unit
arriveAndRecv ch arrived received (k, delay) = defer
  _ <- yieldTimes delay
  _ <- note arrived k
  got <- Channel.recv ch
  note received (k, got)

test "receivers waiting on an empty channel are served in the order they arrived" =
  let arrived = Ref []
  let received = Ref []
  let specs = [(1, 6), (2, 0), (3, 2), (4, 10)]
  let prog : Async <> Unit = scope (owner => defer
    ch <- Channel.new 2
    _ <- spawnEach owner (map (s => arriveAndRecv ch arrived received s) specs)
    _ <- yieldTimes 40
    sendAll ch [10, 20, 30, 40])
  let _ = run prog
  let order = reverse !arrived
  expectAll [
    expectEqual [1, 2, 3, 4] (sort order),
    expectNotEqual [1, 2, 3, 4] order,
    expectEqual
      [Some (Some 10), Some (Some 20), Some (Some 30), Some (Some 40)]
      (map (k => lookup k !received) order),
  ]

test "a receiver arriving while others wait does not take a value first" =
  let received = Ref []
  let prog : Async <> Unit = scope (owner => defer
    ch <- Channel.new 1
    _ <- Scope.spawn
      owner
      (deferThen (Channel.recv ch) (got => note received (1, got)))
    _ <- yieldTimes 10
    _ <- Scope.spawn owner (deferThen (yieldTimes 10) (_ => Channel.close ch))
    _ <- Channel.send ch 10
    got <- Channel.recv ch
    note received (2, got))
  let _ = run prog
  expectEqual [(1, Some 10), (2, None)] (sort !received)

test "many senders and many receivers move every value exactly once" =
  let received = Ref []
  let prog : Async <> Unit = scope (owner => defer
    ch <- Channel.new 2
    done <- Channel.new 3
    _ <- spawnEach
      owner
      (map
        (k => deferThen (sendAll
          ch
          [k * 100..=k * 100 + 19]) (_ => deferThen (Channel.send done k) (_ =>
          deferPure ())))
        [1, 2, 3])
    _ <- spawnEach
      owner
      (map
        (_ => deferThen (drain ch) (got => liftIO (_ =>
          received := got ++ !received)))
        [1, 2, 3])
    _ <- recvTimes 3 done
    Channel.close ch)
  let _ = run prog
  expectEqual
    (sort ([100..=119] ++ [200..=219] ++ [300..=319]))
    (sort !received)

prop "one producer's values arrive complete and in order through any capacity from 1 to 8" (xs : List Int) (k : Int) =
  let capacity = abs k % 8 + 1
  let prog : Async <> (List Int) = scope (owner => defer
    ch <- Channel.new capacity
    _ <- Scope.spawn owner (deferThen (sendAll ch xs) (_ => Channel.close ch))
    drain ch)
  run prog == xs

-- # Closing

test "a closed channel still delivers its queued values, then None" =
  let prog : Async <> (List (Option Int)) = defer
    ch <- Channel.new 3
    _ <- sendAll ch [1, 2]
    _ <- Channel.close ch
    recvTimes 4 ch
  expectEqual [Some 1, Some 2, None, None] (run prog)

test "a send after close is refused and leaves nothing in the channel" =
  let prog : Async <> (Result ChannelClosed Unit, Option Int) = defer
    ch <- Channel.new 3
    _ <- Channel.close ch
    sent <- Channel.send ch 1
    got <- Channel.recv ch
    deferPure (sent, got)
  expectEqual (Err ChannelClosed, None) (run prog)

test "a sender parked on a full channel wakes refused when the channel closes" =
  let outcome = Ref []
  let prog : Async <> (List (Option Int)) = scope (owner => defer
    ch <- Channel.new 1
    _ <- Channel.send ch 1
    _ <- Scope.spawn
      owner
      (deferThen (Channel.send ch 2) (sent => note outcome sent))
    _ <- yieldTimes 10
    _ <- Channel.close ch
    recvTimes 2 ch)
  let got = run prog
  expectAll [
    expectEqual [Some 1, None] got,
    expectEqual [Err ChannelClosed] !outcome,
  ]

test "a receiver parked on an empty channel wakes with None when the channel closes" =
  let outcome = Ref []
  let prog : Async <> Unit = scope (owner => defer
    ch <- Channel.new 1
    _ <- Scope.spawn
      owner
      (deferThen (Channel.recv ch) (got => note outcome got))
    _ <- yieldTimes 10
    Channel.close ch)
  let _ = run prog
  expectEqual [None : Option Int] !outcome

test "closing twice is harmless" =
  let prog : Async <> (Result ChannelClosed Unit, List (Option Int)) = defer
    ch <- Channel.new 2
    _ <- Channel.send ch 1
    _ <- Channel.close ch
    _ <- Channel.close ch
    sent <- Channel.send ch 2
    got <- recvTimes 2 ch
    deferPure (sent, got)
  expectEqual (Err ChannelClosed, [Some 1, None]) (run prog)

-- # sendUntil

test "sendUntil answers Sent when there is room" =
  let prog : Async <Clock> (SendResult, Option Int) = defer
    ch <- Channel.new 1
    sent <- Channel.sendUntil ch 1 Deadline.never CancelToken.never
    got <- Channel.recv ch
    deferPure (sent, got)
  expectEqual (Sent, Some 1) (run prog)

test "sendUntil answers SendClosed on a closed channel" =
  let prog : Async <Clock> SendResult = defer
    ch <- Channel.new 1
    _ <- Channel.close ch
    Channel.sendUntil ch 1 Deadline.never CancelToken.never
  expectEqual SendClosed (run prog)

test "sendUntil answers SendTimedOut when the channel stays full past the deadline" =
  let prog : Async <Clock> (SendResult, List (Option Int)) = defer
    ch <- Channel.new 1
    _ <- Channel.send ch 1
    deadline <- Deadline.after (millis 10)
    sent <- Channel.sendUntil ch 2 deadline CancelToken.never
    _ <- Channel.close ch
    got <- recvTimes 2 ch
    deferPure (sent, got)
  expectEqual (SendTimedOut, [Some 1, None]) (run prog)

test "sendUntil answers SendCancelled when another task cancels while it waits" =
  let prog : Async <Clock> SendResult = scope (owner => defer
    ch <- Channel.new 1
    _ <- Channel.send ch 1
    token <- CancelToken.new ()
    _ <- Scope.spawn
      owner
      (deferThen (yieldTimes 10) (_ => CancelToken.cancel token))
    Channel.sendUntil ch 2 Deadline.never token)
  expectEqual SendCancelled (run prog)

test "sendUntil sends a value that fits even when cancelled and past the deadline" =
  let prog : Async <Clock> SendResult = defer
    ch <- Channel.new 1
    token <- cancelledToken ()
    deadline <- passed ()
    Channel.sendUntil ch 1 deadline token
  expectEqual Sent (run prog)

test "sendUntil reports a closed channel before cancellation, and cancellation before the deadline" =
  let prog : Async <Clock> (SendResult, SendResult) = defer
    closed <- Channel.new 1
    _ <- Channel.close closed
    full <- Channel.new 1
    _ <- Channel.send full 0
    token <- cancelledToken ()
    deadline <- passed ()
    a <- Channel.sendUntil closed 1 deadline token
    b <- Channel.sendUntil full 1 deadline token
    deferPure (a, b)
  expectEqual (SendClosed, SendCancelled) (run prog)

-- # recvUntil

test "recvUntil answers Received with the oldest value" =
  let prog : Async <Clock> (RecvResult Int) = defer
    ch <- Channel.new 2
    _ <- sendAll ch [1, 2]
    Channel.recvUntil ch Deadline.never CancelToken.never
  expectEqual (Received 1) (run prog)

test "recvUntil answers RecvClosed on a closed, empty channel" =
  let prog : Async <Clock> (RecvResult Int) = defer
    ch <- Channel.new 2
    _ <- Channel.close ch
    Channel.recvUntil ch Deadline.never CancelToken.never
  expectEqual RecvClosed (run prog)

test "recvUntil answers RecvTimedOut when nothing arrives before the deadline" =
  let prog : Async <Clock> (RecvResult Int) = defer
    ch <- Channel.new 2
    deadline <- Deadline.after (millis 10)
    Channel.recvUntil ch deadline CancelToken.never
  expectEqual RecvTimedOut (run prog)

test "recvUntil answers RecvCancelled when another task cancels while it waits" =
  let prog : Async <Clock> (RecvResult Int) = scope (owner => defer
    ch <- Channel.new 2
    token <- CancelToken.new ()
    _ <- Scope.spawn
      owner
      (deferThen (yieldTimes 10) (_ => CancelToken.cancel token))
    Channel.recvUntil ch Deadline.never token)
  expectEqual RecvCancelled (run prog)

test "recvUntil takes a queued value even when closed, cancelled and past the deadline" =
  let prog : Async <Clock> (RecvResult Int) = defer
    ch <- Channel.new 2
    _ <- Channel.send ch 5
    _ <- Channel.close ch
    token <- cancelledToken ()
    deadline <- passed ()
    Channel.recvUntil ch deadline token
  expectEqual (Received 5) (run prog)

test "recvUntil reports a closed channel before cancellation, and cancellation before the deadline" =
  let prog : Async <Clock> (RecvResult Int, RecvResult Int) = defer
    closed <- Channel.new 1
    _ <- Channel.close closed
    empty <- Channel.new 1
    token <- cancelledToken ()
    deadline <- passed ()
    a <- Channel.recvUntil closed deadline token
    b <- Channel.recvUntil empty deadline token
    deferPure (a, b)
  expectEqual (RecvClosed, RecvCancelled) (run prog)

-- # Waiters that give up

test "a receiver that timed out does not take the value meant for the next one" =
  let outcomes = Ref []
  let prog : Async <Clock> Unit = scope (owner => defer
    ch <- Channel.new 1
    deadline <- Deadline.after (millis 5)
    _ <- Scope.spawn
      owner
      (deferThen (Channel.recvUntil
        ch
        deadline
        CancelToken.never) (got => note outcomes (1, got)))
    _ <- yieldTimes 5
    _ <- Scope.spawn
      owner
      (deferThen (Channel.recvUntil
        ch
        Deadline.never
        CancelToken.never) (got => note outcomes (2, got)))
    _ <- sleep (millis 30)
    _ <- Channel.send ch 42
    deferPure ())
  let _ = run prog
  expectEqual [(1, RecvTimedOut), (2, Received 42)] (sortOn fst !outcomes)

test "a sender that gave up leaves no value behind and does not hold up the next one" =
  let outcome = Ref []
  let prog : Async <Clock> (List (Option Int)) = scope (owner => defer
    ch <- Channel.new 1
    _ <- Channel.send ch 0
    token <- CancelToken.new ()
    _ <- Scope.spawn
      owner
      (deferThen (Channel.sendUntil ch 1 Deadline.never token) (sent =>
        note outcome sent))
    _ <- yieldTimes 5
    _ <- Scope.spawn owner (deferThen (Channel.send ch 2) (_ => deferPure ()))
    _ <- yieldTimes 5
    _ <- CancelToken.cancel token
    _ <- yieldTimes 5
    got <- recvTimes 2 ch
    _ <- Channel.close ch
    rest <- recvTimes 1 ch
    deferPure (got ++ rest))
  let got = run prog
  expectAll [
    expectEqual [Some 0, Some 2, None] got,
    expectEqual [SendCancelled] !outcome,
  ]

-- A receiver of the value of `k` that gives up when `token` is cancelled.
recvOrGiveUp : Channel Int ->
  CancelToken ->
  Ref (List (Int, RecvResult Int)) ->
  Int ->
  Async <Clock | e> Unit
recvOrGiveUp ch token outcomes k = deferThen (Channel.recvUntil
  ch
  Deadline.never
  token) (got => note outcomes (k, got))

test "receivers that gave up between live ones leave the live ones their turns" =
  let outcomes = Ref []
  let prog : Async <Clock> Unit = scope (owner => defer
    ch <- Channel.new 1
    token <- CancelToken.new ()
    _ <- Scope.spawn owner (recvOrGiveUp ch CancelToken.never outcomes 1)
    _ <- yieldTimes 3
    _ <- spawnEach owner (map (k => recvOrGiveUp ch token outcomes k) [2..=6])
    _ <- yieldTimes 3
    _ <- Scope.spawn owner (recvOrGiveUp ch CancelToken.never outcomes 7)
    _ <- yieldTimes 20
    _ <- CancelToken.cancel token
    _ <- yieldTimes 20
    sendAll ch [10, 20])
  let _ = run prog
  expectEqual
    [
      (1, Received 10),
      (2, RecvCancelled),
      (3, RecvCancelled),
      (4, RecvCancelled),
      (5, RecvCancelled),
      (6, RecvCancelled),
      (7, Received 20),
    ]
    (sortOn fst !outcomes)

test "a value handed to a parked receiver is received even when it was cancelled first" =
  let outcomes = Ref []
  let prog : Async <Clock> Unit = scope (owner => defer
    ch <- Channel.new 1
    token <- CancelToken.new ()
    _ <- Scope.spawn owner (recvOrGiveUp ch token outcomes 1)
    _ <- yieldTimes 5
    _ <- Scope.spawn owner (recvOrGiveUp ch CancelToken.never outcomes 2)
    _ <- yieldTimes 5
    _ <- CancelToken.cancel token
    _ <- Channel.send ch 10
    Channel.close ch)
  let _ = run prog
  expectEqual [(1, Received 10), (2, RecvClosed)] (sortOn fst !outcomes)

-- Waits on an idle channel `n` times, giving up after a millisecond each time.
pollIdle : Channel Int -> Int -> Async <Clock | e> Unit
pollIdle ch n =
  if n <= 0 then
    deferPure ()
  else
    deferThen (Deadline.after
      (millis 1)) (deadline => deferThen (Channel.recvUntil
      ch
      deadline
      CancelToken.never) (_ =>
      pollIdle ch (n - 1)))

-- The number of receivers in the line, those that gave up included.
receiverLine : Channel a -> Int
receiverLine (Channel _ _ _ _ (Line waiting _)) = length !waiting

test "a receiver polling an idle channel does not grow the line" =
  let prog : Async <Clock> Int = defer
    ch <- Channel.new 1
    _ <- pollIdle ch 20
    deferPure (receiverLine ch)
  expectEqual 0 (run prog)

test "receivers giving up behind a live one do not grow the line" =
  let outcomes = Ref []
  let prog : Async <Clock> Int = scope (owner => defer
    ch <- Channel.new 1
    _ <- Scope.spawn owner (recvOrGiveUp ch CancelToken.never outcomes 1)
    _ <- yieldTimes 3
    _ <- pollIdle ch 20
    let size = receiverLine ch
    _ <- Channel.send ch 10
    deferPure size)
  let size = run prog
  expectAll [expectAtMost 3 size, expectEqual [(1, Received 10)] !outcomes]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "liftIO" false) (mem "run" false) (mem "sleep" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "channel") ((mem "Channel" true) (mem "ChannelClosed" true) (mem "Line" true) (mem "RecvResult" true) (mem "SendResult" true))))
(DUse false (UseAlias ("async" "channel") "Channel"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtMost" false) (mem "expectEqual" false) (mem "expectNotEqual" false))))
(DTypeSig false "yieldTimes" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yieldTimes" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "yieldTimes") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "note" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "note" ((PVar "log") (PVar "x")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "spawnEach" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "spawnEach" (PWild (PList)) (EApp (EVar "deferPure") (ELit LUnit)))
(DFunDef false "spawnEach" ((PVar "owner") (PCons (PVar "t") (PVar "rest"))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "t"))) (ELam (PWild) (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EVar "rest")))))
(DTypeSig false "sendAll" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "sendAll" (PWild (PList)) (EApp (EVar "deferPure") (ELit LUnit)))
(DFunDef false "sendAll" ((PVar "ch") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "x"))) (ELam (PWild) (EApp (EApp (EVar "sendAll") (EVar "ch")) (EVar "rest")))))
(DTypeSig false "recvTimes" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "a")))))))
(DFunDef false "recvTimes" ((PVar "n") (PVar "ch")) (EApp (EApp (EApp (EVar "recvTimesOnto") (EListLit)) (EVar "n")) (EVar "ch")))
(DTypeSig false "recvTimesOnto" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "a"))))))))
(DFunDef false "recvTimesOnto" ((PVar "acc") (PVar "n") (PVar "ch")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (EApp (EVar "reverse") (EVar "acc"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EApp (EVar "recvTimesOnto") (EBinOp "::" (EVar "got") (EVar "acc"))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "ch"))))))
(DTypeSig false "drain" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "drain" ((PVar "ch")) (EApp (EApp (EVar "drainOnto") (EListLit)) (EVar "ch")))
(DTypeSig false "drainOnto" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "drainOnto" ((PVar "acc") (PVar "ch")) (EApp (EApp (EVar "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Some" (PVar "x")) () (EApp (EApp (EVar "drainOnto") (EBinOp "::" (EVar "x") (EVar "acc"))) (EVar "ch"))) (arm (PCon "None") () (EApp (EVar "deferPure") (EApp (EVar "reverse") (EVar "acc"))))))))
(DTypeSig false "cancelledToken" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "CancelToken"))))
(DFunDef false "cancelledToken" (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "token")))))))
(DTypeSig false "passed" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Deadline"))))
(DFunDef false "passed" (PWild) (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000))))))
(DTest false "values come out in the order they were sent" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 3)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (ELam (PWild) (EApp (EApp (EVar "recvTimes") (ELit (LInt 3))) (EVar "ch")))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 3))))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a channel refills as it is emptied, keeping the order" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))) (ELam (PWild) (EApp (EVar "drain") (EVar "ch")))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true)) (EApp (EVar "run") (EVar "prog"))))))
(DTypeSig false "roomOf" (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyApp (TyCon "List") (TyCon "SendResult")))))
(DFunDef false "roomOf" ((PVar "n")) (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (EVar "n"))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledToken") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 1))) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 2))) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 3))) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "c")) (EApp (EVar "deferPure") (EListLit (EVar "a") (EVar "b") (EVar "c"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "List") (TyCon "SendResult"))))) (DoExpr (EApp (EVar "run") (EVar "prog")))))
(DTest false "a capacity below 1 is taken as 1" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Sent") (EVar "SendCancelled") (EVar "SendCancelled"))) (EApp (EVar "roomOf") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Sent") (EVar "SendCancelled") (EVar "SendCancelled"))) (EApp (EVar "roomOf") (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Sent") (EVar "SendCancelled") (EVar "SendCancelled"))) (EApp (EVar "roomOf") (EUnOp "-" (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Sent") (EVar "Sent") (EVar "SendCancelled"))) (EApp (EVar "roomOf") (ELit (LInt 2)))))))
(DTest false "a send on a full channel parks until a receiver takes a value" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LInt 2))))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (ELet false (PVar "before") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (ELet false (PVar "after") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "second")) (EApp (EVar "deferPure") (ETuple (EVar "before") (EVar "first") (EVar "after") (EVar "second"))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 2))))) (EApp (EVar "run") (EVar "prog"))))))
(DTypeSig false "arriveAndSend" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "arriveAndSend" ((PVar "ch") (PVar "arrived") (PTuple (PVar "k") (PVar "delay"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (EVar "delay"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "arrived")) (EVar "k"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "k"))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))))))
(DTypeSig false "sendersServed" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "sendersServed" ((PVar "specs")) (EBlock (DoLet false false (PVar "arrived") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 0)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "arriveAndSend") (EVar "ch")) (EVar "arrived")) (EVar "s")))) (EVar "specs")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 40)))) (ELam (PWild) (EApp (EApp (EVar "recvTimes") (EBinOp "+" (EApp (EVar "length") (EVar "specs")) (ELit (LInt 1)))) (EVar "ch")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EVar "prog"))) (DoExpr (ETuple (EApp (EVar "reverse") (EUnOp "!" (EVar "arrived"))) (EVar "got")))))
(DTest false "senders waiting on a full channel are served in the order they arrived" (EBlock (DoLet false false (PTuple (PVar "arrived") (PVar "got")) (EApp (EVar "sendersServed") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 4))) (ETuple (ELit (LInt 2)) (ELit (LInt 0))) (ETuple (ELit (LInt 3)) (ELit (LInt 8))) (ETuple (ELit (LInt 4)) (ELit (LInt 2)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "sort") (EVar "arrived"))) (EApp (EApp (EVar "expectNotEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EVar "arrived")) (EApp (EApp (EVar "expectEqual") (EBinOp "::" (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EApp (EVar "map") (EVar "Some")) (EVar "arrived")))) (EVar "got")))))))
(DTypeSig false "arriveAndRecv" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "arriveAndRecv" ((PVar "ch") (PVar "arrived") (PVar "received") (PTuple (PVar "k") (PVar "delay"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (EVar "delay"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "arrived")) (EVar "k"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "received")) (ETuple (EVar "k") (EVar "got"))))))))))
(DTest false "receivers waiting on an empty channel are served in the order they arrived" (EBlock (DoLet false false (PVar "arrived") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "received") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "specs") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 6))) (ETuple (ELit (LInt 2)) (ELit (LInt 0))) (ETuple (ELit (LInt 3)) (ELit (LInt 2))) (ETuple (ELit (LInt 4)) (ELit (LInt 10))))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EApp (EVar "arriveAndRecv") (EVar "ch")) (EVar "arrived")) (EVar "received")) (EVar "s")))) (EVar "specs")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 40)))) (ELam (PWild) (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)) (ELit (LInt 40)))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoLet false false (PVar "order") (EApp (EVar "reverse") (EUnOp "!" (EVar "arrived")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "sort") (EVar "order"))) (EApp (EApp (EVar "expectNotEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EVar "order")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 10)))) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 20)))) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 30)))) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 40)))))) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "lookup") (EVar "k")) (EUnOp "!" (EVar "received"))))) (EVar "order"))))))))
(DTest false "a receiver arriving while others wait does not take a value first" (EBlock (DoLet false false (PVar "received") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "received")) (ETuple (ELit (LInt 1)) (EVar "got"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 10)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "received")) (ETuple (ELit (LInt 2)) (EVar "got"))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Some") (ELit (LInt 10)))) (ETuple (ELit (LInt 2)) (EVar "None")))) (EApp (EVar "sort") (EUnOp "!" (EVar "received")))))))
(DTest false "many senders and many receivers move every value exactly once" (EBlock (DoLet false false (PVar "received") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 3)))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (ERangeList (EBinOp "*" (EVar "k") (ELit (LInt 100))) (EBinOp "+" (EBinOp "*" (EVar "k") (ELit (LInt 100))) (ELit (LInt 19))) true))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "done")) (EVar "k"))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "drain") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "received")) (EBinOp "++" (EVar "got") (EUnOp "!" (EVar "received")))))))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 3))) (EVar "done"))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "sort") (EBinOp "++" (EBinOp "++" (ERangeList (ELit (LInt 100)) (ELit (LInt 119)) true) (ERangeList (ELit (LInt 200)) (ELit (LInt 219)) true)) (ERangeList (ELit (LInt 300)) (ELit (LInt 319)) true)))) (EApp (EVar "sort") (EUnOp "!" (EVar "received")))))))
(DProp false "one producer's values arrive complete and in order through any capacity from 1 to 8" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "capacity") (EBinOp "+" (EBinOp "%" (EApp (EVar "abs") (EVar "k")) (ELit (LInt 8))) (ELit (LInt 1)))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (EVar "capacity"))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (EVar "xs"))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))) (ELam (PWild) (EApp (EVar "drain") (EVar "ch")))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EBinOp "==" (EApp (EVar "run") (EVar "prog")) (EVar "xs")))))
(DTest false "a closed channel still delivers its queued values, then None" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 3)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "recvTimes") (ELit (LInt 4))) (EVar "ch")))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2))) (EVar "None") (EVar "None"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a send after close is refused and leaves nothing in the channel" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 3)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EVar "deferPure") (ETuple (EVar "sent") (EVar "got"))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit")) (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Err") (EVar "ChannelClosed")) (EVar "None"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a sender parked on a full channel wakes refused when the channel closes" (EBlock (DoLet false false (PVar "outcome") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2)))) (ELam ((PVar "sent")) (EApp (EApp (EVar "note") (EVar "outcome")) (EVar "sent")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "recvTimes") (ELit (LInt 2))) (EVar "ch")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None"))) (EVar "got")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (EVar "ChannelClosed")))) (EUnOp "!" (EVar "outcome"))))))))
(DTest false "a receiver parked on an empty channel wakes with None when the channel closes" (EBlock (DoLet false false (PVar "outcome") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcome")) (EVar "got")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyCon "Int"))))) (EUnOp "!" (EVar "outcome"))))))
(DTest false "closing twice is harmless" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2)))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 2))) (EVar "ch"))) (ELam ((PVar "got")) (EApp (EVar "deferPure") (ETuple (EVar "sent") (EVar "got"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Err") (EVar "ChannelClosed")) (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "sendUntil answers Sent when there is room" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 1))) (EVar "Deadline.never")) (EVar "CancelToken.never"))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EVar "deferPure") (ETuple (EVar "sent") (EVar "got"))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyCon "SendResult") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Sent") (EApp (EVar "Some") (ELit (LInt 1))))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "sendUntil answers SendClosed on a closed channel" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 1))) (EVar "Deadline.never")) (EVar "CancelToken.never")))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "SendResult")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "SendClosed")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "sendUntil answers SendTimedOut when the channel stays full past the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10))))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 2))) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 2))) (EVar "ch"))) (ELam ((PVar "got")) (EApp (EVar "deferPure") (ETuple (EVar "sent") (EVar "got"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyCon "SendResult") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "SendTimedOut") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "sendUntil answers SendCancelled when another task cancels while it waits" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 2))) (EVar "Deadline.never")) (EVar "token")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "SendResult")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "SendCancelled")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "sendUntil sends a value that fits even when cancelled and past the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledToken") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "passed") (ELit LUnit))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 1))) (EVar "deadline")) (EVar "token")))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "SendResult")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "Sent")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "sendUntil reports a closed channel before cancellation, and cancellation before the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "closed")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "closed"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "full")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "full")) (ELit (LInt 0)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledToken") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "passed") (ELit LUnit))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "closed")) (ELit (LInt 1))) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "full")) (ELit (LInt 1))) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "b")) (EApp (EVar "deferPure") (ETuple (EVar "a") (EVar "b"))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyCon "SendResult") (TyCon "SendResult"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "SendClosed") (EVar "SendCancelled"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "recvUntil answers Received with the oldest value" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "Deadline.never")) (EVar "CancelToken.never")))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "RecvResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Received") (ELit (LInt 1)))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "recvUntil answers RecvClosed on a closed, empty channel" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "Deadline.never")) (EVar "CancelToken.never")))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "RecvResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "RecvClosed")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "recvUntil answers RecvTimedOut when nothing arrives before the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "deadline")) (EVar "CancelToken.never")))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "RecvResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "RecvTimedOut")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "recvUntil answers RecvCancelled when another task cancels while it waits" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "Deadline.never")) (EVar "token")))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "RecvResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "RecvCancelled")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "recvUntil takes a queued value even when closed, cancelled and past the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledToken") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "passed") (ELit LUnit))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "deadline")) (EVar "token")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "RecvResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Received") (ELit (LInt 5)))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "recvUntil reports a closed channel before cancellation, and cancellation before the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "closed")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "closed"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "empty")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledToken") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "passed") (ELit LUnit))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "closed")) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "empty")) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "b")) (EApp (EVar "deferPure") (ETuple (EVar "a") (EVar "b"))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "RecvResult") (TyCon "Int")) (TyApp (TyCon "RecvResult") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "RecvClosed") (EVar "RecvCancelled"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a receiver that timed out does not take the value meant for the next one" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5))))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcomes")) (ETuple (ELit (LInt 1)) (EVar "got"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "Deadline.never")) (EVar "CancelToken.never"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcomes")) (ETuple (ELit (LInt 2)) (EVar "got"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 30))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 42)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EVar "RecvTimedOut")) (ETuple (ELit (LInt 2)) (EApp (EVar "Received") (ELit (LInt 42)))))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EUnOp "!" (EVar "outcomes")))))))
(DTest false "a sender that gave up leaves no value behind and does not hold up the next one" (EBlock (DoLet false false (PVar "outcome") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 0)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 1))) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "sent")) (EApp (EApp (EVar "note") (EVar "outcome")) (EVar "sent")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 2))) (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 1))) (EVar "ch"))) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "++" (EVar "got") (EVar "rest"))))))))))))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 2))) (EVar "None"))) (EVar "got")) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "SendCancelled"))) (EUnOp "!" (EVar "outcome"))))))))
(DTypeSig false "recvOrGiveUp" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "RecvResult") (TyCon "Int"))))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))))
(DFunDef false "recvOrGiveUp" ((PVar "ch") (PVar "token") (PVar "outcomes") (PVar "k")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcomes")) (ETuple (EVar "k") (EVar "got"))))))
(DTest false "receivers that gave up between live ones leave the live ones their turns" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "CancelToken.never")) (EVar "outcomes")) (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "token")) (EVar "outcomes")) (EVar "k")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 6)) true)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "CancelToken.never")) (EVar "outcomes")) (ELit (LInt 7))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 10)) (ELit (LInt 20)))))))))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Received") (ELit (LInt 10)))) (ETuple (ELit (LInt 2)) (EVar "RecvCancelled")) (ETuple (ELit (LInt 3)) (EVar "RecvCancelled")) (ETuple (ELit (LInt 4)) (EVar "RecvCancelled")) (ETuple (ELit (LInt 5)) (EVar "RecvCancelled")) (ETuple (ELit (LInt 6)) (EVar "RecvCancelled")) (ETuple (ELit (LInt 7)) (EApp (EVar "Received") (ELit (LInt 20)))))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EUnOp "!" (EVar "outcomes")))))))
(DTest false "a value handed to a parked receiver is received even when it was cancelled first" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "token")) (EVar "outcomes")) (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "CancelToken.never")) (EVar "outcomes")) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Received") (ELit (LInt 10)))) (ETuple (ELit (LInt 2)) (EVar "RecvClosed")))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EUnOp "!" (EVar "outcomes")))))))
(DTypeSig false "pollIdle" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "pollIdle" ((PVar "ch") (PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 1))))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam (PWild) (EApp (EApp (EVar "pollIdle") (EVar "ch")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))))
(DTypeSig false "receiverLine" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyCon "Int")))
(DFunDef false "receiverLine" ((PCon "Channel" PWild PWild PWild PWild (PCon "Line" (PVar "waiting") PWild))) (EApp (EVar "length") (EUnOp "!" (EVar "waiting"))))
(DTest false "a receiver polling an idle channel does not grow the line" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "pollIdle") (EVar "ch")) (ELit (LInt 20)))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "receiverLine") (EVar "ch"))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "receivers giving up behind a live one do not grow the line" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "CancelToken.never")) (EVar "outcomes")) (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "pollIdle") (EVar "ch")) (ELit (LInt 20)))) (ELam (PWild) (ELet false (PVar "size") (EApp (EVar "receiverLine") (EVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "size"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int")))) (DoLet false false (PVar "size") (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtMost") (ELit (LInt 3))) (EVar "size")) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Received") (ELit (LInt 10)))))) (EUnOp "!" (EVar "outcomes"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "liftIO" false) (mem "run" false) (mem "sleep" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "channel") ((mem "Channel" true) (mem "ChannelClosed" true) (mem "Line" true) (mem "RecvResult" true) (mem "SendResult" true))))
(DUse false (UseAlias ("async" "channel") "Channel"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtMost" false) (mem "expectEqual" false) (mem "expectNotEqual" false))))
(DTypeSig false "yieldTimes" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yieldTimes" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "yieldTimes") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "note" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "note" ((PVar "log") (PVar "x")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "log")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "log")))))))
(DTypeSig false "spawnEach" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "spawnEach" (PWild (PList)) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DFunDef false "spawnEach" ((PVar "owner") (PCons (PVar "t") (PVar "rest"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "t"))) (ELam (PWild) (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EVar "rest")))))
(DTypeSig false "sendAll" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "sendAll" (PWild (PList)) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DFunDef false "sendAll" ((PVar "ch") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "x"))) (ELam (PWild) (EApp (EApp (EVar "sendAll") (EVar "ch")) (EVar "rest")))))
(DTypeSig false "recvTimes" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "a")))))))
(DFunDef false "recvTimes" ((PVar "n") (PVar "ch")) (EApp (EApp (EApp (EVar "recvTimesOnto") (EListLit)) (EVar "n")) (EVar "ch")))
(DTypeSig false "recvTimesOnto" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "a"))))))))
(DFunDef false "recvTimesOnto" ((PVar "acc") (PVar "n") (PVar "ch")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (EApp (EVar "reverse") (EVar "acc"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EApp (EVar "recvTimesOnto") (EBinOp "::" (EVar "got") (EVar "acc"))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "ch"))))))
(DTypeSig false "drain" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "drain" ((PVar "ch")) (EApp (EApp (EVar "drainOnto") (EListLit)) (EVar "ch")))
(DTypeSig false "drainOnto" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "drainOnto" ((PVar "acc") (PVar "ch")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Some" (PVar "x")) () (EApp (EApp (EVar "drainOnto") (EBinOp "::" (EVar "x") (EVar "acc"))) (EVar "ch"))) (arm (PCon "None") () (EApp (EMethodRef "deferPure") (EApp (EVar "reverse") (EVar "acc"))))))))
(DTypeSig false "cancelledToken" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "CancelToken"))))
(DFunDef false "cancelledToken" (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "token")))))))
(DTypeSig false "passed" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Deadline"))))
(DFunDef false "passed" (PWild) (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1000))))))
(DTest false "values come out in the order they were sent" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 3)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (ELam (PWild) (EApp (EApp (EVar "recvTimes") (ELit (LInt 3))) (EVar "ch")))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 3))))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a channel refills as it is emptied, keeping the order" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))) (ELam (PWild) (EApp (EVar "drain") (EVar "ch")))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true)) (EApp (EVar "run") (EVar "prog"))))))
(DTypeSig false "roomOf" (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyApp (TyCon "List") (TyCon "SendResult")))))
(DFunDef false "roomOf" ((PVar "n")) (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (EVar "n"))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledToken") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 1))) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 2))) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "b")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 3))) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "c")) (EApp (EMethodRef "deferPure") (EListLit (EVar "a") (EVar "b") (EVar "c"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "List") (TyCon "SendResult"))))) (DoExpr (EApp (EVar "run") (EVar "prog")))))
(DTest false "a capacity below 1 is taken as 1" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Sent") (EVar "SendCancelled") (EVar "SendCancelled"))) (EApp (EVar "roomOf") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Sent") (EVar "SendCancelled") (EVar "SendCancelled"))) (EApp (EVar "roomOf") (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Sent") (EVar "SendCancelled") (EVar "SendCancelled"))) (EApp (EVar "roomOf") (EUnOp "-" (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Sent") (EVar "Sent") (EVar "SendCancelled"))) (EApp (EVar "roomOf") (ELit (LInt 2)))))))
(DTest false "a send on a full channel parks until a receiver takes a value" (EBlock (DoLet false false (PVar "log") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "log")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2)))) (ELam (PWild) (EApp (EApp (EVar "note") (EVar "log")) (ELit (LInt 2))))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (ELet false (PVar "before") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (ELet false (PVar "after") (EApp (EVar "reverse") (EUnOp "!" (EVar "log"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "second")) (EApp (EMethodRef "deferPure") (ETuple (EVar "before") (EVar "first") (EVar "after") (EVar "second"))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 2))))) (EApp (EVar "run") (EVar "prog"))))))
(DTypeSig false "arriveAndSend" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "arriveAndSend" ((PVar "ch") (PVar "arrived") (PTuple (PVar "k") (PVar "delay"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (EVar "delay"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "arrived")) (EVar "k"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "k"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))))
(DTypeSig false "sendersServed" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "sendersServed" ((PVar "specs")) (EBlock (DoLet false false (PVar "arrived") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 0)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "arriveAndSend") (EVar "ch")) (EVar "arrived")) (EVar "s")))) (EVar "specs")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 40)))) (ELam (PWild) (EApp (EApp (EVar "recvTimes") (EBinOp "+" (EApp (EMethodRef "length") (EVar "specs")) (ELit (LInt 1)))) (EVar "ch")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EVar "prog"))) (DoExpr (ETuple (EApp (EVar "reverse") (EUnOp "!" (EVar "arrived"))) (EVar "got")))))
(DTest false "senders waiting on a full channel are served in the order they arrived" (EBlock (DoLet false false (PTuple (PVar "arrived") (PVar "got")) (EApp (EVar "sendersServed") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 4))) (ETuple (ELit (LInt 2)) (ELit (LInt 0))) (ETuple (ELit (LInt 3)) (ELit (LInt 8))) (ETuple (ELit (LInt 4)) (ELit (LInt 2)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "sort") (EVar "arrived"))) (EApp (EApp (EVar "expectNotEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EVar "arrived")) (EApp (EApp (EVar "expectEqual") (EBinOp "::" (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EVar "arrived")))) (EVar "got")))))))
(DTypeSig false "arriveAndRecv" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "arriveAndRecv" ((PVar "ch") (PVar "arrived") (PVar "received") (PTuple (PVar "k") (PVar "delay"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (EVar "delay"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "note") (EVar "arrived")) (EVar "k"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "received")) (ETuple (EVar "k") (EVar "got"))))))))))
(DTest false "receivers waiting on an empty channel are served in the order they arrived" (EBlock (DoLet false false (PVar "arrived") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "received") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "specs") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 6))) (ETuple (ELit (LInt 2)) (ELit (LInt 0))) (ETuple (ELit (LInt 3)) (ELit (LInt 2))) (ETuple (ELit (LInt 4)) (ELit (LInt 10))))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EApp (EVar "arriveAndRecv") (EVar "ch")) (EVar "arrived")) (EVar "received")) (EVar "s")))) (EVar "specs")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 40)))) (ELam (PWild) (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)) (ELit (LInt 40)))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoLet false false (PVar "order") (EApp (EVar "reverse") (EUnOp "!" (EVar "arrived")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "sort") (EVar "order"))) (EApp (EApp (EVar "expectNotEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EVar "order")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 10)))) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 20)))) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 30)))) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 40)))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "lookup") (EVar "k")) (EUnOp "!" (EVar "received"))))) (EVar "order"))))))))
(DTest false "a receiver arriving while others wait does not take a value first" (EBlock (DoLet false false (PVar "received") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "received")) (ETuple (ELit (LInt 1)) (EVar "got"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 10)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "received")) (ETuple (ELit (LInt 2)) (EVar "got"))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Some") (ELit (LInt 10)))) (ETuple (ELit (LInt 2)) (EVar "None")))) (EApp (EVar "sort") (EUnOp "!" (EVar "received")))))))
(DTest false "many senders and many receivers move every value exactly once" (EBlock (DoLet false false (PVar "received") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 3)))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (ERangeList (EBinOp "*" (EVar "k") (ELit (LInt 100))) (EBinOp "+" (EBinOp "*" (EVar "k") (ELit (LInt 100))) (ELit (LInt 19))) true))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "done")) (EVar "k"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "drain") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "received")) (EBinOp "++" (EVar "got") (EUnOp "!" (EVar "received")))))))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 3))) (EVar "done"))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "sort") (EBinOp "++" (EBinOp "++" (ERangeList (ELit (LInt 100)) (ELit (LInt 119)) true) (ERangeList (ELit (LInt 200)) (ELit (LInt 219)) true)) (ERangeList (ELit (LInt 300)) (ELit (LInt 319)) true)))) (EApp (EVar "sort") (EUnOp "!" (EVar "received")))))))
(DProp false "one producer's values arrive complete and in order through any capacity from 1 to 8" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "capacity") (EBinOp "+" (EBinOp "%" (EApp (EMethodRef "abs") (EVar "k")) (ELit (LInt 8))) (ELit (LInt 1)))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (EVar "capacity"))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (EVar "xs"))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))) (ELam (PWild) (EApp (EVar "drain") (EVar "ch")))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EBinOp "==" (EApp (EVar "run") (EVar "prog")) (EVar "xs")))))
(DTest false "a closed channel still delivers its queued values, then None" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 3)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "recvTimes") (ELit (LInt 4))) (EVar "ch")))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2))) (EVar "None") (EVar "None"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a send after close is refused and leaves nothing in the channel" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 3)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EMethodRef "deferPure") (ETuple (EVar "sent") (EVar "got"))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit")) (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Err") (EVar "ChannelClosed")) (EVar "None"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a sender parked on a full channel wakes refused when the channel closes" (EBlock (DoLet false false (PVar "outcome") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2)))) (ELam ((PVar "sent")) (EApp (EApp (EVar "note") (EVar "outcome")) (EVar "sent")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "recvTimes") (ELit (LInt 2))) (EVar "ch")))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None"))) (EVar "got")) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (EVar "ChannelClosed")))) (EUnOp "!" (EVar "outcome"))))))))
(DTest false "a receiver parked on an empty channel wakes with None when the channel closes" (EBlock (DoLet false false (PVar "outcome") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcome")) (EVar "got")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyCon "Int"))))) (EUnOp "!" (EVar "outcome"))))))
(DTest false "closing twice is harmless" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2)))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 2))) (EVar "ch"))) (ELam ((PVar "got")) (EApp (EMethodRef "deferPure") (ETuple (EVar "sent") (EVar "got"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Err") (EVar "ChannelClosed")) (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "sendUntil answers Sent when there is room" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 1))) (EVar "Deadline.never")) (EVar "CancelToken.never"))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EMethodRef "deferPure") (ETuple (EVar "sent") (EVar "got"))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyCon "SendResult") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Sent") (EApp (EVar "Some") (ELit (LInt 1))))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "sendUntil answers SendClosed on a closed channel" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 1))) (EVar "Deadline.never")) (EVar "CancelToken.never")))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "SendResult")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "SendClosed")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "sendUntil answers SendTimedOut when the channel stays full past the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10))))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 2))) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 2))) (EVar "ch"))) (ELam ((PVar "got")) (EApp (EMethodRef "deferPure") (ETuple (EVar "sent") (EVar "got"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyCon "SendResult") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "SendTimedOut") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "sendUntil answers SendCancelled when another task cancels while it waits" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 2))) (EVar "Deadline.never")) (EVar "token")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "SendResult")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "SendCancelled")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "sendUntil sends a value that fits even when cancelled and past the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledToken") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "passed") (ELit LUnit))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 1))) (EVar "deadline")) (EVar "token")))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "SendResult")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "Sent")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "sendUntil reports a closed channel before cancellation, and cancellation before the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "closed")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "closed"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "full")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "full")) (ELit (LInt 0)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledToken") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "passed") (ELit LUnit))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "closed")) (ELit (LInt 1))) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "full")) (ELit (LInt 1))) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "b")) (EApp (EMethodRef "deferPure") (ETuple (EVar "a") (EVar "b"))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyCon "SendResult") (TyCon "SendResult"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "SendClosed") (EVar "SendCancelled"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "recvUntil answers Received with the oldest value" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "Deadline.never")) (EVar "CancelToken.never")))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "RecvResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Received") (ELit (LInt 1)))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "recvUntil answers RecvClosed on a closed, empty channel" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "Deadline.never")) (EVar "CancelToken.never")))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "RecvResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "RecvClosed")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "recvUntil answers RecvTimedOut when nothing arrives before the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10))))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "deadline")) (EVar "CancelToken.never")))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "RecvResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "RecvTimedOut")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "recvUntil answers RecvCancelled when another task cancels while it waits" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "Deadline.never")) (EVar "token")))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "RecvResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "RecvCancelled")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "recvUntil takes a queued value even when closed, cancelled and past the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledToken") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "passed") (ELit LUnit))) (ELam ((PVar "deadline")) (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "deadline")) (EVar "token")))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "RecvResult") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Received") (ELit (LInt 5)))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "recvUntil reports a closed channel before cancellation, and cancellation before the deadline" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "closed")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "closed"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "empty")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cancelledToken") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "passed") (ELit LUnit))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "closed")) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "a")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "Channel.recvUntil") (EMethodRef "empty")) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "b")) (EApp (EMethodRef "deferPure") (ETuple (EVar "a") (EVar "b"))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "RecvResult") (TyCon "Int")) (TyApp (TyCon "RecvResult") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "RecvClosed") (EVar "RecvCancelled"))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a receiver that timed out does not take the value meant for the next one" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5))))) (ELam ((PVar "deadline")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcomes")) (ETuple (ELit (LInt 1)) (EVar "got"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "Deadline.never")) (EVar "CancelToken.never"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcomes")) (ETuple (ELit (LInt 2)) (EVar "got"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 30))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 42)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EVar "RecvTimedOut")) (ETuple (ELit (LInt 2)) (EApp (EVar "Received") (ELit (LInt 42)))))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EUnOp "!" (EVar "outcomes")))))))
(DTest false "a sender that gave up leaves no value behind and does not hold up the next one" (EBlock (DoLet false false (PVar "outcome") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 0)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "Channel.sendUntil") (EVar "ch")) (ELit (LInt 1))) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "sent")) (EApp (EApp (EVar "note") (EVar "outcome")) (EVar "sent")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 2))) (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 1))) (EVar "ch"))) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "++" (EVar "got") (EVar "rest"))))))))))))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 2))) (EVar "None"))) (EVar "got")) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "SendCancelled"))) (EUnOp "!" (EVar "outcome"))))))))
(DTypeSig false "recvOrGiveUp" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "RecvResult") (TyCon "Int"))))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))))
(DFunDef false "recvOrGiveUp" ((PVar "ch") (PVar "token") (PVar "outcomes") (PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcomes")) (ETuple (EVar "k") (EVar "got"))))))
(DTest false "receivers that gave up between live ones leave the live ones their turns" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "CancelToken.never")) (EVar "outcomes")) (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "token")) (EVar "outcomes")) (EVar "k")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 6)) true)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "CancelToken.never")) (EVar "outcomes")) (ELit (LInt 7))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 10)) (ELit (LInt 20)))))))))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Received") (ELit (LInt 10)))) (ETuple (ELit (LInt 2)) (EVar "RecvCancelled")) (ETuple (ELit (LInt 3)) (EVar "RecvCancelled")) (ETuple (ELit (LInt 4)) (EVar "RecvCancelled")) (ETuple (ELit (LInt 5)) (EVar "RecvCancelled")) (ETuple (ELit (LInt 6)) (EVar "RecvCancelled")) (ETuple (ELit (LInt 7)) (EApp (EVar "Received") (ELit (LInt 20)))))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EUnOp "!" (EVar "outcomes")))))))
(DTest false "a value handed to a parked receiver is received even when it was cancelled first" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "token")) (EVar "outcomes")) (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "CancelToken.never")) (EVar "outcomes")) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.cancel") (EVar "token"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Received") (ELit (LInt 10)))) (ETuple (ELit (LInt 2)) (EVar "RecvClosed")))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EUnOp "!" (EVar "outcomes")))))))
(DTypeSig false "pollIdle" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "pollIdle" ((PVar "ch") (PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 1))))) (ELam ((PVar "deadline")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "Channel.recvUntil") (EVar "ch")) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam (PWild) (EApp (EApp (EVar "pollIdle") (EVar "ch")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))))
(DTypeSig false "receiverLine" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyCon "Int")))
(DFunDef false "receiverLine" ((PCon "Channel" PWild PWild PWild PWild (PCon "Line" (PVar "waiting") PWild))) (EApp (EMethodRef "length") (EUnOp "!" (EVar "waiting"))))
(DTest false "a receiver polling an idle channel does not grow the line" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "pollIdle") (EVar "ch")) (ELit (LInt 20)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "receiverLine") (EVar "ch"))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "receivers giving up behind a live one do not grow the line" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "CancelToken.never")) (EVar "outcomes")) (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "pollIdle") (EVar "ch")) (ELit (LInt 20)))) (ELam (PWild) (ELet false (PVar "size") (EApp (EVar "receiverLine") (EVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 10)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "size"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int")))) (DoLet false false (PVar "size") (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtMost") (ELit (LInt 3))) (EVar "size")) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Received") (ELit (LInt 10)))))) (EUnOp "!" (EVar "outcomes"))))))))
