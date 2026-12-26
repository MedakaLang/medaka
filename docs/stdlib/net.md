# net

TCP connections and name resolution.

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

A connected TCP socket, from `connect` or `accept`, at the authority of
the host it reaches.

### `Listener`

```
type Listener (a : Authority Net) = ListenSocket a
```

A listening TCP socket, from `listen`, at the authority of its address.

### `Shutdown`

```
data Shutdown
  = ShutdownRead
  | ShutdownWrite
  | ShutdownBoth
```

Which direction of a connection `shutdown` closes.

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

### `resolve`

```
resolve : (host : String) -> <Net host> Result IoError (List IpAddr)
resolve host
```

The addresses a host name resolves to.

`resolve "localhost"` gives the loopback addresses, such as `127.0.0.1`
and `::1`, in an order the host's resolver chooses.

### `connect`

```
connect : (host : String) -> Int -> <Net host> Result IoError (Connection host)
connect host port
```

A connection to `host` on `port`.

The host name is resolved first. `withConnection` is the form that
closes the connection for you.

## Servers

### `listen`

```
listen : (addr : String) -> Int -> <Net addr> Result IoError (Listener addr)
listen addr port
```

A listener bound to `addr` on `port`.

Port `0` lets the system pick a free port; `listenPort` reports which.

### `listenPort`

```
listenPort : Listener a -> <Net a> Result IoError Int
listenPort lis
```

The port a listener is bound to.

### `accept`

```
accept : Listener a -> <Net a> Result IoError (Connection a)
accept lis
```

Waits for the next connection to a listener.

The connection is at the listener's authority: it is reached through the
address the listener was granted.

## Transfer

### `send`

```
send : Connection h -> Bytes -> <Net h> Result IoError Int
send conn bs
```

Sends bytes in one call. The result is the number of bytes written,
which may be fewer than given.

`sendAll` is the form that sends everything.

### `recv`

```
recv : Connection h -> Int -> <Net h> Result IoError Bytes
recv conn n
```

Receives up to `n` bytes in one call.

An empty result means the peer has closed the connection, unless `n` is
zero: that asks for nothing, and the answer is empty at once. A negative
`n` is an error. `recvAll` is the form that reads to the end.

### `sendAll`

```
sendAll : Connection h -> Bytes -> <Net h> Result IoError Unit
sendAll conn bs
```

Sends every byte, looping over `send` as needed.

`Err` on the first failed send, or when a send writes nothing, which is
treated as a stalled connection.

### `recvAll`

```
recvAll : Connection h -> <Net h> Result IoError Bytes
recvAll conn
```

Receives everything until the peer closes the connection.

`Err` on the first failed receive; whatever was read before it is
discarded.

## Text

### `sendString`

```
sendString : Connection h -> String -> <Net h> Result IoError Unit
sendString conn s
```

Sends a string as UTF-8, every byte of it.

### `recvString`

```
recvString : Connection h -> <Net h> Result IoError String
recvString conn
```

Receives everything until the peer closes the connection, decoded as
UTF-8.

For a connection that stays open, read a line at a time with `recvLine`
or a bounded amount with `recv`.

### `sendLine`

```
sendLine : Connection h -> String -> <Net h> Result IoError Unit
sendLine conn s
```

Sends a string as UTF-8 followed by a newline.

### `recvLine`

```
recvLine : Connection h -> <Net h> Result IoError (Option String)
recvLine conn
```

Receives one line, without its line end, `\n` or `\r\n`.

`None` when the peer has closed the connection and nothing was pending.
A final line with no newline is still returned. Reads one byte per call,
so it suits small line-based messages, not bulk transfer.

## Lifecycle

### `shutdown`

```
shutdown : Connection h -> Shutdown -> <Net h> Result IoError Unit
shutdown conn how
```

Shuts down one or both directions of a connection without closing it.

### `close`

```
close : Connection h -> <Net h> Result IoError Unit
close conn
```

Closes a connection.

Closing twice is not an error. Every other operation on a closed
connection is one, of kind `io_error.Closed`. `withConnection` closes for
you.

### `closeListener`

```
closeListener : Listener a -> <Net a> Result IoError Unit
closeListener lis
```

Closes a listener. Closing twice is not an error; every other operation
on a closed listener is one, of kind `io_error.Closed`.

### `setTimeout`

```
setTimeout : Connection h -> Duration -> <Net h> Result IoError Unit
setTimeout conn d
```

Sets a connection's send and receive timeout.

A send or a receive that has waited this long is an error of kind
`io_error.TimedOut`. A zero duration means no timeout, a negative one is an
error, and any other is rounded up to a whole millisecond. Set one on any
long-lived connection so a stalled peer cannot block forever.

### `withConnection`

```
withConnection : (host : String) -> Int -> (Connection host -> <Net host | e> Result IoError a) -> <Net host | e> Result IoError a
withConnection host port body
```

Connects to `host` on `port`, runs `body` on the connection, and closes
it whatever `body` returns.

The result is `body`'s result, or the connection error when connecting
fails, in which case `body` does not run.

`withConnection "127.0.0.1" 9000 (conn => sendString conn "hi")`

### `withListener`

```
withListener : (addr : String) -> Int -> (Listener addr -> <Net addr | e> Result IoError a) -> <Net addr | e> Result IoError a
withListener addr port body
```

Listens on `addr` and `port`, runs `body` on the listener, and closes
it whatever `body` returns.

The result is `body`'s result, or the error when listening fails.

### `serve`

```
serve : Listener a -> (Connection a -> <Net a | e> Result IoError Unit) -> <Net a | e> Result IoError Unit
serve lis handle
```

Accepts connections forever, running `handle` on each and closing it
afterwards.

A failure in `handle` closes that connection and the loop continues. A
failure in `accept` ends the loop with the error. Pair it with
`withListener` to close the listener when the loop ends.

