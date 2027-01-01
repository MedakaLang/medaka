# hex

Hexadecimal encoding and decoding.

Import it in either form:

```
import hex           -- Hex.encode
import hex.{encode}  -- encode
```

`encode`/`decode` take and return `Bytes`. Each byte becomes two hex
digits, most significant first. Encoding produces lowercase digits and
decoding accepts either case; `encodeUpper` produces uppercase digits.

## Encoding

### `encode`

```
encode : Bytes -> String
encode b
```

Types: [`Bytes`](bytes.md#bytes-1)

The bytes as lowercase hex, two digits per byte.

```medaka
> encode (fromU8Array [|255, 0, 16|])
"ff0010"
```

[Source of `encode`](../../stdlib/hex.mdk#L53)

### `encodeUpper`

```
encodeUpper : Bytes -> String
encodeUpper b
```

Types: [`Bytes`](bytes.md#bytes-1)

The bytes as uppercase hex, two digits per byte.

```medaka
> encodeUpper (fromU8Array [|255, 0, 16|])
"FF0010"
```

[Source of `encodeUpper`](../../stdlib/hex.mdk#L66)

### `encodeString`

```
encodeString : String -> String
encodeString s
```

The UTF-8 bytes of a string as lowercase hex.

```medaka
> encodeString "Hello"
"48656c6c6f"
```

[Source of `encodeString`](../../stdlib/hex.mdk#L74)

## Decoding

### `decode`

```
decode : String -> Result String Bytes
decode s
```

Types: [`Result`](core.md#result), [`Bytes`](bytes.md#bytes-1)

The bytes written in a hex string, as a `Bytes`.

`Err` when the string has an odd length or any character that is not a
hex digit. Whitespace is not skipped.

```medaka
> map toArray (decode "ff0010")
Ok [|255, 0, 16|]
> decode "zz"
Err "hex.decode: invalid hex digit"
```

[Source of `decode`](../../stdlib/hex.mdk#L103)

### `decodeString`

```
decodeString : String -> Result String String
decodeString s
```

Types: [`Result`](core.md#result)

The string whose UTF-8 bytes are written in a hex string.

Bytes that are not UTF-8 are an `Err`; read them with `decode`.

```medaka
> decodeString "48656c6c6f"
Ok "Hello"
> decodeString "fffe"
Err "hex.decode: the bytes are not UTF-8 text"
```

[Source of `decodeString`](../../stdlib/hex.mdk#L141)

