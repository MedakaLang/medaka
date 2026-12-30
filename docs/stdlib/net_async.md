# net_async

TCP under the async scheduler: the `net` operations in a form that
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
program built with `medaka build`.

## `connect`

```
connect : (host : String) -> Int -> Async <Clock, Net host | e> (Result IoError (Connection host))
connect host port
```

Connects to `host` on `port`, parking until the connection is made.

Looking up `host` parks the task too, so a slow name server holds up no
other task, and the addresses it resolves to are tried in turn. When the result is an `Err`, the socket has already
been closed, so the caller has nothing to release.

## `connectWithin`

```
connectWithin : Duration -> (host : String) -> Int -> Async <Clock, Net host | e> (Result IoError (Connection host))
connectWithin d host port
```

`connect` that gives up after `d`, the lookup of `host` included, with an
error of kind `io_error.TimedOut`.

## `connectUntil`

```
connectUntil : Deadline -> CancelToken -> (host : String) -> Int -> Async <Clock, Net host | e> (Result IoError (Connection host))
connectUntil deadline token host port
```

`connect` that gives up once `deadline` has passed or `token` is
cancelled.

A passed deadline gives an error of kind `io_error.TimedOut` and a
cancelled token one of kind `io_error.Interrupted`, with cancellation
reported first when both hold. The socket has been closed in either
case.

## `accept`

```
accept : Listener a -> Async <Clock, Net a | e> (Result IoError (Connection a))
accept lis
```

Accepts the next connection, parking until one arrives.

The connection is at the listener's authority: it is reached through the
address the listener was granted.

## `recv`

```
recv : Connection h -> Int -> Async <Clock, Net h | e> (Result IoError Bytes)
recv conn n
```

Receives up to `n` bytes, parking until some arrive.

The result holds what arrived, which may be fewer than `n` bytes. An
empty result means the peer has closed the connection, unless `n` is zero:
that asks for nothing, and the answer is empty at once. A negative `n` is
an error.

## `recvWithin`

```
recvWithin : Duration -> Connection h -> Int -> Async <Clock, Net h | e> (Result IoError Bytes)
recvWithin d conn n
```

`recv` that gives up after `d` with an error of kind
`io_error.TimedOut`.

## `recvUntil`

```
recvUntil : Deadline -> CancelToken -> Connection h -> Int -> Async <Clock, Net h | e> (Result IoError Bytes)
recvUntil deadline token conn n
```

`recv` that gives up once `deadline` has passed or `token` is
cancelled.

A passed deadline gives an error of kind `io_error.TimedOut` and a
cancelled token one of kind `io_error.Interrupted`, with cancellation
reported first when both hold. Bytes that have already arrived are
answered rather than given up.

## `send`

```
send : Connection h -> Bytes -> Async <Clock, Net h | e> (Result IoError Int)
send conn bytes
```

Sends as much of `bytes` as the socket takes at once, parking until it
takes some. The result is the number of bytes sent, which may be fewer
than given; `sendAll` is the form that sends everything.

## `sendAll`

```
sendAll : Connection h -> Bytes -> Async <Clock, Net h | e> (Result IoError Unit)
sendAll conn bytes
```

Sends every byte, parking as needed.

## `sendAllWithin`

```
sendAllWithin : Duration -> Connection h -> Bytes -> Async <Clock, Net h | e> (Result IoError Unit)
sendAllWithin d conn bytes
```

`sendAll` that gives up after `d` with an error of kind
`io_error.TimedOut`.

## `sendAllUntil`

```
sendAllUntil : Deadline -> CancelToken -> Connection h -> Bytes -> Async <Clock, Net h | e> (Result IoError Unit)
sendAllUntil deadline token conn bytes
```

`sendAll` that gives up once `deadline` has passed or `token` is
cancelled.

A passed deadline gives an error of kind `io_error.TimedOut` and a
cancelled token one of kind `io_error.Interrupted`, with cancellation
reported first when both hold. Part of `bytes` may have been sent by
then.

## `sendString`

```
sendString : Connection h -> String -> Async <Clock, Net h | e> (Result IoError Unit)
sendString conn s
```

Sends a string as UTF-8, parking as needed.

## `close`

```
close : Connection h -> Async <Net h | e> (Result IoError Unit)
close conn
```

Closes a connection. A task parked on it wakes with an error of kind
`io_error.Closed`, which any later operation but a second `close` gives too.

## `closeListener`

```
closeListener : Listener a -> Async <Net a | e> (Result IoError Unit)
closeListener lis
```

Closes a listener. A task parked in `accept` on it wakes with an error,
which ends a `serve` loop.

## `serve`

```
serve : Listener a -> (Connection a -> Async <Clock, Net a | e> (Result IoError Unit)) -> Async <Clock, Net a | e> (Result IoError Unit)
serve lis handle
```

Accepts connections until `accept` fails, running `handle` on each in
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
the handlers with it.

## `serveIn`

```
serveIn : Scope -> Listener a -> (Connection a -> Async <Clock, Net a | e> (Result IoError Unit)) -> Async <Clock, Net a | e> (Result IoError Unit)
serveIn owner lis handle
```

The accept loop of `serve`, with the handlers as tasks of `owner`, a
scope the caller holds.

It answers the error that ended the loop as soon as `accept` fails, while
the handlers are still running. They are tasks of `owner`: the end of its
scope waits for them, and `Scope.cancel owner` stops them. So a caller that
hears its listener has failed decides what becomes of the open
connections, where `serve` lets every one of them end first. Cancelling
the task that runs the loop stops the loop and not the handlers.

