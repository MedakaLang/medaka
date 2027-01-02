# byte_builder

Writing binary formats: integers and bytes, in either byte order.

Import it in either form:

```
import byte_builder                        -- ByteBuilder.buildBytes
import byte_builder.{Builder, buildBytes}  -- buildBytes
```

A `Builder` collects bytes in emission order. Create one with
`new`, append with the emit functions, and take the result with
`buildArray` or `buildBytes`. Each emit function writes the byte order
that `byte_parser`'s matching reader expects, so a value written here and
read there comes back unchanged.

## The builder

### `Builder`

```
data Builder  -- abstract: the constructors are not exported
```

A byte buffer. Build one with `new`.

[Source of `Builder`](../../stdlib/byte_builder.mdk#L37)

### `new`

```
new : Unit -> Builder
```

Types: [`Builder`](#builder)

A new, empty builder. The backing block grows on the first emit.

[Source of `new`](../../stdlib/byte_builder.mdk#L40)

### `buildArray`

```
buildArray : Builder -> Array Int
```

Types: [`Builder`](#builder)

The bytes emitted so far, as an array.

[Source of `buildArray`](../../stdlib/byte_builder.mdk#L45)

### `buildBytes`

```
buildBytes : Builder -> Bytes
```

Types: [`Builder`](#builder), [`Bytes`](bytes.md#bytes-1)

The bytes emitted so far, as a `Bytes`.

The packed counterpart of `buildArray`: the same bytes in the same order,
one byte each rather than one boxed machine word each. The result is a
copy, so emitting more afterwards does not reach it.

```medaka
> let buf = new () in let _ = emitBytes (fromArrayAssumeByteDomain [|0, 128, 255|]) buf in debug (buildBytes buf)
"Bytes \"0080ff\""
```

[Source of `buildBytes`](../../stdlib/byte_builder.mdk#L59)

## Emitting

### `emitU8`

```
emitU8 : U8 -> Builder -> Unit
emitU8 v _
```

Types: [`Builder`](#builder)

Appends one byte.

[Source of `emitU8`](../../stdlib/byte_builder.mdk#L69)

### `emitBytes`

```
emitBytes : Bytes -> Builder -> Unit
emitBytes src _
```

Types: [`Bytes`](bytes.md#bytes-1), [`Builder`](#builder)

Appends every byte of `src`, in order.

The backing block grows at most once per call, so appending `n` bytes
costs `O(n)` whatever the builder's current capacity.

```medaka
> let buf = new () in let _ = emitBytes (encodeUtf8 "hi") buf in let _ = emitBytes (encodeUtf8 "!") buf in debug (buildBytes buf)
"Bytes \"686921\""
> let buf = new () in let _ = emitBytes (encodeUtf8 "") buf in debug (buildBytes buf)
"Bytes \"\""
```

[Source of `emitBytes`](../../stdlib/byte_builder.mdk#L116)

### `partsUnsafe`

```
partsUnsafe : Builder -> (MutBytes, Int)
```

Types: [`Builder`](#builder), [`MutBytes`](mut_bytes.md#mutbytes)

The builder's backing block, and the number of bytes emitted so far,
without copying.

The block is the builder's own, so it may be longer than the count, and
bytes at or past the count are unwritten scratch. A later emit writes
into that block or replaces it, so read the counted bytes before emitting
again. It is a `MutBytes` rather than a `Bytes` because it changes under
the builder: it cannot be compared, hashed or kept as a value.
`buildBytes` is the copying form.

```medaka
> let buf = new () in let _ = emitBytes (encodeUtf8 "hey") buf in let (_, n) = partsUnsafe buf in n
3
```

[Source of `partsUnsafe`](../../stdlib/byte_builder.mdk#L142)

### `emitU16BE`

```
emitU16BE : U16 -> Builder -> Unit
emitU16BE v buf
```

Types: [`Builder`](#builder)

Appends a `U16` as two bytes, most significant byte first. The inverse
of `byte_parser.beU16`.

```medaka
import byte_builder as Builder
import bytes as B
import bytes.{Bytes}
import u16 as U16

-- The length of the text in two bytes, and then the text. `None` for a text
-- that is too long for two bytes to count.
lengthPrefixed : String -> Option Bytes
lengthPrefixed text =
  let body = B.encodeUtf8 text
  map (withLength body) (U16.tryFromInt (B.length body))

withLength : Bytes -> U16 -> Bytes
withLength body size =
  let buf = Builder.new ()
  Builder.emitU16BE size buf
  Builder.emitBytes body buf
  Builder.buildBytes buf
```

[Source of `emitU16BE`](../../stdlib/byte_builder.mdk#L169)

### `emitU24BE`

```
emitU24BE : Int -> Builder -> Unit
emitU24BE v buf
```

Types: [`Builder`](#builder)

Appends a three-byte unsigned integer, most significant byte first.
The inverse of `beUint 3`.

[Source of `emitU24BE`](../../stdlib/byte_builder.mdk#L178)

### `emitU32BE`

```
emitU32BE : U32 -> Builder -> Unit
emitU32BE v buf
```

Types: [`Builder`](#builder)

Appends a `U32` as four bytes, most significant byte first. The inverse
of `byte_parser.beU32`.

[Source of `emitU32BE`](../../stdlib/byte_builder.mdk#L187)

### `emitU64BE`

```
emitU64BE : U64 -> Builder -> Unit
emitU64BE v buf
```

Types: [`Builder`](#builder)

Appends a `U64` as eight bytes, most significant byte first. The inverse
of `byte_parser.beU64`.

[Source of `emitU64BE`](../../stdlib/byte_builder.mdk#L198)

### `emitUvarint`

```
emitUvarint : U64 -> Builder -> Unit
emitUvarint v buf
```

Types: [`Builder`](#builder)

Appends a `U64` as an unsigned LEB128 varint: seven bits per byte, least
significant group first, with `0x80` set on every byte but the last. The
encoding is the shortest one, one to ten bytes, and every `U64` has one.
The inverse of `byte_parser.uvarint`.

```medaka
> let buf = new () in let _ = emitUvarint 300 buf in debug (buildBytes buf)
"Bytes \"ac02\""
> let buf = new () in let _ = emitUvarint 0 buf in debug (buildBytes buf)
"Bytes \"00\""
```

[Source of `emitUvarint`](../../stdlib/byte_builder.mdk#L213)

### `emitU16LE`

```
emitU16LE : U16 -> Builder -> Unit
emitU16LE v buf
```

Types: [`Builder`](#builder)

Appends a `U16` as two bytes, least significant byte first. The inverse
of `byte_parser.leU16`.

[Source of `emitU16LE`](../../stdlib/byte_builder.mdk#L223)

### `emitU24LE`

```
emitU24LE : Int -> Builder -> Unit
emitU24LE v buf
```

Types: [`Builder`](#builder)

Appends a three-byte unsigned integer, least significant byte first.
The inverse of `leUint 3`.

[Source of `emitU24LE`](../../stdlib/byte_builder.mdk#L232)

### `emitU32LE`

```
emitU32LE : U32 -> Builder -> Unit
emitU32LE v buf
```

Types: [`Builder`](#builder)

Appends a `U32` as four bytes, least significant byte first. The inverse
of `byte_parser.leU32`.

[Source of `emitU32LE`](../../stdlib/byte_builder.mdk#L241)

### `emitU64LE`

```
emitU64LE : U64 -> Builder -> Unit
emitU64LE v buf
```

Types: [`Builder`](#builder)

Appends a `U64` as eight bytes, least significant byte first. The inverse
of `byte_parser.leU64`.

[Source of `emitU64LE`](../../stdlib/byte_builder.mdk#L252)

### `emitBeSint`

```
emitBeSint : Int -> Int -> Builder -> Unit
emitBeSint nbytes v buf
```

Types: [`Builder`](#builder)

Appends a signed integer as `nbytes` bytes in two's complement, most
significant byte first. The inverse of `beSint nbytes`.

[Source of `emitBeSint`](../../stdlib/byte_builder.mdk#L265)

### `emitBeUint`

```
emitBeUint : Int -> Int -> Builder -> Unit
emitBeUint n v buf
```

Types: [`Builder`](#builder)

Appends a non-negative integer as `nbytes` bytes, most significant
byte first. The inverse of `beUint nbytes`.

[Source of `emitBeUint`](../../stdlib/byte_builder.mdk#L290)

### `emitLeSint`

```
emitLeSint : Int -> Int -> Builder -> Unit
emitLeSint nbytes v buf
```

Types: [`Builder`](#builder)

Appends a signed integer as `nbytes` bytes in two's complement, least
significant byte first. The inverse of `leSint nbytes`.

[Source of `emitLeSint`](../../stdlib/byte_builder.mdk#L300)

### `emitLeUint`

```
emitLeUint : Int -> Int -> Builder -> Unit
emitLeUint n v buf
```

Types: [`Builder`](#builder)

Appends a non-negative integer as `nbytes` bytes, least significant
byte first. The inverse of `leUint nbytes`.

[Source of `emitLeUint`](../../stdlib/byte_builder.mdk#L312)

