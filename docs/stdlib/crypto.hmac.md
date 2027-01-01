# crypto.hmac

HMAC-SHA-256 (RFC 2104) over byte strings.

Import it in either form:

```
import crypto.hmac           -- Hmac.sha256
import crypto.hmac.{sha256}  -- sha256
```

A key and a message are each `Bytes`, and the result is the 32-byte
authentication tag. The key may be any length. A key longer than the
64-byte block is hashed down to its digest first, and a shorter one is
padded with zero bytes on the right.

```medaka
> sha256 (encodeUtf8 "key") (encodeUtf8 "The quick brown fox jumps over the lazy dog") == fromU8Array [|0xf7, 0xbc, 0x83, 0xf4, 0x30, 0x53, 0x84, 0x24, 0xb1, 0x32, 0x98, 0xe6, 0xaa, 0x6f, 0xb1, 0x43, 0xef, 0x4d, 0x59, 0xa1, 0x49, 0x46, 0x17, 0x59, 0x97, 0x47, 0x9d, 0xbc, 0x2d, 0x1a, 0x3c, 0xd8|]
True
```

## `ctEq`

```
ctEq : Bytes -> Bytes -> Bool
ctEq a b
```

Types: [`Bytes`](bytes.md#bytes-1)

Whether two byte strings contain the same bytes.

Unequal lengths return `False`. Equal-length inputs visit every byte
position without returning early based on the contents.

```medaka
> ctEq (encodeUtf8 "Hi") (encodeUtf8 "Hi")
True
```

[Source of `ctEq`](../../stdlib/crypto/hmac.mdk#L37)

## `sha256`

```
sha256 : Bytes -> Bytes -> Bytes
sha256 key message
```

Types: [`Bytes`](bytes.md#bytes-1)

The 32-byte HMAC-SHA-256 tag of `message` under `key`.

`key` may be any length, including empty.

The tag of a request lets its receiver check that it was sent by someone who
has the key. Compare tags with `ctEq`:

```medaka
import bytes.{Bytes, encodeUtf8}
import crypto.hmac as Hmac

isGenuine : Bytes -> String -> Bytes -> Bool
isGenuine key body tag = Hmac.ctEq tag (Hmac.sha256 key (encodeUtf8 body))
```

[Source of `sha256`](../../stdlib/crypto/hmac.mdk#L102)

## `HmacSha256Key`

```
data HmacSha256Key  -- abstract: the constructors are not exported
```

An HMAC-SHA-256 key with both padded blocks' compressions already
folded in.

Build one with `sha256Key` and compute tags with
`sha256WithKey`. Worth it for a caller that computes many tags
under the same key, such as PBKDF2's per-iteration folding: each
`sha256WithKey` call then costs only the message-dependent tail of
the inner and outer hash, two SHA-256 compressions for a message that
fits in the tag's own 32 bytes, instead of `sha256`'s four.

[Source of `HmacSha256Key`](../../stdlib/crypto/hmac.mdk#L135)

## `sha256Key`

```
sha256Key : Bytes -> HmacSha256Key
sha256Key key
```

Types: [`Bytes`](bytes.md#bytes-1), [`HmacSha256Key`](#hmacsha256key)

Precomputes the ipad/opad compressions for `key`, once.

[Source of `sha256Key`](../../stdlib/crypto/hmac.mdk#L139)

## `sha256WithKey`

```
sha256WithKey : HmacSha256Key -> Bytes -> Bytes
sha256WithKey _ message
```

Types: [`HmacSha256Key`](#hmacsha256key), [`Bytes`](bytes.md#bytes-1)

The 32-byte HMAC-SHA-256 tag of `message` under `key`.

Byte-for-byte the same tag `sha256` gives for the same key and
message.

```medaka
import bytes.{Bytes}
import crypto.hmac as Hmac

-- The tags of many messages under one key.
tags : Bytes -> List Bytes -> List Bytes
tags key messages =
  let ready = Hmac.sha256Key key
  map (Hmac.sha256WithKey ready) messages
```

[Source of `sha256WithKey`](../../stdlib/crypto/hmac.mdk#L162)

