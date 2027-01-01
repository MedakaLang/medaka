# percent

Percent encoding for URI components.

Import it in either form:

```
import percent                 -- Percent.encodeString
import percent.{encodeString}  -- encodeString
```

Encoding leaves ASCII letters, digits, `-`, `.`, `_`, and `~` unchanged.
Every other byte is written as an uppercase percent escape. Text is encoded
as UTF-8 first. Decoding accepts either case for hex digits, preserves a
literal `+`, and decodes each escape once. These functions operate on a
component, so callers should split URI delimiters before decoding.

## `PercentError`

```
data PercentError
  = MalformedEscape Int
  | InvalidUtf8
```

The reason percent decoding failed.

`MalformedEscape` holds the byte offset of the offending `%` in the input.
`InvalidUtf8` means the decoded bytes are not well-formed UTF-8.

Instances: `Eq`, `Debug`

[Source of `PercentError`](../../stdlib/percent.mdk#L20)

## Encoding

### `encode`

```
encode : Bytes -> String
encode input
```

Types: [`Bytes`](bytes.md#bytes-1)

The bytes encoded for use as one URI component.

```medaka
> encode (B.fromArrayAssumeByteDomain [|65, 32, 255|])
"A%20%FF"
```

[Source of `encode`](../../stdlib/percent.mdk#L97)

### `encodeString`

```
encodeString : String -> String
encodeString input
```

The UTF-8 bytes of the text encoded for use as one URI component.

```medaka
> encodeString "café + tea"
"caf%C3%A9%20%2B%20tea"
```

[Source of `encodeString`](../../stdlib/percent.mdk#L113)

## Decoding

### `decodeBytesWithin`

```
decodeBytesWithin : Int -> Int -> Bytes -> Result PercentError Bytes
decodeBytesWithin lo hi input
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`PercentError`](#percenterror)

Decodes percent escapes in the byte range `[lo, hi)`.

Bounds are clamped to the input. An invalid or
incomplete escape returns `MalformedEscape` with the byte offset in the
original input. All other bytes, including `+`, pass through unchanged.

```medaka
> map B.toArray (decodeBytesWithin 1 6 (B.encodeUtf8 "xA%2Fb!"))
Ok [|65, 47, 98|]
> decodeBytesWithin 1 4 (B.encodeUtf8 "x%Q0")
Err (MalformedEscape 1)
```

[Source of `decodeBytesWithin`](../../stdlib/percent.mdk#L193)

### `decode`

```
decode : String -> Result PercentError Bytes
decode input
```

Types: [`Result`](core.md#result), [`PercentError`](#percenterror), [`Bytes`](bytes.md#bytes-1)

Decodes percent escapes into bytes.

A malformed escape returns its input byte offset. The input may also
contain literal UTF-8 text or reserved characters.

```medaka
> map B.toArray (decode "a%2Fb+%FF")
Ok [|97, 47, 98, 43, 255|]
> decode "a%2"
Err (MalformedEscape 1)
```

[Source of `decode`](../../stdlib/percent.mdk#L226)

### `decodeString`

```
decodeString : String -> Result PercentError String
decodeString input
```

Types: [`Result`](core.md#result), [`PercentError`](#percenterror)

Decodes percent escapes and interprets the resulting bytes as UTF-8.

`InvalidUtf8` is returned when the decoded bytes are not UTF-8 text.

```medaka
> decodeString "caf%C3%A9%20%2B"
Ok "café +"
> decodeString "%FF"
Err InvalidUtf8
```

[Source of `decodeString`](../../stdlib/percent.mdk#L240)

