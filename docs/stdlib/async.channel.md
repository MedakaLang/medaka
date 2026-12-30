# async.channel

Channels between tasks: a `Channel` is a bounded first-in first-out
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
import async.{Async, run}
import async.channel.{Channel}
import async.scope.{Scope, scope}

produce : Channel Int -> Int -> Async e Unit
produce ch k =
  if k > 3 then Channel.close ch
  else deferThen (Channel.send ch k) (_ => produce ch (k + 1))

consume : Channel Int -> Int -> Async e Int
consume ch total = deferThen (Channel.recv ch) (got => match got
  Some k => consume ch (total + k)
  None => deferPure total)

main = println (debug (run (scope (owner => defer
  ch <- Channel.new 2
  Scope.spawn owner (produce ch 1)
  consume ch 0))))
```

This prints 6. Closing is how a sender says it is done: after `close`
no more values go in, the values already queued still come out, and
then `recv` answers `None`. `sendUntil` and `recvUntil` also stop at a
`Deadline` of the `async.deadline` module or a `CancelToken` of the
`async.cancel_token` module.

## Channels

### `Channel`

```
data Channel a  -- abstract: the constructors are not exported
```

A bounded first-in first-out queue of values between tasks.

Build one with `new`. The type is abstract: a channel is made, shared
among tasks, and passed to the operations of this module.

### `ChannelClosed`

```
data ChannelClosed
  = ChannelClosed
```

That the channel was closed, so the value was not sent.

Instances: `Eq`, `Debug`

### `SendResult`

```
data SendResult
  = Sent
  | SendClosed
  | SendTimedOut
  | SendCancelled
```

How `sendUntil` ended: `Sent` once the value is in the channel, or the
reason it was not sent.

Instances: `Eq`, `Debug`

### `RecvResult`

```
data RecvResult a
  = Received a
  | RecvClosed
  | RecvTimedOut
  | RecvCancelled
```

How `recvUntil` ended: `Received` with the oldest value, or the reason
there was none.

Instances: `Eq`, `Debug`

### `new`

```
new : Int -> Async e (Channel a)
new n
```

A channel holding at most `n` values, made when the step runs.

An `n` below 1 is taken as 1. One `Async` value run twice makes a new
channel each time.

```medaka
> Async.run (deferThen (new 2) (ch => deferThen (send ch "hi") (_ => recv ch)))
Some "hi"
```

## Sending and receiving

### `send`

```
send : Channel a -> a -> Async e (Result ChannelClosed Unit)
send ch x
```

Puts `x` at the back of the channel, parking while the channel is full.

The answer is `Err ChannelClosed` when the channel is closed, whether
before the call or while the task was parked, and the value is then not
in the channel. Tasks parked on a full channel put their values in the
order they began to wait.

### `recv`

```
recv : Channel a -> Async e (Option a)
recv ch
```

The oldest value in the channel, parking while the channel is empty.

The answer is `None` once the channel is closed and every value sent
before the close has been received. Tasks parked on an empty channel
receive in the order they began to wait.

```medaka
> Async.run (deferThen (new 4) (ch => deferThen (send ch 7) (_ => deferThen (close ch) (_ => deferThen (recv ch) (a => deferMap (b => (a, b)) (recv ch))))))
(Some 7, None)
```

### `sendUntil`

```
sendUntil : Channel a -> a -> Deadline -> CancelToken -> Async <Clock | e> SendResult
sendUntil ch x deadline token
```

Puts `x` at the back of the channel, parking while it is full, and
gives up once `deadline` passes or `token` is cancelled.

A value that can go into the channel is sent even when the deadline has
passed or the token is cancelled. Otherwise a closed channel is reported
first, then cancellation, then the deadline. A send that gives up leaves
nothing in the channel and does not hold up the tasks that wait after
it.

### `recvUntil`

```
recvUntil : Channel a -> Deadline -> CancelToken -> Async <Clock | e> (RecvResult a)
recvUntil ch deadline token
```

The oldest value in the channel, parking while it is empty, or the
reason there was none once `deadline` passes or `token` is cancelled.

A value that is in the channel is received even when the deadline has
passed, the token is cancelled or the channel is closed. Otherwise a
closed channel is reported first, then cancellation, then the deadline.
A receive that gives up takes nothing, and the next value goes to the
task that waits after it.

```medaka
> Async.run (deferThen (new 1) (ch => deferThen (send ch 5) (_ => recvUntil ch Deadline.never CancelToken.never)))
Received 5
```

### `close`

```
close : Channel a -> Async e Unit
close ch
```

Closes the channel: no more values go in, and every parked task wakes.

Values already in the channel can still be received. A sender parked on
the full channel wakes with the channel closed, and a receiver parked on
the empty channel wakes with nothing to receive. Closing a closed channel
does nothing.

