# net.ip_prefix

IP networks written as an address and a prefix length, `10.0.0.0/8`.

Import it in either form:

```
import net.ip_prefix                       -- IpPrefix.contains
import net.ip_prefix.{IpPrefix, contains}  -- contains
```

An `IpPrefix` (a CIDR block) is the set of addresses that agree with its
network address in the first `bits` bits. The network address has every
bit after those zero, so each network has one value and one text:
`parse` refuses `10.1.0.0/8`, and `containing` clears the host bits of
an address to give the network around it.

`contains` tests membership. An IPv4-mapped IPv6 address is in an IPv4
network when the IPv4 address inside it is, as the classifiers of
`net.ip_addr` answer for it.

## `IpPrefix`

```
data IpPrefix  -- abstract: the constructors are not exported
```

A network: an address whose bits after the first `bits` are zero, and
that count. Build one with `parse` or `containing`.

Instances: `Eq`, `Ord`, `Hashable`, `Display`, `Debug`

[Source of `IpPrefix`](../../stdlib/net/ip_prefix.mdk#L22)

## `parse`

```
parse : String -> Option IpPrefix
parse s
```

Types: [`Option`](core.md#option)

The network written in `s` as `addr/bits`, or `None`.

The address is read by `net.ip_addr.parse`, and `bits` is decimal with no
sign and no leading zero, at most 32 for IPv4 and 128 for IPv6. `None`
when any bit of the address after the first `bits` is set.

```medaka
> map display (parse "2001:DB8::/32")
Some "2001:db8::/32"
> parse "10.1.0.0/8"
None
```

[Source of `parse`](../../stdlib/net/ip_prefix.mdk#L34)

## `containing`

```
containing : Int -> IpAddr -> Option IpPrefix
containing bits ip
```

Types: [`IpAddr`](net.ip_addr.md#ipaddr), [`Option`](core.md#option)

The network of `bits` bits that contains `ip`, its host bits cleared.

`None` when `bits` is negative or longer than the address.

```medaka
> map display (containing 24 (IpAddr.v4 192 168 7 42))
Some "192.168.7.0/24"
```

[Source of `containing`](../../stdlib/net/ip_prefix.mdk#L49)

## `addr`

```
addr : IpPrefix -> IpAddr
```

Types: [`IpAddr`](net.ip_addr.md#ipaddr)

The network address, `10.0.0.0` for `10.0.0.0/8`.

[Source of `addr`](../../stdlib/net/ip_prefix.mdk#L60)

## `bits`

```
bits : IpPrefix -> Int
```

The prefix length, `8` for `10.0.0.0/8`.

[Source of `bits`](../../stdlib/net/ip_prefix.mdk#L65)

## `contains`

```
contains : IpAddr -> IpPrefix -> Bool
contains ip network
```

Types: [`IpAddr`](net.ip_addr.md#ipaddr)

Whether `ip` is in the network `network`.

An address of the other family is never in it, except that an
IPv4-mapped address is tested as the IPv4 address inside it against an
IPv4 network.

```medaka
> map (contains (IpAddr.v4 10 1 2 3)) (parse "10.0.0.0/8")
Some True
```

[Source of `contains`](../../stdlib/net/ip_prefix.mdk#L77)

