# base64

Base64 encoding and decoding, per RFC 4648.

Import it in either form:

```
import base64           -- Base64.encode
import base64.{encode}  -- encode
```

`encode` and `decode` use the standard alphabet with `=` padding;
`encodeUrlSafe` and `decodeUrlSafe` use the URL and filename safe
alphabet, with `-` and `_` in place of `+` and `/`, still padded.
`encodeUrlSafeUnpadded` and `decodeUrlSafeUnpadded` use that alphabet with
the trailing `=` left off, as JWS and JWT write it.

Decoding is strict: the length must be a multiple of four, only the
alphabet and trailing padding are accepted, and whitespace is not
skipped. The unpadded decoder instead refuses any `=` and any length that
no byte string encodes to.

## Encoding

### `encode`

```
encode : Bytes -> String
encode bs
```

Types: [`Bytes`](bytes.md#bytes-1)

The bytes as standard base64, padded with `=`.

```medaka
> encode (encodeUtf8 "foobar")
"Zm9vYmFy"
> encode (encodeUtf8 "fo")
"Zm8="
```

[Source of `encode`](../../stdlib/base64.mdk#L134)

### `encodeUrlSafe`

```
encodeUrlSafe : Bytes -> String
encodeUrlSafe bs
```

Types: [`Bytes`](bytes.md#bytes-1)

The bytes as URL and filename safe base64, padded with `=`.

```medaka
> encodeUrlSafe (fromU8Array [|255, 239, 191|])
"_--_"
```

[Source of `encodeUrlSafe`](../../stdlib/base64.mdk#L154)

### `encodeUrlSafeUnpadded`

```
encodeUrlSafeUnpadded : Bytes -> String
encodeUrlSafeUnpadded bs
```

Types: [`Bytes`](bytes.md#bytes-1)

The bytes as URL and filename safe base64, with no `=` padding.

This is `encodeUrlSafe` with its trailing `=` removed; `decodeUrlSafeUnpadded`
is its inverse.

```medaka
> encodeUrlSafeUnpadded (fromU8Array [|255, 239|])
"_-8"
> encodeUrlSafeUnpadded (fromU8Array [|255|])
"_w"
```

[Source of `encodeUrlSafeUnpadded`](../../stdlib/base64.mdk#L167)

### `encodeString`

```
encodeString : String -> String
encodeString s
```

The UTF-8 bytes of a string as standard base64.

```medaka
> encodeString "foo"
"Zm9v"
```

[Source of `encodeString`](../../stdlib/base64.mdk#L177)

## Decoding

### `decode`

```
decode : String -> Result String Bytes
decode s
```

Types: [`Result`](core.md#result), [`Bytes`](bytes.md#bytes-1)

The bytes written in standard base64, as a `Bytes`.

`Err` when the length is not a multiple of four, a character is outside
the alphabet, or padding appears anywhere but the end.

```medaka
> map toArray (decode "Zm9vYmFy")
Ok [|102, 111, 111, 98, 97, 114|]
> decode "Zg="
Err "base64.decode: length not a multiple of 4"
```

[Source of `decode`](../../stdlib/base64.mdk#L280)

### `decodeUrlSafe`

```
decodeUrlSafe : String -> Result String Bytes
decodeUrlSafe s
```

Types: [`Result`](core.md#result), [`Bytes`](bytes.md#bytes-1)

The bytes written in URL and filename safe base64, as a `Bytes`.

```medaka
> map toArray (decodeUrlSafe "_--_")
Ok [|255, 239, 191|]
```

[Source of `decodeUrlSafe`](../../stdlib/base64.mdk#L299)

### `decodeUrlSafeUnpadded`

```
decodeUrlSafeUnpadded : String -> Result String Bytes
decodeUrlSafeUnpadded s
```

Types: [`Result`](core.md#result), [`Bytes`](bytes.md#bytes-1)

The bytes written in URL and filename safe base64 with no padding, as a
`Bytes`.

Accepts what `decodeUrlSafe` accepts once the padding is restored, so
non-zero bits left over in the last character are ignored as they are
there. `Err` when the string contains `=` (padding is not part of this
form), or when its length is one more than a multiple of four, which no
byte string encodes to, or when a character is outside the alphabet. The
checks run in that order.

```medaka
> map toArray (decodeUrlSafeUnpadded "_-8")
Ok [|255, 239|]
> decodeUrlSafeUnpadded "_w=="
Err "base64.decode: padding not allowed in unpadded input"
> decodeUrlSafeUnpadded "Zm9vY"
Err "base64.decode: impossible unpadded length"
> decodeUrlSafeUnpadded "Z@"
Err "base64.decode: invalid character or padding"
```

[Source of `decodeUrlSafeUnpadded`](../../stdlib/base64.mdk#L321)

### `decodeString`

```
decodeString : String -> Result String String
decodeString s
```

Types: [`Result`](core.md#result)

The string whose UTF-8 bytes are written in standard base64.

Bytes that are not UTF-8 are an `Err`; read them with `decode`.

```medaka
> decodeString "Zm9v"
Ok "foo"
> decodeString "//4="
Err "base64.decode: the bytes are not UTF-8 text"
```

[Source of `decodeString`](../../stdlib/base64.mdk#L340)

