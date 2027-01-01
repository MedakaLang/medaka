# byte_parser

Parser combinators over `Bytes`.

Import it in either form:

```
import byte_parser                    -- ByteParser.run
import byte_parser.{ByteParser, run}  -- run
```

A `ByteParser a` reads a `Bytes` value from a position and produces a
value or a positioned error. The single-byte primitives hand out a `U8`;
every element of `Bytes` is a byte by construction, so there is nothing
for a single-byte read to reject. Build a parser from the
primitives (`byte`, `satisfy`, `takeBytes`, the integer and float
readers) and the combinators (`many`, `orElse`, `choice`, `between`),
sequence parsers with `defer` notation, and run the result with
`run`, or `runWithin` to parse a sub-range
`[start, end)` of a larger `Bytes` value without copying it.

Parsers backtrack: a failed parser never advances the position, and
`orElse p q` runs `q` from the position where `p` started. The integer
readers name their byte order and width, as in `beUint 4` for a four-byte
big-endian unsigned integer and `leSint 2` for a two-byte little-endian
signed one. An `Int` reader fails rather than wrap when the value does not
fit `Int`, which only an eight-byte value can do. `beU16`, `beU32`,
`beU64`, `leU16`, `leU32` and `leU64` read a fixed-width unsigned value as
its own type, `U64` included, and `uvarint` reads a variable-width one.
`byte_builder`'s emit functions write the same
encodings.

## Results and parsers

### `BResult`

```
data BResult a
  = BOk a Int
  | BErr String Int
```

The outcome of running a parser from a position.

`BOk` carries the value and the position just past the bytes consumed.
`BErr` carries a message and the position where parsing failed. Match on
these directly when a decoder needs position-level control beyond what
the combinators give.

Instances: `Mappable`

[Source of `BResult`](../../stdlib/byte_parser.mdk#L40)

### `ByteParserE`

```
data ByteParserE (e : Effect) a
  = ByteParserE (Bytes -> Int -> Int -> <e> BResult a)
```

Types: [`Bytes`](bytes.md#bytes-1), [`BResult`](#bresult)

A parser indexed by the effect row `e` its steps may perform.

The wrapped function takes the input, a start position and an exclusive
end position, and returns a `BResult`. `ByteParser` fixes `e` to the empty
row, and every parser in this module has that type.

Instances: `DeferredMappable`, `DeferredApplicative`, `DeferredThenable`

[Source of `ByteParserE`](../../stdlib/byte_parser.mdk#L61)

### `ByteParser`

```
type ByteParser a = ByteParserE <> a
```

Types: [`ByteParserE`](#byteparsere)

A parser whose steps perform no effects. Every parser this module
exports has this type.

[Source of `ByteParser`](../../stdlib/byte_parser.mdk#L66)

### `runFrom`

```
runFrom : ByteParserE e a -> Bytes -> Int -> Int -> <e> BResult a
runFrom _ input pos end
```

Types: [`ByteParserE`](#byteparsere), [`Bytes`](bytes.md#bytes-1), [`BResult`](#bresult)

Runs `p` on `input` from position `pos`, bounded to `[pos, end)`, and
returns the raw `BResult`.

A primitive that delegates to another parser (rather than composing with
the combinators above) must call `runFrom` with the same `end` it was
itself handed, never `length input`, or it escapes a bound set by
`runWithin`. `run` and `runWithin` are the forms
that supply `end` themselves and return a `Result`.

```medaka
> runWithin 0 1 (ByteParserE (input pos end => runFrom (takeBytes 2) input pos end)) (fromU8Array [|1, 2, 3|])
Err "unexpected end of input at byte 1"
```

[Source of `runFrom`](../../stdlib/byte_parser.mdk#L79)

### `onOk`

```
onOk : BResult a -> (a -> Int -> <e> BResult b) -> <e> BResult b
onOk _ k
```

Types: [`BResult`](#bresult)

Continues from a successful result.

Applies `k` to the value and position of a `BOk`, and passes a `BErr`
through unchanged.

[Source of `onOk`](../../stdlib/byte_parser.mdk#L92)

## Alternatives

### `noMatch`

```
noMatch : ByteParserE e a
```

Types: [`ByteParserE`](#byteparsere)

A parser that always fails, consuming nothing.

[Source of `noMatch`](../../stdlib/byte_parser.mdk#L124)

### `orElse`

```
orElse : ByteParserE e a -> ByteParserE e a -> ByteParserE e a
orElse p q
```

Types: [`ByteParserE`](#byteparsere)

Tries `p`, and when it fails, runs `q` from the same starting position.

```medaka
> run (orElse (byte 1) (byte 2)) (fromU8Array [|2|])
Ok 2
```

[Source of `orElse`](../../stdlib/byte_parser.mdk#L132)

## Primitives

### `failWith`

```
failWith : String -> ByteParser a
failWith msg
```

A parser that always fails with `msg`, consuming nothing.

```medaka
import byte_parser.{ByteParser, byte, failWith, orElse}

-- The first byte of a message, with an error that says what was expected.
version : ByteParser U8
version = orElse (byte 1) (failWith "only version 1 is supported")
```

[Source of `failWith`](../../stdlib/byte_parser.mdk#L149)

### `satisfy`

```
satisfy : (U8 -> Bool) -> ByteParser U8
satisfy pred
```

One byte that satisfies `pred`.

```medaka
> run (satisfy (b => b == 65)) (fromU8Array [|65, 66, 67|])
Ok 65
> run (satisfy (b => b == 65)) (fromU8Array [|99|])
Err "unexpected byte at byte 0"
```

[Source of `satisfy`](../../stdlib/byte_parser.mdk#L159)

### `anyByte`

```
anyByte : ByteParser U8
```

Any one byte.

```medaka
> run anyByte (fromU8Array [|42|])
Ok 42
```

[Source of `anyByte`](../../stdlib/byte_parser.mdk#L174)

### `byte`

```
byte : U8 -> ByteParser U8
byte b
```

Exactly the byte `b`.

```medaka
> run (byte 0xFF) (fromU8Array [|255, 0|])
Ok 255
> run (byte 0x00) (fromU8Array [|1|])
Err "unexpected byte at byte 0"
```

[Source of `byte`](../../stdlib/byte_parser.mdk#L184)

### `eof`

```
eof : ByteParser Unit
```

Succeeds at the end of the input, consuming nothing.

```medaka
> run eof (fromU8Array [||])
Ok ()
> run eof (fromU8Array [|1|])
Err "expected end of input at byte 0"
```

[Source of `eof`](../../stdlib/byte_parser.mdk#L194)

### `peek`

```
peek : ByteParser U8
```

The byte at the current position, without consuming it. Fails at the
end of the input.

```medaka
> run (deferThen peek (b => deferMap (rest => (b, rest)) (takeBytes 2))) (fromU8Array [|7, 8, 9|])
Ok (7, Bytes "0708")
```

[Source of `peek`](../../stdlib/byte_parser.mdk#L208)

## Combinators

### `many`

```
many : ByteParser a -> ByteParser (List a)
many p
```

Zero or more `p`, until it fails.

Also stops when `p` succeeds without consuming anything, so `many` of
such a parser terminates.

```medaka
> run (many (byte 1)) (fromU8Array [|1, 1, 1, 2|])
Ok [1, 1, 1]
```

[Source of `many`](../../stdlib/byte_parser.mdk#L222)

### `some`

```
some : ByteParser a -> ByteParser (List a)
some p
```

One or more `p`.

```medaka
> run (some (byte 2)) (fromU8Array [|2, 2, 3|])
Ok [2, 2]
> run (some (byte 2)) (fromU8Array [|3|])
Err "unexpected byte at byte 0"
```

[Source of `some`](../../stdlib/byte_parser.mdk#L241)

### `sepBy1`

```
sepBy1 : ByteParser a -> ByteParser b -> ByteParser (List a)
sepBy1 p sep
```

One or more `p`, separated by `sep`.

[Source of `sepBy1`](../../stdlib/byte_parser.mdk#L251)

### `sepBy`

```
sepBy : ByteParser a -> ByteParser b -> ByteParser (List a)
sepBy p sep
```

Zero or more `p`, separated by `sep`.

```medaka
> run (sepBy (byte 1) (byte 0)) (fromU8Array [|1, 0, 1, 0, 1|])
Ok [1, 1, 1]
> run (sepBy (byte 1) (byte 0)) (fromU8Array [|9|])
Ok []
```

[Source of `sepBy`](../../stdlib/byte_parser.mdk#L268)

### `optional`

```
optional : ByteParser a -> ByteParser (Option a)
optional p
```

Types: [`Option`](core.md#option)

`Some` the result of `p`, or `None` when `p` fails, consuming nothing.

```medaka
> run (optional (byte 5)) (fromU8Array [|5|])
Ok (Some 5)
> run (optional (byte 5)) (fromU8Array [|9|])
Ok None
```

[Source of `optional`](../../stdlib/byte_parser.mdk#L280)

### `between`

```
between : ByteParser open -> ByteParser close -> ByteParser a -> ByteParser a
between open close p
```

The result of `p` parsed between `open` and `close`.

```medaka
> run (between (byte 40) (byte 41) (byte 65)) (fromU8Array [|40, 65, 41|])
Ok 65
```

[Source of `between`](../../stdlib/byte_parser.mdk#L290)

### `choice`

```
choice : List (ByteParser a) -> ByteParser a
```

The result of the first parser in the list that succeeds. Fails when
the list is empty or every parser fails.

```medaka
> run (many (choice [byte 1, byte 2])) (fromU8Array [|2, 1, 3|])
Ok [2, 1]
```

[Source of `choice`](../../stdlib/byte_parser.mdk#L305)

### `chainl1`

```
chainl1 : ByteParser a -> ByteParser (a -> a -> a) -> ByteParser a
chainl1 p op
```

One or more `p` separated by `op`, combined from the left.

`op` yields a binary function, and each one is applied to the value so
far and the next `p`.

This reads digits joined by minus signs, so `9-2-3` is `4`:

```medaka
import byte_parser.{ByteParser, byte, chainl1, satisfy}
import u8 as U8

digit : ByteParser Int
digit = deferMap (b => U8.toInt b - 48) (satisfy (b => b >= 48 && b <= 57))

difference : ByteParser Int
difference = chainl1 digit (deferMap (_ => (-)) (byte 45))
```

[Source of `chainl1`](../../stdlib/byte_parser.mdk#L327)

### `takeBytes`

```
takeBytes : Int -> ByteParser Bytes
takeBytes n
```

Types: [`Bytes`](bytes.md#bytes-1)

Exactly `n` bytes, as a `Bytes`.

Fails when fewer than `n` bytes remain, even when `n` is far larger than
any real input could hold: the bound check never overflows.

```medaka
> run (takeBytes 3) (fromU8Array [|10, 20, 30, 40|])
Ok (Bytes "0a141e")
> run (deferThen anyByte (_ => takeBytes 4611686018427387903)) (fromU8Array [|10, 20, 30, 40|])
Err "unexpected end of input at byte 4"
```

[Source of `takeBytes`](../../stdlib/byte_parser.mdk#L358)

## Integers and floats

### `beUint`

```
beUint : Int -> ByteParser Int
beUint n
```

An unsigned integer of `n` bytes, most significant byte first.

Fails when fewer than `n` bytes remain, and when the value is larger than
`Int` holds, which needs eight bytes or more; `beU64` reads any eight.

```medaka
> run (beUint 2) (fromU8Array [|1, 2|])
Ok 258
> run (beUint 1) (fromU8Array [|255|])
Ok 255
> run (beUint 4) (fromU8Array [|0, 0, 1, 0|])
Ok 256
> run (beUint 8) (fromU8Array [|64, 0, 0, 0, 0, 0, 0, 0|])
Err "integer does not fit Int (read a U64 with beU64 or leU64) at byte 7"
```

[Source of `beUint`](../../stdlib/byte_parser.mdk#L387)

### `beSint`

```
beSint : Int -> ByteParser Int
beSint n
```

A signed two's-complement integer of `n` bytes, most significant byte
first.

```medaka
> run (beSint 1) (fromU8Array [|255|])
Ok (-1)
> run (beSint 1) (fromU8Array [|127|])
Ok 127
> run (beSint 2) (fromU8Array [|255, 255|])
Ok (-1)
> run (beSint 2) (fromU8Array [|0, 1|])
Ok 1
> run (beSint 9) (fromU8Array [|255, 255, 255, 255, 255, 255, 255, 255, 254|])
Ok (-2)
```

[Source of `beSint`](../../stdlib/byte_parser.mdk#L418)

### `beFloat64`

```
beFloat64 : ByteParser Float
```

A 64-bit IEEE 754 float from eight bytes, most significant byte first.

```medaka
> run beFloat64 (fromU8Array [|63, 248, 0, 0, 0, 0, 0, 0|])
Ok 1.5
> run beFloat64 (fromU8Array [|192, 0, 0, 0, 0, 0, 0, 0|])
Ok (-2.0)
```

[Source of `beFloat64`](../../stdlib/byte_parser.mdk#L458)

### `leUint`

```
leUint : Int -> ByteParser Int
leUint n
```

An unsigned integer of `n` bytes, least significant byte first.

Fails when fewer than `n` bytes remain, and when the value is larger than
`Int` holds, which needs eight bytes or more; `leU64` reads any eight.

```medaka
> run (leUint 2) (fromU8Array [|2, 1|])
Ok 258
> run (leUint 1) (fromU8Array [|255|])
Ok 255
> run (leUint 4) (fromU8Array [|0, 1, 0, 0|])
Ok 256
```

[Source of `leUint`](../../stdlib/byte_parser.mdk#L475)

### `leSint`

```
leSint : Int -> ByteParser Int
leSint n
```

A signed two's-complement integer of `n` bytes, least significant byte
first.

```medaka
> run (leSint 1) (fromU8Array [|255|])
Ok (-1)
> run (leSint 1) (fromU8Array [|127|])
Ok 127
> run (leSint 2) (fromU8Array [|255, 255|])
Ok (-1)
> run (leSint 2) (fromU8Array [|1, 0|])
Ok 1
```

[Source of `leSint`](../../stdlib/byte_parser.mdk#L507)

### `leFloat64`

```
leFloat64 : ByteParser Float
```

A 64-bit IEEE 754 float from eight bytes, least significant byte first.

```medaka
> run leFloat64 (fromU8Array [|0, 0, 0, 0, 0, 0, 248, 63|])
Ok 1.5
> run leFloat64 (fromU8Array [|0, 0, 0, 0, 0, 0, 0, 192|])
Ok (-2.0)
```

[Source of `leFloat64`](../../stdlib/byte_parser.mdk#L526)

## Fixed-width unsigned readers

### `beU16`

```
beU16 : ByteParser U16
```

A `U16` from two bytes, most significant byte first. The inverse of
`byte_builder.emitU16BE`.

```medaka
> run beU16 (fromU8Array [|1, 2|])
Ok 258
```

[Source of `beU16`](../../stdlib/byte_parser.mdk#L539)

### `beU32`

```
beU32 : ByteParser U32
```

A `U32` from four bytes, most significant byte first. The inverse of
`byte_builder.emitU32BE`.

```medaka
> run beU32 (fromU8Array [|255, 255, 255, 255|])
Ok 4294967295
```

[Source of `beU32`](../../stdlib/byte_parser.mdk#L550)

### `beU64`

```
beU64 : ByteParser U64
```

A `U64` from eight bytes, most significant byte first. The inverse of
`byte_builder.emitU64BE`. Every eight-byte value fits, so this never
fails for want of range.

```medaka
> run beU64 (fromU8Array [|255, 255, 255, 255, 255, 255, 255, 255|])
Ok 18446744073709551615
```

[Source of `beU64`](../../stdlib/byte_parser.mdk#L562)

### `uvarint`

```
uvarint : ByteParser U64
```

A `U64` written as an unsigned LEB128 varint: seven bits per byte, least
significant group first, with the high bit set on every byte but the last.
The inverse of `byte_builder.emitUvarint`.

Only the shortest encoding of a value in `0` to `2^64 - 1` is accepted, so
a value has one reading. Three refusals, each with its own message:
`uvarint: truncated` when the input ends on a byte with the high bit set,
`uvarint: non-minimal` when the last byte is `0x00` after at least one
byte, and `uvarint: over-long` when the tenth byte is above `0x01`, which
would put the value past `2^64 - 1`. A failed `uvarint` consumes nothing.

Classify a refusal by its message, not by its position. The position
separates truncated (the end of the input) from the other two, but
non-minimal reports the index of the final `0x00` byte and over-long the
index of the tenth byte, and those coincide when the first nine bytes all
have the high bit set.

```medaka
> run uvarint (fromU8Array [|172, 2|])
Ok 300
> run uvarint (fromU8Array [|128|])
Err "uvarint: truncated at byte 1"
> run uvarint (fromU8Array [|129, 0|])
Err "uvarint: non-minimal at byte 1"
> run uvarint (fromU8Array [|255, 255, 255, 255, 255, 255, 255, 255, 255, 2|])
Err "uvarint: over-long at byte 9"
```

[Source of `uvarint`](../../stdlib/byte_parser.mdk#L599)

### `leU16`

```
leU16 : ByteParser U16
```

A `U16` from two bytes, least significant byte first. The inverse of
`byte_builder.emitU16LE`.

```medaka
> run leU16 (fromU8Array [|2, 1|])
Ok 258
```

[Source of `leU16`](../../stdlib/byte_parser.mdk#L625)

### `leU32`

```
leU32 : ByteParser U32
```

A `U32` from four bytes, least significant byte first. The inverse of
`byte_builder.emitU32LE`.

```medaka
> run leU32 (fromU8Array [|4, 3, 2, 1|])
Ok 16909060
```

[Source of `leU32`](../../stdlib/byte_parser.mdk#L636)

### `leU64`

```
leU64 : ByteParser U64
```

A `U64` from eight bytes, least significant byte first. The inverse of
`byte_builder.emitU64LE`.

```medaka
> run leU64 (fromU8Array [|21, 124, 74, 127, 185, 121, 55, 158|])
Ok 11400714819323198485
```

[Source of `leU64`](../../stdlib/byte_parser.mdk#L647)

## Running a parser

### `run`

```
run : ByteParser a -> Bytes -> Result String a
run p bytes
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result)

The result of running `p` on `bytes` from position `0`.

`Err` carries the failure message and the byte position where it
happened. Bytes left over after `p` succeeds are not an error; sequence
`p` with `eof` to require that the whole input is consumed.

```medaka
> run (byte 42) (fromU8Array [|42|])
Ok 42
> run (byte 42) (fromU8Array [|7|])
Err "unexpected byte at byte 0"
```

[Source of `run`](../../stdlib/byte_parser.mdk#L673)

### `runWithin`

```
runWithin : Int -> Int -> ByteParser a -> Bytes -> Result String a
runWithin start end p bytes
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result)

The result of running `p` on the half-open sub-range `[start, end)` of
`bytes`, without copying it.

Behaves as running `p` on `bytes.[start..end]` would, but every length
check inside `p` sees `end` rather than `bytes`' own length, so a parser
that reads to the end of its input stops at `end`, not at the end of the
larger `bytes` value it was carved from. A position in a returned `Err`
is always an absolute offset into `bytes` itself, never relative to
`start`. `start < 0`, `end < start` or `end > length bytes` is a
malformed range and fails without running `p` at all, rather than
parsing an empty or truncated input.

```medaka
> runWithin 1 3 (many anyByte) (fromU8Array [|10, 20, 30, 40|])
Ok [20, 30]
> runWithin 0 1 beU16 (fromU8Array [|1, 2|])
Err "unexpected end of input at byte 1"
> runWithin 2 1 anyByte (fromU8Array [|1, 2, 3|])
Err "invalid range [2, 1) for input of length 3"
```

[Source of `runWithin`](../../stdlib/byte_parser.mdk#L697)

