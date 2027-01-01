# net.socket_addr

An IP address and a port number.

Import it in either form:

```
import net.socket_addr                      -- SocketAddr.parse
import net.socket_addr.{SocketAddr, parse}  -- parse
```

A `SocketAddr` names one end of a connection: a `net.ip_addr.IpAddr`
and a port from `0` to `65535`. Its text form is `1.2.3.4:80` for IPv4
and `[2001:db8::1]:80` for IPv6, the brackets keeping the address's
colons apart from the port's. `display` gives that form, which agrees
with `net.joinHostPort` on the address text, and `parse` reads it back.

Build one with the record syntax,
`SocketAddr { ip = IpAddr.loopbackV4, port = 8080 }`. A literal port must
fit `U16`, so an out-of-range one is a compile-time error; convert a
computed `Int` with `u16.tryFromInt`.

## `SocketAddr`

```
data SocketAddr
  = SocketAddr { ip : IpAddr, port : U16 }
```

Types: [`IpAddr`](net.ip_addr.md#ipaddr)

An address and a port. Socket addresses compare by address, then port.

Instances: `Eq`, `Ord`, `Hashable`, `Display`, `Debug`

[Source of `SocketAddr`](../../stdlib/net/socket_addr.mdk#L20)

## `parse`

```
parse : String -> Option SocketAddr
parse s
```

Types: [`Option`](core.md#option)

The socket address written in `s`, or `None`.

The form is `a.b.c.d:port` for an IPv4 address and `[ipv6]:port` for an
IPv6 one, with the address read by `net.ip_addr.parse`. The port is
decimal, from `0` to `65535`, with no sign and no leading zero. Refused:
an IPv6 address without brackets, an IPv4 address in brackets, and a
missing or empty port.

```medaka
> map display (parse "[::1]:8080")
Some "[::1]:8080"
> parse "::1:8080"
None
```

[Source of `parse`](../../stdlib/net/socket_addr.mdk#L37)

