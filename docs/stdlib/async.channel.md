# async.channel

Channels between tasks: a `Channel` is a bounded first-in first-out
queue that one task sends values into and another receives them from.

Import it in either form:

```
import async.channel                  -- Channel.send
import async.channel.{Channel, send}  -- send
```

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
then `recv` answers `None`.

To wait no longer than a time for either, put `async.timeout` around it,
as in `timeout (seconds 1) (Channel.recv ch)`. A `send` that is cut
leaves nothing in the channel and a `recv` that is cut takes nothing.

## Channels

### `Channel`

```
data Channel a  -- abstract: the constructors are not exported
```

A bounded first-in first-out queue of values between tasks.

Build one with `new`. The type is abstract: a channel is made, shared
among tasks, and passed to the operations of this module.

[Source of `Channel`](../../stdlib/async/channel.mdk#L74)

### `ChannelClosed`

```
data ChannelClosed
  = ChannelClosed
```

That the channel was closed, so the value was not sent.

Instances: `Eq`, `Debug`

[Source of `ChannelClosed`](../../stdlib/async/channel.mdk#L78)

### `new`

```
new : Int -> Async e (Channel a)
new n
```

Types: [`Async`](async.md#async-1)

A channel holding at most `n` values, made when the step runs.

An `n` below 1 is taken as 1. One `Async` value run twice makes a new
channel each time.

```medaka
> Async.run (deferThen (new 2) (ch => deferThen (send ch "hi") (_ => recv ch)))
Some "hi"
```

[Source of `new`](../../stdlib/async/channel.mdk#L87)

## Sending and receiving

### `send`

```
send : Channel a -> a -> Async e (Result ChannelClosed Unit)
send ch x
```

Types: [`Async`](async.md#async-1), [`Result`](core.md#result), [`ChannelClosed`](#channelclosed)

Puts `x` at the back of the channel, parking while the channel is full.

The answer is `Err ChannelClosed` when the channel is closed, whether
before the call or while the task was parked, and the value is then not
in the channel. Tasks parked on a full channel put their values in the
order they began to wait.

A send that is cancelled while it is parked, with its task or by an
`async.timeout` around it, leaves nothing in the channel and does not
hold up the tasks that wait after it.

```medaka
import async.{Async}
import async.channel as Channel
import async.channel.{Channel}

-- Sends every value, and closes the channel to say that there are no more.
produce : Channel a -> List a -> Async e Unit
produce ch [] = Channel.close ch
produce ch (x :: rest) = defer
  sent <- Channel.send ch x
  match sent
    Ok () => produce ch rest
    Err _ => deferPure ()
```

[Source of `send`](../../stdlib/async/channel.mdk#L125)

### `recv`

```
recv : Channel a -> Async e (Option a)
recv ch
```

Types: [`Async`](async.md#async-1), [`Option`](core.md#option)

The oldest value in the channel, parking while the channel is empty.

The answer is `None` once the channel is closed and every value sent
before the close has been received. Tasks parked on an empty channel
receive in the order they began to wait.

A receive that is cancelled while it is parked, with its task or by an
`async.timeout` around it, takes nothing, and the next value goes to the
task that waits after it.

```medaka
> Async.run (deferThen (new 4) (ch => deferThen (send ch 7) (_ => deferThen (close ch) (_ => deferThen (recv ch) (a => deferMap (b => (a, b)) (recv ch))))))
(Some 7, None)
```

[Source of `recv`](../../stdlib/async/channel.mdk#L141)

### `close`

```
close : Channel a -> Async e Unit
close ch
```

Types: [`Async`](async.md#async-1)

Closes the channel: no more values go in, and every parked task wakes.

Values already in the channel can still be received. A sender parked on
the full channel wakes with the channel closed, and a receiver parked on
the empty channel wakes with nothing to receive. Closing a closed channel
does nothing.

[Source of `close`](../../stdlib/async/channel.mdk#L151)

