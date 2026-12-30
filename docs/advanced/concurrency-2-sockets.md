# Concurrency II: Sockets

The [previous chapter](concurrency-1-tasks.md) used `sleep` as its only way of
waiting. This one waits on the network. It builds a small TCP server and two
clients in one program, with each connection handled by a task of its own, and
then looks at the three things a networked program has to get right: not
blocking, giving up after a time limit, and shutting down.

Networking works in a program built with `medaka build`. The interpreter does
not provide sockets, so `medaka run` refuses these programs before they start,
and the examples here are checked by the compiler and shown with the output of
the built program.

## Two modules

There are two socket modules, with the same operation names.

[`net`](../stdlib/net.md) is the blocking one. `net.recv` does not return until
bytes arrive, and while it waits, the whole program waits. That is fine for a
client that does one thing at a time.

[`net_async`](../stdlib/net_async.md) is the one for tasks. Its `recv` is a task
that parks until bytes arrive, so other tasks run in the meantime. Because the
names are shared, import it with an alias. The examples use `A`.

The types are shared too. A `Connection` and a `Listener` mean the same thing in
both modules, so a listener opened with `net.listen` can be served with
`net_async`.

## An echo server and two clients

```medaka
import async.{Async, await, concurrent, liftIO, sleep, timeout}
import async.scope.{Scope, scope}
import bytes as B
import bytes.{Bytes}
import io_error.{IoError}
import net.{Connection, listen, listenPort}
import net_async as A
import time.duration.{millis}

say : String -> Async <Stdout | e> Unit
say s = liftIO (_ => putStrLn s)

echo : Connection h -> Async <Clock, Net h | e> (Result IoError Unit)
echo conn = deferThen (A.recv conn 64) (received => match received
  Err e => deferPure (Err e)
  Ok bytes =>
    if B.isEmpty bytes then
      deferPure (Ok ())
    else
      deferThen (A.sendAll conn bytes) (_ => echo conn))

textOf : Option (Result IoError Bytes) -> String
textOf None = "no reply in time"
textOf (Some (Ok bytes)) = optionOr "(not text)" (B.decodeUtf8 bytes)
textOf (Some (Err e)) = "error: \{e}"

client : String -> Int -> Int -> Async <Clock, Net "127.0.0.1", Stdout | e> Unit
client name port pause = defer
  opened <- A.connect "127.0.0.1" port
  match opened
    Err e => say "\{name}: \{e}"
    Ok conn => defer
      sleep (millis pause)
      _ <- A.sendString conn "hello from \{name}"
      reply <- timeout (millis 2000) (A.recv conn 64)
      say "\{name} got: \{textOf reply}"
      _ <- A.close conn
      deferPure ()

main : Async <Clock, Net "127.0.0.1", Stdout> Unit
main = defer
  opened <- liftIO (_ => listen "127.0.0.1" 0)
  match opened
    Err e => say "listen failed: \{e}"
    Ok listener => scope (owner => defer
      port <- liftIO (_ => resultOr 0 (listenPort listener))
      server <- Scope.spawnTask owner (A.serve listener echo)
      _ <- concurrent [client "slow" port 400, client "fast" port 20]
      _ <- A.closeListener listener
      _ <- await server
      say "server stopped")
```

```
$ medaka build echo.mdk -o echo
built echo.mdk -> echo
$ ./echo
fast got: hello from fast
slow got: hello from slow
server stopped
```

The slow client connected first and then slept for 400 milliseconds before
sending anything. The fast client connected after it and was answered first.
One thread served both, and a connection that was idle did not hold up one that
was not.

The program has four parts.

**The handler.** `echo` is what the server does with one connection. It receives
up to 64 bytes, sends them back, and repeats, until `recv` returns an empty
result, which means the other side closed the connection. Every step is a task,
so the handler parks whenever it has to wait for its peer. It is written with
`deferThen` directly because each step decides what happens next.

**The accept loop.** `A.serve listener echo` accepts connections until the
listener is closed. For each one it starts the handler as a new task, and closes
the connection when the handler finishes. A handler that returns an `Err` ends
that one connection and the loop carries on.

**The clients.** Each connects, waits, sends a line, and reads the reply.
`A.connect` is the parking form of `net.connect`, and the `timeout` around
`A.recv` gives the reply two seconds to arrive.

**The top task.** `main` opens the listener, starts the server with
`Scope.spawnTask` so that it has a handle to it, runs both clients with `concurrent`, and shuts
down in order.

The listener is opened on port `0`, which asks the system for any free port, and
`listenPort` reports the one it chose. A real server would name its port. A
program that is both server and client, like this one, or a test, should not.

## Not blocking

A task that blocks the thread stops every other task. In this program two calls
do block, and both are deliberate.

`listen` and `listenPort` come from `net`, wrapped in `liftIO`. Opening a
listener does not wait on anyone, so there is nothing to park for.

The call that would have mattered is `connect`. `net.connect` blocks until the
connection is made, and for an unreachable host that can be a long time, during
which no other task runs. `A.connect` parks instead. One part of it still
blocks: looking up the address for a host name. For a literal address such as
`"127.0.0.1"` there is nothing to look up.

The rule is to use the `net_async` form of anything that waits on the other side
of a connection: `connect`, `accept`, `recv`, `send`. The plain `net` forms are
for programs that are not built from tasks.

## Time limits

A peer that stops responding leaves a `recv` parked forever, and the deadlock
check from the last chapter cannot see it, because a socket might always receive
something later. Network waits need a limit.

No operation of `net_async` has a limit of its own. The limit is
[`timeout`](../stdlib/async.md#timeout) from the last chapter, put around an
operation that can wait on a peer: a `connect`, a `recv` or a `sendAll`. It
answers `None` when the time passed first, and `Some` of the operation's own
`Result` otherwise. The clients above read their reply with
`timeout (millis 2000) (A.recv conn 64)`, so a server that never replied would
cost each client two seconds and a `None`, and the program would still end.

A `recv` that is cut has taken nothing from the socket: bytes that arrive later
are there for the next `recv`. A `sendAll` that is cut may have sent part of its
bytes, so the connection is only good for closing. Either way the connection is
still open. Close it, or the other side is left waiting in turn. A `connect`
that is cut has closed its socket, and there is nothing to close.

One `timeout` can go around a whole exchange, when the limit is on the work
and not on each step of it:

```medaka
import async.{Async, timeout}
import bytes.{Bytes}
import io_error.{IoError}
import net.{Connection}
import net_async as A
import time.duration.{seconds}

ask : Connection h ->
  Bytes ->
  Async <Clock, Net h | e> (Option (Result IoError Bytes))
ask conn question = timeout (seconds 5) (defer
  sent <- A.sendAll conn question
  match sent
    Err e => deferPure (Err e)
    Ok () => A.recv conn 4096)
```

## Shutting down

The end of `main` does three things in order, and the order matters.

1. `concurrent` returns once both clients are done, so no one is still using the
   server.
2. `A.closeListener` closes the listener. The accept loop, parked waiting for a
   connection that will not come, wakes with an error, which is how `serve`
   ends. It ends once the handlers that are still running have finished: the
   handlers belong to `serve`, so a connection that is open when the listener
   closes is served to its end.
3. `await server` waits for the server task to finish.

Leave out the second step and the program never ends. `serve` would stay parked
in `accept`, and a program that is a task finishes only when all its tasks have.
A server that is meant to run until it is killed can simply end with the `serve`
task, and the question does not arise.

`serve` waits for its handlers after any error that ends the loop, so a caller
learns that the listener has failed only when the last open connection has
ended. `A.serveIn owner listener echo` is the same loop with the handlers as
tasks of `owner`, a scope you hold. It answers as soon as `accept` fails, and
you choose what becomes of the open connections: the end of the scope waits for
them, and `Scope.cancel owner` closes them.

## The row names the peer

The types in this program say more than "uses the network". The row of `client`
is `<Clock, Net "127.0.0.1", Stdout | e>`: it reaches one address. `echo` has the
row `<Clock, Net h | e>` for a `Connection h`, which says it uses the network
only through the connection it was given, at whatever authority that connection
has. This is the parameterized `Net` label from
[Parameters and Authority](effects-4-authority.md), carried through a data type
as in [Authority in Data](effects-5-data.md).

It reaches the manifest unchanged:

```
$ medaka manifest echo.mdk
[package.capabilities]
Clock = true
Net = "127.0.0.1"
Stdout = true
```

A program that connected somewhere else, anywhere in its code or in a library it
calls, would show that here. `Clock` is in the row because a parked socket
operation is a timed wait.

The [next chapter](concurrency-3-processes.md) applies the same pattern, tasks
that park with a time limit, to running other programs.
