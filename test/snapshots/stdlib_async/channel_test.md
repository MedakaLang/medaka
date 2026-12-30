# META
source_lines=528
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/async/channel.mdk`.
--
-- Order is read through `Ref`s that tasks write as they go, not through
-- timing: a task that yields a few more times than another reaches the
-- channel later on every run, because the scheduler takes turns in a fixed
-- order.  Only the tests of a timeout sleep, and they leave wide margins.

import async.{
  Async,
  Event,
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
import async.channel.{Channel(..), ChannelClosed(..), Line(..)}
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
-- Sends each value in turn, counting the sends that went in.
sendCounting : Channel Int -> Ref Int -> List Int -> Async e Unit
sendCounting ch sent xs = go xs
  where
    go [] = deferPure ()
    go (x :: rest) = defer
      _ <- Channel.send ch x
      _ <- liftIO (_ => sent := !sent + 1)
      go rest

-- How many values a channel of capacity `n` takes before a send parks.  The
-- sender is cancelled where it parked.
roomOf : Int -> Int
roomOf n =
  let sent = Ref 0
  let prog : Async <> Int = scope (owner => defer
    ch <- Channel.new n
    _ <- Scope.spawn owner (sendCounting ch sent [1, 2, 3])
    _ <- yieldTimes 20
    let room = !sent
    _ <- Scope.cancel owner
    deferPure room)
  run prog

test "a capacity below 1 is taken as 1" = expectAll [
  expectEqual 1 (roomOf 1),
  expectEqual 1 (roomOf 0),
  expectEqual 1 (roomOf (-5)),
  expectEqual 2 (roomOf 2),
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

-- # Under a limit
--
-- A send or a receive has no limit of its own: `timeout` or `until` around
-- it cuts it where it parked.  `None` is the answer of the limit, and `Some`
-- holds what the operation answered.

-- Sets `stop`, the wait of every `until` a test wants cut.
cut : Event -> Async e Unit
cut stop = liftIO (_ => setEventInPlace stop)

-- `task` under a limit that was reached before it began.
reached : Async e a -> Async e (Option a)
reached task = defer
  stop <- liftIO (_ => newEvent ())
  cut stop
  until (waitEvent stop) task

test "an operation that can complete at once answers though its limit was reached before it began" =
  let prog : Async <> (Option (Result ChannelClosed Unit), Option (Option Int), Option (Result ChannelClosed Unit), Option (Option Int)) =
    defer
      ch <- Channel.new 1
      sent <- reached (Channel.send ch 1)
      got <- reached (Channel.recv ch)
      _ <- Channel.close ch
      refused <- reached (Channel.send ch 2)
      closed <- reached (Channel.recv ch)
      deferPure (sent, got, refused, closed)
  expectEqual
    (Some (Ok ()), Some (Some 1), Some (Err ChannelClosed), Some None)
    (run prog)

test "a send under a timeout answers at once when there is room, and on a closed channel" =
  let prog : Async <Clock> (Option (Result ChannelClosed Unit), Option (Result ChannelClosed Unit), Option Int) =
    defer
      ch <- Channel.new 1
      sent <- timeout (millis 5000) (Channel.send ch 1)
      got <- Channel.recv ch
      _ <- Channel.close ch
      refused <- timeout (millis 5000) (Channel.send ch 2)
      deferPure (sent, refused, got)
  expectEqual (Some (Ok ()), Some (Err ChannelClosed), Some 1) (run prog)

test "a send that waits on a full channel past its timeout answers None and leaves nothing in the channel" =
  let prog : Async <Clock> (Option (Result ChannelClosed Unit), List (Option Int)) =
    defer
      ch <- Channel.new 1
      _ <- Channel.send ch 1
      sent <- timeout (millis 10) (Channel.send ch 2)
      _ <- Channel.close ch
      got <- recvTimes 2 ch
      deferPure (sent, got)
  expectEqual (None, [Some 1, None]) (run prog)

test "a send that waits on a full channel is cut when another task ends its region" =
  let prog : Async <> (Option (Result ChannelClosed Unit)) = scope
    (owner => defer
      ch <- Channel.new 1
      _ <- Channel.send ch 1
      stop <- liftIO (_ => newEvent ())
      _ <- Scope.spawn owner (deferThen (yieldTimes 10) (_ => cut stop))
      until (waitEvent stop) (Channel.send ch 2))
  expectEqual None (run prog)

test "a receive under a timeout answers the oldest value at once, and None inside Some on a closed, empty channel" =
  let prog : Async <Clock> (Option (Option Int), Option (Option Int)) = defer
    ch <- Channel.new 2
    _ <- sendAll ch [1, 2]
    first <- timeout (millis 5000) (Channel.recv ch)
    _ <- Channel.recv ch
    _ <- Channel.close ch
    closed <- timeout (millis 5000) (Channel.recv ch)
    deferPure (first, closed)
  expectEqual (Some (Some 1), Some None) (run prog)

test "a receive that waits on an empty channel past its timeout answers None" =
  let prog : Async <Clock> (Option (Option Int)) = defer
    ch <- Channel.new 2
    timeout (millis 10) (Channel.recv ch)
  expectEqual None (run prog)

test "a receive that waits on an empty channel is cut when another task ends its region" =
  let prog : Async <> (Option (Option Int)) = scope (owner => defer
    ch <- Channel.new 2
    stop <- liftIO (_ => newEvent ())
    _ <- Scope.spawn owner (deferThen (yieldTimes 10) (_ => cut stop))
    until (waitEvent stop) (Channel.recv ch))
  expectEqual None (run prog)

-- # Waiters that give up

test "a receiver that timed out does not take the value meant for the next one" =
  let outcomes = Ref []
  let prog : Async <Clock> Unit = scope (owner => defer
    ch <- Channel.new 1
    _ <- Scope.spawn
      owner
      (deferThen (timeout (millis 5) (Channel.recv ch)) (got => note outcomes (
        1,
        got,
      )))
    _ <- yieldTimes 5
    _ <- Scope.spawn
      owner
      (deferThen (Channel.recv ch) (got => note outcomes (2, Some got)))
    _ <- sleep (millis 30)
    _ <- Channel.send ch 42
    deferPure ())
  let _ = run prog
  expectEqual [(1, None), (2, Some (Some 42))] (sortOn fst !outcomes)

test "a sender that gave up leaves no value behind and does not hold up the next one" =
  let outcome = Ref []
  let prog : Async <> (List (Option Int)) = scope (owner => defer
    ch <- Channel.new 1
    _ <- Channel.send ch 0
    stop <- liftIO (_ => newEvent ())
    _ <- Scope.spawn
      owner
      (deferThen (until (waitEvent stop) (Channel.send ch 1)) (sent =>
        note outcome sent))
    _ <- yieldTimes 5
    _ <- Scope.spawn owner (deferThen (Channel.send ch 2) (_ => deferPure ()))
    _ <- yieldTimes 5
    _ <- cut stop
    _ <- yieldTimes 5
    got <- recvTimes 2 ch
    _ <- Channel.close ch
    rest <- recvTimes 1 ch
    deferPure (got ++ rest))
  let got = run prog
  expectAll [
    expectEqual [Some 0, Some 2, None] got,
    expectEqual [None] !outcome,
  ]

-- A receiver of the value of `k` that gives up when `stop` is set.
recvOrGiveUp : Channel Int ->
  Event ->
  Ref (List (Int, Option (Option Int))) ->
  Int ->
  Async e Unit
recvOrGiveUp ch stop outcomes k = deferThen (until
  (waitEvent stop)
  (Channel.recv ch)) (got => note outcomes (k, got))

test "receivers that gave up between live ones leave the live ones their turns" =
  let outcomes = Ref []
  let prog : Async <> Unit = scope (owner => defer
    ch <- Channel.new 1
    stop <- liftIO (_ => newEvent ())
    never <- liftIO (_ => newEvent ())
    _ <- Scope.spawn owner (recvOrGiveUp ch never outcomes 1)
    _ <- yieldTimes 3
    _ <- spawnEach owner (map (k => recvOrGiveUp ch stop outcomes k) [2..=6])
    _ <- yieldTimes 3
    _ <- Scope.spawn owner (recvOrGiveUp ch never outcomes 7)
    _ <- yieldTimes 20
    _ <- cut stop
    _ <- yieldTimes 20
    sendAll ch [10, 20])
  let _ = run prog
  expectEqual
    [
      (1, Some (Some 10)),
      (2, None),
      (3, None),
      (4, None),
      (5, None),
      (6, None),
      (7, Some (Some 20)),
    ]
    (sortOn fst !outcomes)

-- The value is sent in the turn that sets `stop`, before the receiver has
-- woken to either: it wakes with its limit reached and its value in hand.
test "a value handed to a parked receiver is received though its limit was reached first" =
  let outcomes = Ref []
  let prog : Async <> Unit = scope (owner => defer
    ch <- Channel.new 1
    stop <- liftIO (_ => newEvent ())
    never <- liftIO (_ => newEvent ())
    _ <- Scope.spawn owner (recvOrGiveUp ch stop outcomes 1)
    _ <- yieldTimes 5
    _ <- Scope.spawn owner (recvOrGiveUp ch never outcomes 2)
    _ <- yieldTimes 5
    _ <- cut stop
    _ <- Channel.send ch 10
    Channel.close ch)
  let _ = run prog
  expectEqual [(1, Some (Some 10)), (2, Some None)] (sortOn fst !outcomes)

-- Waits on an idle channel `n` times, giving up after a millisecond each time.
pollIdle : Channel Int -> Int -> Async <Clock | e> Unit
pollIdle ch n =
  if n <= 0 then
    deferPure ()
  else
    deferThen (timeout (millis 1) (Channel.recv ch)) (_ => pollIdle ch (n - 1))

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
    never <- liftIO (_ => newEvent ())
    _ <- Scope.spawn owner (recvOrGiveUp ch never outcomes 1)
    _ <- yieldTimes 3
    _ <- pollIdle ch 20
    let size = receiverLine ch
    _ <- Channel.send ch 10
    deferPure size)
  let size = run prog
  expectAll [
    expectAtMost 3 size,
    expectEqual [(1, Some (Some 10))] !outcomes,
  ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "sleep" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "channel") ((mem "Channel" true) (mem "ChannelClosed" true) (mem "Line" true))))
(DUse false (UseAlias ("async" "channel") "Channel"))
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
(DTest false "values come out in the order they were sent" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 3)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (ELam (PWild) (EApp (EApp (EVar "recvTimes") (ELit (LInt 3))) (EVar "ch")))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 3))))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a channel refills as it is emptied, keeping the order" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))) (ELam (PWild) (EApp (EVar "drain") (EVar "ch")))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true)) (EApp (EVar "run") (EVar "prog"))))))
(DTypeSig false "sendCounting" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "sendCounting" ((PVar "ch") (PVar "sent") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "deferPure") (ELit LUnit))) (clause ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "x"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "sent")) (EBinOp "+" (EUnOp "!" (EVar "sent")) (ELit (LInt 1))))))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "xs"))))
(DTypeSig false "roomOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "roomOf" ((PVar "n")) (EBlock (DoLet false false (PVar "sent") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (EVar "n"))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "sendCounting") (EVar "ch")) (EVar "sent")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (ELet false (PVar "room") (EUnOp "!" (EVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "room"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")))) (DoExpr (EApp (EVar "run") (EVar "prog")))))
(DTest false "a capacity below 1 is taken as 1" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "roomOf") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "roomOf") (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "roomOf") (EUnOp "-" (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "roomOf") (ELit (LInt 2)))))))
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
(DTypeSig false "cut" (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "cut" ((PVar "stop")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))
(DTypeSig false "reached" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "reached" ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cut") (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EVar "task")))))))
(DTest false "an operation that can complete at once answers though its limit was reached before it began" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "reached") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "reached") (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "reached") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2))))) (ELam ((PVar "refused")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "reached") (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "closed")) (EApp (EVar "deferPure") (ETuple (EVar "sent") (EVar "got") (EVar "refused") (EVar "closed"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "Some") (EApp (EVar "Err") (EVar "ChannelClosed"))) (EApp (EVar "Some") (EVar "None")))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a send under a timeout answers at once when there is room, and on a closed channel" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5000)))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5000)))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2))))) (ELam ((PVar "refused")) (EApp (EVar "deferPure") (ETuple (EVar "sent") (EVar "refused") (EVar "got"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))) (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "Some") (EApp (EVar "Err") (EVar "ChannelClosed"))) (EApp (EVar "Some") (ELit (LInt 1))))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a send that waits on a full channel past its timeout answers None and leaves nothing in the channel" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 10)))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 2))) (EVar "ch"))) (ELam ((PVar "got")) (EApp (EVar "deferPure") (ETuple (EVar "sent") (EVar "got"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a send that waits on a full channel is cut when another task ends its region" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "cut") (EVar "stop")))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2)))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a receive under a timeout answers the oldest value at once, and None inside Some on a closed, empty channel" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5000)))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5000)))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "closed")) (EApp (EVar "deferPure") (ETuple (EVar "first") (EVar "closed"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "Some") (EVar "None")))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a receive that waits on an empty channel past its timeout answers None" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 10)))) (EApp (EVar "Channel.recv") (EVar "ch"))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a receive that waits on an empty channel is cut when another task ends its region" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "cut") (EVar "stop")))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch"))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a receiver that timed out does not take the value meant for the next one" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcomes")) (ETuple (ELit (LInt 1)) (EVar "got"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcomes")) (ETuple (ELit (LInt 2)) (EApp (EVar "Some") (EVar "got")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 30))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 42)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EVar "None")) (ETuple (ELit (LInt 2)) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 42))))))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EUnOp "!" (EVar "outcomes")))))))
(DTest false "a sender that gave up leaves no value behind and does not hold up the next one" (EBlock (DoLet false false (PVar "outcome") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 0)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "note") (EVar "outcome")) (EVar "sent")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2)))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cut") (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 2))) (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 1))) (EVar "ch"))) (ELam ((PVar "rest")) (EApp (EVar "deferPure") (EBinOp "++" (EVar "got") (EVar "rest"))))))))))))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 2))) (EVar "None"))) (EVar "got")) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None"))) (EUnOp "!" (EVar "outcome"))))))))
(DTypeSig false "recvOrGiveUp" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "recvOrGiveUp" ((PVar "ch") (PVar "stop") (PVar "outcomes") (PVar "k")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcomes")) (ETuple (EVar "k") (EVar "got"))))))
(DTest false "receivers that gave up between live ones leave the live ones their turns" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "never")) (EVar "outcomes")) (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "stop")) (EVar "outcomes")) (EVar "k")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 6)) true)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "never")) (EVar "outcomes")) (ELit (LInt 7))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cut") (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 10)) (ELit (LInt 20)))))))))))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 10))))) (ETuple (ELit (LInt 2)) (EVar "None")) (ETuple (ELit (LInt 3)) (EVar "None")) (ETuple (ELit (LInt 4)) (EVar "None")) (ETuple (ELit (LInt 5)) (EVar "None")) (ETuple (ELit (LInt 6)) (EVar "None")) (ETuple (ELit (LInt 7)) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 20))))))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EUnOp "!" (EVar "outcomes")))))))
(DTest false "a value handed to a parked receiver is received though its limit was reached first" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "stop")) (EVar "outcomes")) (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "never")) (EVar "outcomes")) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cut") (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 10))))) (ETuple (ELit (LInt 2)) (EApp (EVar "Some") (EVar "None"))))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EUnOp "!" (EVar "outcomes")))))))
(DTypeSig false "pollIdle" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "pollIdle" ((PVar "ch") (PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 1)))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam (PWild) (EApp (EApp (EVar "pollIdle") (EVar "ch")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "receiverLine" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyCon "Int")))
(DFunDef false "receiverLine" ((PCon "Channel" PWild PWild PWild PWild (PCon "Line" (PVar "waiting") PWild))) (EApp (EVar "length") (EUnOp "!" (EVar "waiting"))))
(DTest false "a receiver polling an idle channel does not grow the line" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "pollIdle") (EVar "ch")) (ELit (LInt 20)))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "receiverLine") (EVar "ch"))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "receivers giving up behind a live one do not grow the line" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "never")) (EVar "outcomes")) (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "pollIdle") (EVar "ch")) (ELit (LInt 20)))) (ELam (PWild) (ELet false (PVar "size") (EApp (EVar "receiverLine") (EVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "deferPure") (EVar "size"))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int")))) (DoLet false false (PVar "size") (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtMost") (ELit (LInt 3))) (EVar "size")) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 10))))))) (EUnOp "!" (EVar "outcomes"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Event" false) (mem "liftIO" false) (mem "newEvent" false) (mem "run" false) (mem "setEventInPlace" false) (mem "sleep" false) (mem "timeout" false) (mem "until" false) (mem "waitEvent" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "channel") ((mem "Channel" true) (mem "ChannelClosed" true) (mem "Line" true))))
(DUse false (UseAlias ("async" "channel") "Channel"))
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
(DTest false "values come out in the order they were sent" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 3)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (ELam (PWild) (EApp (EApp (EVar "recvTimes") (ELit (LInt 3))) (EVar "ch")))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 3))))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a channel refills as it is emptied, keeping the order" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))) (ELam (PWild) (EApp (EVar "drain") (EVar "ch")))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true)) (EApp (EVar "run") (EVar "prog"))))))
(DTypeSig false "sendCounting" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "sendCounting" ((PVar "ch") (PVar "sent") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EMethodRef "deferPure") (ELit LUnit))) (clause ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (EVar "x"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "sent")) (EBinOp "+" (EUnOp "!" (EVar "sent")) (ELit (LInt 1))))))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "xs"))))
(DTypeSig false "roomOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "roomOf" ((PVar "n")) (EBlock (DoLet false false (PVar "sent") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (EVar "n"))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "sendCounting") (EVar "ch")) (EVar "sent")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (ELet false (PVar "room") (EUnOp "!" (EVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Scope.cancel") (EVar "owner"))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "room"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")))) (DoExpr (EApp (EVar "run") (EVar "prog")))))
(DTest false "a capacity below 1 is taken as 1" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "roomOf") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "roomOf") (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "roomOf") (EUnOp "-" (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "roomOf") (ELit (LInt 2)))))))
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
(DTypeSig false "cut" (TyFun (TyCon "Event") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "cut" ((PVar "stop")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))
(DTypeSig false "reached" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "reached" ((PVar "task")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cut") (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EVar "task")))))))
(DTest false "an operation that can complete at once answers though its limit was reached before it began" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "reached") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "reached") (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "reached") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2))))) (ELam ((PVar "refused")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "reached") (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "closed")) (EApp (EMethodRef "deferPure") (ETuple (EVar "sent") (EVar "got") (EVar "refused") (EVar "closed"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "Some") (EApp (EVar "Err") (EVar "ChannelClosed"))) (EApp (EVar "Some") (EVar "None")))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a send under a timeout answers at once when there is room, and on a closed channel" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5000)))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5000)))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2))))) (ELam ((PVar "refused")) (EApp (EMethodRef "deferPure") (ETuple (EVar "sent") (EVar "refused") (EVar "got"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))) (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "Some") (EApp (EVar "Err") (EVar "ChannelClosed"))) (EApp (EVar "Some") (ELit (LInt 1))))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a send that waits on a full channel past its timeout answers None and leaves nothing in the channel" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 10)))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 2))) (EVar "ch"))) (ELam ((PVar "got")) (EApp (EMethodRef "deferPure") (ETuple (EVar "sent") (EVar "got"))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None")))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a send that waits on a full channel is cut when another task ends its region" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "cut") (EVar "stop")))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2)))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "ChannelClosed")) (TyCon "Unit")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a receive under a timeout answers the oldest value at once, and None inside Some on a closed, empty channel" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5000)))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5000)))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "closed")) (EApp (EMethodRef "deferPure") (ETuple (EVar "first") (EVar "closed"))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "Some") (EVar "None")))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a receive that waits on an empty channel past its timeout answers None" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 10)))) (EApp (EVar "Channel.recv") (EVar "ch"))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a receive that waits on an empty channel is cut when another task ends its region" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 2)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "cut") (EVar "stop")))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch"))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "a receiver that timed out does not take the value meant for the next one" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcomes")) (ETuple (ELit (LInt 1)) (EVar "got"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Channel.recv") (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcomes")) (ETuple (ELit (LInt 2)) (EApp (EVar "Some") (EVar "got")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 30))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 42)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EVar "None")) (ETuple (ELit (LInt 2)) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 42))))))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EUnOp "!" (EVar "outcomes")))))))
(DTest false "a sender that gave up leaves no value behind and does not hold up the next one" (EBlock (DoLet false false (PVar "outcome") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 0)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 1))))) (ELam ((PVar "sent")) (EApp (EApp (EVar "note") (EVar "outcome")) (EVar "sent")))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 2)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cut") (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 2))) (EVar "ch"))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.close") (EVar "ch"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "recvTimes") (ELit (LInt 1))) (EVar "ch"))) (ELam ((PVar "rest")) (EApp (EMethodRef "deferPure") (EBinOp "++" (EVar "got") (EVar "rest"))))))))))))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false false (PVar "got") (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 2))) (EVar "None"))) (EVar "got")) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None"))) (EUnOp "!" (EVar "outcome"))))))))
(DTypeSig false "recvOrGiveUp" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int")))))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "recvOrGiveUp" ((PVar "ch") (PVar "stop") (PVar "outcomes") (PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam ((PVar "got")) (EApp (EApp (EVar "note") (EVar "outcomes")) (ETuple (EVar "k") (EVar "got"))))))
(DTest false "receivers that gave up between live ones leave the live ones their turns" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "never")) (EVar "outcomes")) (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "spawnEach") (EVar "owner")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "stop")) (EVar "outcomes")) (EVar "k")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 6)) true)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "never")) (EVar "outcomes")) (ELit (LInt 7))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cut") (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (EApp (EApp (EVar "sendAll") (EVar "ch")) (EListLit (ELit (LInt 10)) (ELit (LInt 20)))))))))))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 10))))) (ETuple (ELit (LInt 2)) (EVar "None")) (ETuple (ELit (LInt 3)) (EVar "None")) (ETuple (ELit (LInt 4)) (EVar "None")) (ETuple (ELit (LInt 5)) (EVar "None")) (ETuple (ELit (LInt 6)) (EVar "None")) (ETuple (ELit (LInt 7)) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 20))))))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EUnOp "!" (EVar "outcomes")))))))
(DTest false "a value handed to a parked receiver is received though its limit was reached first" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "stop")) (EVar "outcomes")) (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "never")) (EVar "outcomes")) (ELit (LInt 2))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 5)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "cut") (EVar "stop"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 10)))) (ELam (PWild) (EApp (EVar "Channel.close") (EVar "ch")))))))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Unit")))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 10))))) (ETuple (ELit (LInt 2)) (EApp (EVar "Some") (EVar "None"))))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EUnOp "!" (EVar "outcomes")))))))
(DTypeSig false "pollIdle" (TyFun (TyApp (TyCon "Channel") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "pollIdle" ((PVar "ch") (PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 1)))) (EApp (EVar "Channel.recv") (EVar "ch")))) (ELam (PWild) (EApp (EApp (EVar "pollIdle") (EVar "ch")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "receiverLine" (TyFun (TyApp (TyCon "Channel") (TyVar "a")) (TyCon "Int")))
(DFunDef false "receiverLine" ((PCon "Channel" PWild PWild PWild PWild (PCon "Line" (PVar "waiting") PWild))) (EApp (EMethodRef "length") (EUnOp "!" (EVar "waiting"))))
(DTest false "a receiver polling an idle channel does not grow the line" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "pollIdle") (EVar "ch")) (ELit (LInt 20)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "receiverLine") (EVar "ch"))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "run") (EVar "prog"))))))
(DTest false "receivers giving up behind a live one do not grow the line" (EBlock (DoLet false false (PVar "outcomes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "Channel.new") (ELit (LInt 1)))) (ELam ((PVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "never")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "recvOrGiveUp") (EVar "ch")) (EVar "never")) (EVar "outcomes")) (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 3)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "pollIdle") (EVar "ch")) (ELit (LInt 20)))) (ELam (PWild) (ELet false (PVar "size") (EApp (EVar "receiverLine") (EVar "ch")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Channel.send") (EVar "ch")) (ELit (LInt 10)))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EVar "size"))))))))))))))))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") None)) (TyCon "Int")))) (DoLet false false (PVar "size") (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtMost") (ELit (LInt 3))) (EVar "size")) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LInt 10))))))) (EUnOp "!" (EVar "outcomes"))))))))
