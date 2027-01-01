# net

TCP connections and name resolution.

Import it in either form:

```
import net            -- Net.connect
import net.{connect}  -- connect
```

`connect` opens a connection and `listen` and `accept` receive them.
`Connection` and `Listener` are distinct handle types, so one cannot be
passed where the other is expected. `sendAll` and `recvAll`
loop until every byte is transferred, and `sendString`, `recvString`,
`sendLine`, and `recvLine` work in UTF-8 text. `withConnection`,
`withListener`, and `serve` close their handle when the body
finishes, on the `Ok` and `Err` paths alike.

Every operation returns `Result IoError a`. A failed `connect` or
`listen` names the host and port it was given as the error's subject;
a failed operation on a handle has no subject.

A host is a name or an address. An IPv4 address is written as four
decimal numbers with no leading zeros. The other spellings some systems
accept, such as `127.1`, `010.0.0.1` and `2130706433`, are an error of
kind `io_error.InvalidInput`: the system would read them as a different address
from the one they seem to name.

A `Net` bound such as `<Net "example.com">` holds when the program runs. A
host outside it is an error of kind `io_error.NotCapable`, and is not looked
up. The bound is of the name, not of the addresses it resolves to.

Networking works only in a program built for the native backend: the
interpreter does not bind the `net` primitives, and the WebAssembly
backend rejects a program that imports this module.

## Handles

### `Connection`

```
type Connection (h : Authority Net) = Socket h
```

Types: [`Socket`](core.md#socket)

A connected TCP socket, from `connect` or `accept`, at the authority of
the host it reaches.

[Source of `Connection`](../../stdlib/net.mdk#L56)

### `Listener`

```
type Listener (a : Authority Net) = ListenSocket a
```

Types: [`ListenSocket`](core.md#listensocket)

A listening TCP socket, from `listen`, at the authority of its address.

[Source of `Listener`](../../stdlib/net.mdk#L59)

### `Shutdown`

```
data Shutdown
  = ShutdownRead
  | ShutdownWrite
  | ShutdownBoth
```

Which direction of a connection `shutdown` closes.

[Source of `Shutdown`](../../stdlib/net.mdk#L62)

## Clients

### `joinHostPort`

```
joinHostPort : String -> Int -> String
joinHostPort host port
```

A host and a port as one text, `host:port`.

A host with a colon in it, an IPv6 address, goes in brackets so that
its colons are not read as the port's.

```medaka
> joinHostPort "example.com" 443
"example.com:443"
> joinHostPort "::1" 8080
"[::1]:8080"
```

[Source of `joinHostPort`](../../stdlib/net.mdk#L75)

### `resolve`

```
resolve : (host : String) -> <Net host> Result IoError (List IpAddr)
resolve host
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`IpAddr`](net.ip_addr.md#ipaddr)

The addresses a host name resolves to.

`resolve "localhost"` gives the loopback addresses, such as `127.0.0.1`
and `::1`, in an order the host's resolver chooses.

```medaka
import net.{resolve}

main = match resolve "example.com"
  Ok addresses => each println addresses
  Err e =>
    ePutStrLn "no address: \{e}"
    exit 1
```

[Source of `resolve`](../../stdlib/net.mdk#L94)

### `connect`

```
connect : (host : String) -> Int -> <Net host> Result IoError (Connection host)
connect host port
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Connection`](#connection)

A connection to `host` on `port`.

The host name is resolved first. `withConnection` is the form that
closes the connection for you.

```medaka
import net as Net

main = match Net.connect "localhost" 5432
  Ok conn =>
    println "the database answers"
    resultOrPanic "close" (Net.close conn)
  Err e =>
    ePutStrLn "the database is not reachable: \{e}"
    exit 1
```

[Source of `connect`](../../stdlib/net.mdk#L126)

## Servers

### `listen`

```
listen : (addr : String) -> Int -> <Net addr> Result IoError (Listener addr)
listen addr port
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Listener`](#listener)

A listener bound to `addr` on `port`.

Port `0` lets the system pick a free port; `listenPort` reports which.

[Source of `listen`](../../stdlib/net.mdk#L136)

### `listenPort`

```
listenPort : Listener a -> <Net a> Result IoError Int
listenPort lis
```

Types: [`Listener`](#listener), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

The port a listener is bound to.

```medaka
import net as Net

main =
  Net.withListener "127.0.0.1" 0 (listener =>
      map
        (port => println "listening on port \{port}")
        (Net.listenPort listener))
    |> resultOrPanic "listen"
```

[Source of `listenPort`](../../stdlib/net.mdk#L153)

### `accept`

```
accept : Listener a -> <Net a> Result IoError (Connection a)
accept lis
```

Types: [`Listener`](#listener), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Connection`](#connection)

Waits for the next connection to a listener.

The connection is at the listener's authority: it is reached through the
address the listener was granted.

```medaka
import net as Net

-- Answers one client and stops.
main =
  Net.withListener "127.0.0.1" 7000 (listener => do
      conn <- Net.accept listener
      Net.sendLine conn "hello"
      Net.close conn)
    |> resultOrPanic "greeter"
```

[Source of `accept`](../../stdlib/net.mdk#L173)

## Transfer

### `send`

```
send : Connection h -> Bytes -> <Net h> Result IoError Int
send conn bs
```

Types: [`Connection`](#connection), [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Sends bytes in one call. The result is the number of bytes written,
which may be fewer than given.

`sendAll` is the form that sends everything.

[Source of `send`](../../stdlib/net.mdk#L183)

### `recv`

```
recv : Connection h -> Int -> <Net h> Result IoError Bytes
recv conn n
```

Types: [`Connection`](#connection), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Bytes`](bytes.md#bytes-1)

Receives up to `n` bytes in one call.

An empty result means the peer has closed the connection, unless `n` is
zero: that asks for nothing, and the answer is empty at once. A negative
`n` is an error. `recvAll` is the form that reads to the end.

```medaka
import bytes as B
import net as Net
import net.{Connection}
import io_error.{IoError}

-- Sends everything back, until the client closes the connection.
echo : Connection h -> <Net h> Result IoError Unit
echo conn = do
  piece <- Net.recv conn 4096
  if B.isEmpty piece then
    Ok ()
  else do
    Net.sendAll conn piece
    echo conn
```

[Source of `recv`](../../stdlib/net.mdk#L212)

### `sendAll`

```
sendAll : Connection h -> Bytes -> <Net h> Result IoError Unit
sendAll conn bs
```

Types: [`Connection`](#connection), [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Sends every byte, looping over `send` as needed.

`Err` on the first failed send, or when a send writes nothing, which is
treated as a stalled connection.

[Source of `sendAll`](../../stdlib/net.mdk#L221)

### `recvAll`

```
recvAll : Connection h -> <Net h> Result IoError Bytes
recvAll conn
```

Types: [`Connection`](#connection), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Bytes`](bytes.md#bytes-1)

Receives everything until the peer closes the connection.

`Err` on the first failed receive; whatever was read before it is
discarded.

[Source of `recvAll`](../../stdlib/net.mdk#L324)

## Text

### `sendString`

```
sendString : Connection h -> String -> <Net h> Result IoError Unit
sendString conn s
```

Types: [`Connection`](#connection), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Sends a string as UTF-8, every byte of it.

[Source of `sendString`](../../stdlib/net.mdk#L331)

### `recvString`

```
recvString : Connection h -> <Net h> Result IoError String
recvString conn
```

Types: [`Connection`](#connection), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Receives everything until the peer closes the connection, decoded as
UTF-8.

For a connection that stays open, read a line at a time with `recvLine`
or a bounded amount with `recv`.

[Source of `recvString`](../../stdlib/net.mdk#L340)

### `sendLine`

```
sendLine : Connection h -> String -> <Net h> Result IoError Unit
sendLine conn s
```

Types: [`Connection`](#connection), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Sends a string as UTF-8 followed by a newline.

[Source of `sendLine`](../../stdlib/net.mdk#L345)

### `recvLine`

```
recvLine : Connection h -> <Net h> Result IoError (Option String)
recvLine conn
```

Types: [`Connection`](#connection), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Option`](core.md#option)

Receives one line, without its line end, `\n` or `\r\n`.

`None` when the peer has closed the connection and nothing was pending.
A final line with no newline is still returned. Reads one byte per call,
so it suits small line-based messages, not bulk transfer.

```medaka
import io_error.{IoError}
import net as Net

-- Sends one command to a line-based server and reads one line back.
ask : (host : String) ->
  Int ->
  String ->
  <Net host> Result IoError (Option String)
ask host port command = Net.withConnection host port (conn => do
  Net.sendLine conn command
  Net.recvLine conn)
```

[Source of `recvLine`](../../stdlib/net.mdk#L388)

## Lifecycle

### `shutdown`

```
shutdown : Connection h -> Shutdown -> <Net h> Result IoError Unit
shutdown conn how
```

Types: [`Connection`](#connection), [`Shutdown`](#shutdown), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Shuts down one or both directions of a connection without closing it.

Shutting down the sending side tells the peer that the request is complete,
and leaves this side able to read the answer:

```medaka
import io_error.{IoError}
import net as Net
import net.{Connection, Shutdown(..)}

request : Connection h -> String -> <Net h> Result IoError String
request conn text = do
  Net.sendString conn text
  Net.shutdown conn ShutdownWrite
  Net.recvString conn
```

[Source of `shutdown`](../../stdlib/net.mdk#L410)

### `close`

```
close : Connection h -> <Net h> Result IoError Unit
close conn
```

Types: [`Connection`](#connection), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Closes a connection.

Closing twice is not an error. Every other operation on a closed
connection is one, of kind `io_error.Closed`. `withConnection` closes for
you.

[Source of `close`](../../stdlib/net.mdk#L424)

### `closeListener`

```
closeListener : Listener a -> <Net a> Result IoError Unit
closeListener lis
```

Types: [`Listener`](#listener), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Closes a listener. Closing twice is not an error; every other operation
on a closed listener is one, of kind `io_error.Closed`.

[Source of `closeListener`](../../stdlib/net.mdk#L430)

### `setTimeout`

```
setTimeout : Connection h -> Duration -> <Net h> Result IoError Unit
setTimeout conn d
```

Types: [`Connection`](#connection), [`Duration`](time.duration.md#duration), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Sets a connection's send and receive timeout.

A send or a receive that has waited this long is an error of kind
`io_error.TimedOut`. A zero duration means no timeout, a negative one is an
error, and any other is rounded up to a whole millisecond. Set one on any
long-lived connection so a stalled peer cannot block forever.

```medaka
import io_error.{IoError}
import net as Net
import time.duration.{seconds}

-- The first line a server sends. Gives up once the server has sent nothing
-- for five seconds.
banner : (host : String) -> Int -> <Net host> Result IoError (Option String)
banner host port = Net.withConnection host port (conn => do
  Net.setTimeout conn (seconds 5)
  Net.recvLine conn)
```

[Source of `setTimeout`](../../stdlib/net.mdk#L453)

### `withConnection`

```
withConnection : (host : String) -> Int -> (Connection host -> <Net host | e> Result IoError a) -> <Net host | e> Result IoError a
withConnection host port body
```

Types: [`Connection`](#connection), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Connects to `host` on `port`, runs `body` on the connection, and closes
it whatever `body` returns.

The result is `body`'s result, or the connection error when connecting
fails, in which case `body` does not run.

`withConnection "127.0.0.1" 9000 (conn => sendString conn "hi")`

[Source of `withConnection`](../../stdlib/net.mdk#L488)

### `withListener`

```
withListener : (addr : String) -> Int -> (Listener addr -> <Net addr | e> Result IoError a) -> <Net addr | e> Result IoError a
withListener addr port body
```

Types: [`Listener`](#listener), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Listens on `addr` and `port`, runs `body` on the listener, and closes
it whatever `body` returns.

The result is `body`'s result, or the error when listening fails.

[Source of `withListener`](../../stdlib/net.mdk#L506)

### `serve`

```
serve : Listener a -> (Connection a -> <Net a | e> Result IoError Unit) -> <Net a | e> Result IoError Unit
serve lis handle
```

Types: [`Listener`](#listener), [`Connection`](#connection), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Accepts connections forever, running `handle` on each and closing it
afterwards.

A failure in `handle` closes that connection and the loop continues. A
failure in `accept` ends the loop with the error. Pair it with
`withListener` to close the listener when the loop ends.

```medaka
import net as Net

main =
  Net.withListener "127.0.0.1" 7000 (listener => Net.serve listener (conn => do
      name <- Net.recvLine conn
      Net.sendLine conn "hello, \{optionOr "stranger" name}"))
    |> resultOrPanic "greeter"
```

[Source of `serve`](../../stdlib/net.mdk#L536)

