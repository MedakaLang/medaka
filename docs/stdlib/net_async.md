# net_async

TCP under the async scheduler: the `net` operations in a form that
parks the task instead of blocking, so many connections share one
thread.

`connect`, `accept`, `recv`, `send`, and `sendAll` do what their `net`
namesakes do, as `Async` tasks that park until the socket is ready.
`connectWithin`, `recvWithin` and `sendAllWithin` give up after a
`Duration` with `Err "EAGAIN: timed out"`. `serve` accepts connections in a
loop, runs each one's handler as a task of its own, and closes the
connection when the handler finishes.

The names are the same as in `net`, so import the module qualified, as
`import net_async as A`, and call each one through the alias. Run the
program with `async.runAsync`, or write a `main : Async e Unit`.

Every operation performs `Net` at the authority of the socket it uses,
and one that parks also performs `Clock`. Networking works only in a
program built with `medaka build`.

## `connect`

```
connect : (host : String) -> Int -> Async <Clock, Net host | e> (Result String (Connection host))
connect host port
```

Connects to `host` on `port`, parking until the connection is made.

Each address `host` resolves to is tried in turn, the next one when the
attempt on the one before it fails, all within the one wait
(`connectWithin`'s `d` bounds them together). An address that never
answers holds the dial, and the addresses after it are not tried. An
`Err` is the last address's failure.

Looking up the address of `host` still blocks. Only the connection
attempt parks, which is the part an unreachable or overloaded peer can
hold up for a long time. When the result is an `Err`, the socket has
already been closed, so the caller has nothing to release.

## `connectWithin`

```
connectWithin : Duration -> (host : String) -> Int -> Async <Clock, Net host | e> (Result String (Connection host))
connectWithin d host port
```

`connect` that gives up after `d` with `Err "EAGAIN: timed out"`.

## `accept`

```
accept : Listener a -> Async <Clock, Net a | e> (Result String (Connection a))
accept lis
```

Accepts the next connection, parking until one arrives.

The connection is at the listener's authority: it is reached through the
address the listener was granted.

## `recv`

```
recv : Connection h -> Int -> Async <Clock, Net h | e> (Result String Bytes)
recv conn n
```

Receives up to `n` bytes, parking until some arrive.

The result holds what arrived, which may be fewer than `n` bytes. An
empty result means the peer has closed the connection.

## `recvWithin`

```
recvWithin : Duration -> Connection h -> Int -> Async <Clock, Net h | e> (Result String Bytes)
recvWithin d conn n
```

`recv` that gives up after `d` with `Err "EAGAIN: timed out"`.

## `send`

```
send : Connection h -> Bytes -> Async <Clock, Net h | e> (Result String Int)
send conn bytes
```

Sends as much of `bytes` as the socket takes at once, parking until it
takes some. The result is the number of bytes sent, which may be fewer
than given; `sendAll` is the form that sends everything.

## `sendAll`

```
sendAll : Connection h -> Bytes -> Async <Clock, Net h | e> (Result String Unit)
sendAll conn bytes
```

Sends every byte, parking as needed.

## `sendAllWithin`

```
sendAllWithin : Duration -> Connection h -> Bytes -> Async <Clock, Net h | e> (Result String Unit)
sendAllWithin d conn bytes
```

`sendAll` that gives up after `d` with `Err "EAGAIN: timed out"`.

## `sendString`

```
sendString : Connection h -> String -> Async <Clock, Net h | e> (Result String Unit)
sendString conn s
```

Sends a string as UTF-8, parking as needed.

## `close`

```
close : Connection h -> Async <Net h | e> (Result String Unit)
close conn
```

Closes a connection.

## `closeListener`

```
closeListener : Listener a -> Async <Net a | e> (Result String Unit)
closeListener lis
```

Closes a listener. A task parked in `accept` on it wakes with an error,
which ends a `serve` loop.

## `serve`

```
serve : Listener a -> (Connection a -> Async <Clock, Net a | e> (Result String Unit)) -> Async <Clock, Net a | e> (Result String Unit)
serve lis handle
```

Accepts connections until `accept` fails, running `handle` on each in
a task of its own and closing the connection when the handler finishes.

A failure in `handle` closes that connection and the loop continues. A
failure in `accept`, including the listener being closed, ends the loop
with the error.

