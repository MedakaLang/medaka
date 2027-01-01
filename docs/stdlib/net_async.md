# net_async

TCP under the async scheduler: the `net` operations in a form that
parks the task instead of blocking, so many connections share one
thread.

Import it in either form:

```
import net_async          -- NetAsync.serve
import net_async.{serve}  -- serve
```

`connect`, `accept`, `recv`, `send`, and `sendAll` do what their `net`
namesakes do, as `Async` tasks that park until the socket is ready.
`serve` accepts connections in a loop, runs each one's handler as a task
of its own, and closes the connection when the handler finishes.
`serveIn` is the same loop with the handlers as tasks of a scope the
caller holds.

No operation here has a time limit of its own. Put `async.timeout` around
one to bound it, as in `timeout (seconds 5) (A.recv conn 4096)`, or
`async.until` to stop it on another wait. The answer is then `None` when
the limit came first. A `recv` or an `accept` that is cut has taken
nothing from its socket, a `send` that is cut has sent nothing, and a
`connect` that is cut has closed the socket it was making. A `sendAll`
that is cut may have sent part of its bytes.

The limit also comes first when it is found together with the bytes, as
it is when the program was busy for longer than the limit: the answer
is `None`, and the bytes are still in the socket. An operation written
directly under a limit tries its socket before the limit can cut it,
also when the limit was reached before it began. So
`timeout (millis 0) (A.recv conn 4096)` answers the bytes that are
there without waiting, and a caller that would rather have them than
the `None` asks once more that way.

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

Types: [`Async`](async.md#async-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Connection`](net.md#connection)

Connects to `host` on `port`, parking until the connection is made.

Looking up `host` parks the task too, so a slow name server holds up no
other task, and the addresses it resolves to are tried in turn. When the result is an `Err`, the socket has already
been closed, so the caller has nothing to release.

```medaka
import async.{Async, liftIO, timeout}
import net_async as A
import time.duration.{seconds}

main : Async <Clock, Net "example.com", Stdout, Stderr> Unit
main = defer
  found <- timeout (seconds 5) (A.connect "example.com" 80)
  match found
    Some (Ok conn) => defer
      liftIO (_ => putStrLn "connected")
      A.close conn
      deferPure ()
    Some (Err e) => liftIO (_ => fail (display e))
    None => liftIO (_ => fail "no answer in five seconds")

fail : String -> <Stderr> a
fail message =
  ePutStrLn message
  exit 1
```

[Source of `connect`](../../stdlib/net_async.mdk#L108)

## `accept`

```
accept : Listener a -> Async <Clock, Net a | e> (Result IoError (Connection a))
accept lis
```

Types: [`Listener`](net.md#listener), [`Async`](async.md#async-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Connection`](net.md#connection)

Accepts the next connection, parking until one arrives.

The connection is at the listener's authority: it is reached through the
address the listener was granted.

[Source of `accept`](../../stdlib/net_async.mdk#L163)

## `recv`

```
recv : Connection h -> Int -> Async <Clock, Net h | e> (Result IoError Bytes)
recv conn n
```

Types: [`Connection`](net.md#connection), [`Async`](async.md#async-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Bytes`](bytes.md#bytes-1)

Receives up to `n` bytes, parking until some arrive.

The result holds what arrived, which may be fewer than `n` bytes. An
empty result means the peer has closed the connection, unless `n` is zero:
that asks for nothing, and the answer is empty at once. A negative `n` is
an error.

[Source of `recv`](../../stdlib/net_async.mdk#L190)

## `send`

```
send : Connection h -> Bytes -> Async <Clock, Net h | e> (Result IoError Int)
send conn bytes
```

Types: [`Connection`](net.md#connection), [`Bytes`](bytes.md#bytes-1), [`Async`](async.md#async-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Sends as much of `bytes` as the socket takes at once, parking until it
takes some. The result is the number of bytes sent, which may be fewer
than given; `sendAll` is the form that sends everything.

[Source of `send`](../../stdlib/net_async.mdk#L225)

## `sendAll`

```
sendAll : Connection h -> Bytes -> Async <Clock, Net h | e> (Result IoError Unit)
sendAll conn bytes
```

Types: [`Connection`](net.md#connection), [`Bytes`](bytes.md#bytes-1), [`Async`](async.md#async-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Sends every byte, parking as needed.

[Source of `sendAll`](../../stdlib/net_async.mdk#L263)

## `sendString`

```
sendString : Connection h -> String -> Async <Clock, Net h | e> (Result IoError Unit)
sendString conn s
```

Types: [`Connection`](net.md#connection), [`Async`](async.md#async-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Sends a string as UTF-8, parking as needed.

[Source of `sendString`](../../stdlib/net_async.mdk#L300)

## `close`

```
close : Connection h -> Async <Net h | e> (Result IoError Unit)
close conn
```

Types: [`Connection`](net.md#connection), [`Async`](async.md#async-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Closes a connection. A task parked on it wakes with an error of kind
`io_error.Closed`, which any later operation but a second `close` gives too.

[Source of `close`](../../stdlib/net_async.mdk#L308)

## `closeListener`

```
closeListener : Listener a -> Async <Net a | e> (Result IoError Unit)
closeListener lis
```

Types: [`Listener`](net.md#listener), [`Async`](async.md#async-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Closes a listener. A task parked in `accept` on it wakes with an error,
which ends a `serve` loop.

[Source of `closeListener`](../../stdlib/net_async.mdk#L314)

## `serve`

```
serve : Listener a -> (Connection a -> Async <Clock, Net a | e> (Result IoError Unit)) -> Async <Clock, Net a | e> (Result IoError Unit)
serve lis handle
```

Types: [`Listener`](net.md#listener), [`Connection`](net.md#connection), [`Async`](async.md#async-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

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

```medaka
import async.{Async, liftIO}
import bytes as B
import io_error.{IoError}
import net as Net
import net.{Connection}
import net_async as A

-- Sends back what the client sends.
echo : Connection h -> Async <Clock, Net h | e> (Result IoError Unit)
echo conn = defer
  got <- A.recv conn 4096
  match got
    Err e => deferPure (Err e)
    Ok piece if B.isEmpty piece => deferPure (Ok ())
    Ok piece => defer
      sent <- A.sendAll conn piece
      match sent
        Ok () => echo conn
        Err e => deferPure (Err e)

main : Async <Clock, Net "127.0.0.1"> Unit
main = defer
  let listener = resultOrPanic "listen" (Net.listen "127.0.0.1" 7000)
  ended <- A.serve listener echo
  liftIO (_ => resultOrPanic "serve" ended)
```

[Source of `serve`](../../stdlib/net_async.mdk#L363)

## `serveIn`

```
serveIn : Scope -> Listener a -> (Connection a -> Async <Clock, Net a | e> (Result IoError Unit)) -> Async <Clock, Net a | e> (Result IoError Unit)
serveIn owner lis handle
```

Types: [`Scope`](async.md#scope), [`Listener`](net.md#listener), [`Connection`](net.md#connection), [`Async`](async.md#async-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

The accept loop of `serve`, with the handlers as tasks of `owner`, a
scope the caller holds.

It answers the error that ended the loop as soon as `accept` fails, while
the handlers are still running. They are tasks of `owner`: the end of its
scope waits for them, and `Scope.cancel owner` stops them. So a caller that
hears its listener has failed decides what becomes of the open
connections, where `serve` lets every one of them end first. Cancelling
the task that runs the loop stops the loop and not the handlers.

[Source of `serveIn`](../../stdlib/net_async.mdk#L378)

