# net.ip_addr

IPv4 and IPv6 addresses.

An `IpAddr` is an IPv4 address, 32 bits written as four decimal numbers
(`192.168.0.1`), or an IPv6 address, 128 bits written as up to eight
groups of hexadecimal digits with one run of zero groups shortened to
`::` (`2001:db8::1`). `family` says which.

`parse` reads the text form strictly. An IPv4 address is exactly four
decimal fields from `0` to `255`, none with a leading zero, so the short,
hexadecimal and octal-looking spellings that other parsers read in
different ways are refused. `display` gives the one canonical text, with
IPv6 in lowercase and its longest run of zero groups shortened, so two
texts name the same address exactly when their renderings are equal.

An IPv4-mapped IPv6 address (`::ffff:1.2.3.4`) is a value of its own,
different from the IPv4 address inside it; `unmap` gives that address.
The classifiers (`isLoopback`, `isPrivate` and the rest) answer for a
mapped address as for the IPv4 address inside it.

Addresses compare with every IPv4 address before every IPv6 address, and
in numeric order within a family, which is the order of `toBytes`.

## `Family`

```
data Family
  = V4
  | V6
```

The version of an address.

Instances: `Eq`, `Ord`, `Debug`

## `IpAddr`

```
data IpAddr  -- abstract: the constructors are not exported
```

An IPv4 or an IPv6 address. Build one with `parse`, `v4`, `v6` or
`fromBytes`.

Instances: `Eq`, `Ord`, `Hashable`, `Display`, `Debug`

## Construction

### `v4`

```
v4 : U8 -> U8 -> U8 -> U8 -> IpAddr
v4 a b c d
```

The IPv4 address with these four octets, most significant first.

```medaka
> display (v4 192 168 0 1)
"192.168.0.1"
```

### `v6`

```
v6 : U16 -> U16 -> U16 -> U16 -> U16 -> U16 -> U16 -> U16 -> IpAddr
v6 a b c d e f g h
```

The IPv6 address with these eight groups, most significant first.

```medaka
> display (v6 0x2001 0xdb8 0 0 0 0 0 1)
"2001:db8::1"
```

### `fromBytes`

```
fromBytes : Bytes -> Option IpAddr
fromBytes bs
```

The address in `bs`, four bytes for IPv4 or sixteen for IPv6, most
significant first.

`None` for any other length.

```medaka
> map display (fromBytes (B.fromU8Array [|10, 0, 0, 1|]))
Some "10.0.0.1"
```

### `toBytes`

```
toBytes : IpAddr -> Bytes
```

The address as 4 bytes for IPv4 or 16 for IPv6, most significant
first.

```medaka
> B.length (toBytes loopbackV6)
16
```

### `family`

```
family : IpAddr -> Family
```

The address's version; an IPv4-mapped address is `V6`.

### `unmap`

```
unmap : IpAddr -> IpAddr
unmap ip
```

The IPv4 address inside an IPv4-mapped IPv6 address, `::ffff:a.b.c.d`.

Any other address comes back unchanged.

```medaka
> display (unmap (v6 0 0 0 0 0 0xffff 0x0a00 1))
"10.0.0.1"
```

### `loopbackV4`

```
loopbackV4 : IpAddr
```

The IPv4 loopback address, `127.0.0.1`.

### `loopbackV6`

```
loopbackV6 : IpAddr
```

The IPv6 loopback address, `::1`.

### `unspecifiedV4`

```
unspecifiedV4 : IpAddr
```

The IPv4 unspecified address, `0.0.0.0`.

A listener bound to it accepts on every interface.

### `unspecifiedV6`

```
unspecifiedV6 : IpAddr
```

The IPv6 unspecified address `::`.

## Parsing

### `parse`

```
parse : String -> Option IpAddr
parse s
```

The address written in `s`, or `None`.

IPv4 is exactly four decimal fields from `0` to `255` separated by `.`,
with no leading zeros. IPv6 is up to eight groups of one to four
hexadecimal digits in either case, at most one `::` standing for one or
more zero groups, and optionally an IPv4 address in place of the last
two groups. Nothing else is accepted: no surrounding space, no brackets,
no zone suffix such as `%eth0`, no digits outside ASCII.

```medaka
> map display (parse "2001:DB8::0:1")
Some "2001:db8::1"
> parse "010.0.0.1"
None
```

## Classification

### `isUnspecified`

```
isUnspecified : IpAddr -> Bool
isUnspecified ip
```

Whether the address is the unspecified address, `0.0.0.0` or `::`.

```medaka
> isUnspecified unspecifiedV6
True
```

### `isLoopback`

```
isLoopback : IpAddr -> Bool
isLoopback ip
```

Whether the address is a loopback address, in `127.0.0.0/8` or `::1`.

```medaka
> isLoopback (v4 127 0 0 53)
True
```

### `isPrivate`

```
isPrivate : IpAddr -> Bool
isPrivate ip
```

Whether the address is private: in `10.0.0.0/8`, `172.16.0.0/12` or
`192.168.0.0/16`, or a unique local IPv6 address in `fc00::/7`.

```medaka
> map isPrivate (parse "192.168.1.10")
Some True
```

### `isLinkLocal`

```
isLinkLocal : IpAddr -> Bool
isLinkLocal ip
```

Whether the address is link-local, in `169.254.0.0/16` or `fe80::/10`.

### `isMulticast`

```
isMulticast : IpAddr -> Bool
isMulticast ip
```

Whether the address is multicast, in `224.0.0.0/4` or `ff00::/8`.

### `isBroadcast`

```
isBroadcast : IpAddr -> Bool
isBroadcast ip
```

Whether the address is the IPv4 broadcast address, `255.255.255.255`.

