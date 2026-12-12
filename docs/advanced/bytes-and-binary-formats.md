# Bytes and Binary Formats

The guide works in text: strings, lines, JSON. A good deal of real data is not
text. File formats, network protocols, hashes and compressed streams are
sequences of bytes with a layout someone has specified, and reading or writing
one means dealing in exact widths and byte orders. This chapter covers the types
and modules for that: the sized integers, `Bytes`, and the pair of modules that
write and read a binary layout. It ends with a small file format, encoded and
decoded in full.

## Integers with a width

`Int` is the number type for counting and arithmetic. It holds 63 bits, and an
operation that leaves that range stops the program:

```
overflow.mdk:1:16: runtime error [E-INT-OVERFLOW]: 4611686018427387903 + 1 overflows Int
```

That is the right behavior for a count, where wrapping around would be a silent
wrong answer. It is the wrong behavior for a checksum or a hash, where arithmetic
modulo a power of two is the definition. For those there are the sized types
`U8`, `U16`, `U32` and `U64`, and the signed `I32` and `I64`. Each has a module
of the same name in lowercase.

```medaka
import u8 as U8

main =
  let top : U8 = 255
  println (top + 1)
  println (U8.toInt top + 1)
  println (U8.tryFromInt 300)
  println (U8.truncate 300)
  println (U8.toHex 10)
  println (checkedAdd intMaxBound 1)
```

```medaka-expect
0
256
None
44
0a
None
```

Arithmetic on a sized type wraps, so `255 + 1` is `0` for a `U8`. Moving between
`Int` and a sized type is always explicit, and the name of each conversion says
what happens to a value that does not fit:

- `toInt` widens, and cannot fail.
- `tryFromInt` answers `None` for a value out of range.
- `truncate` keeps the low bits and discards the rest, so `300` becomes `44`.

A literal with a sized type is checked when the program is compiled, and one
that does not fit is refused:

```
error: sized.mdk:4:17: integer literal 256 does not fit U8 (0..255)
  |
4 |   let top : U8 = 256
  |                  ^
```

The last line of the example is the other tool for arithmetic on untrusted
numbers. `checkedAdd`, `checkedSub` and `checkedMul` do `Int` arithmetic and
return `None` instead of stopping the program. Use them wherever an operand
comes from outside, such as a length field read from a file.

The import in the example is not optional even though `U8` is a built-in type
name. The type's implementations, `Display` among them, live in the `u8` module,
and an import of the module is what brings them into scope.

## `Bytes`

`Bytes` is an immutable sequence of bytes, each a `U8`. It is the type to use
for data that is bytes: file contents, a digest, an encoded message. It stores
one byte per byte, and compares, hashes and concatenates like a string.

```medaka
import bytes as B
import hex as H

main =
  let magic = B.fromU8Array [|0x45, 0x58, 0x50, 0x31|]
  let text = B.encodeUtf8 "héllo"
  println (B.length text)
  println (stringLength "héllo")
  println (debug magic)
  println (B.decodeUtf8 magic)
  println (H.encode (magic ++ text))
  println magic[0]
  println (B.get 9 magic)
```

```medaka-expect
6
5
Bytes "45585031"
Some EXP1
4558503168c3a96c6c6f
69
None
```

A few things to take from this:

- **Text becomes bytes through an encoding.** `encodeUtf8` gives the UTF-8 bytes
  of a string, and the byte count is not the character count: `é` is two bytes.
- **Not every byte sequence is text.** `decodeUtf8` returns an `Option`, because
  bytes that are not valid UTF-8 have no string. `decodeUtf8Lossy` substitutes a
  replacement character instead of refusing.
- **`debug` prints hexadecimal.** `Bytes "45585031"` is unambiguous for any
  content, and the `hex` module produces the same digits as a `String` when you
  need them.
- **Indexing follows the usual pattern.** `b[i]` panics on an index out of range,
  and `get` returns an `Option`.

Import the module with an alias. Many of its names, `length`, `take`, `map`,
`fold`, are also prelude or `list` names.

`MutBytes`, from `mut_bytes`, is the mutable form for the rare case of filling a
buffer byte by byte. For building a value in order, a builder is easier.

## Writing a layout: `bytebuilder`

A binary format is a sequence of fields, each with a width and a byte order. A
`Builder` collects bytes in the order you emit them, and each emit function
writes one field:

| Function | Writes |
|---|---|
| `emitU8` | one byte |
| `emitU16BE`, `emitU32BE`, `emitU64BE` | a sized integer, most significant byte first |
| `emitU16LE`, `emitU32LE`, `emitU64LE` | the same, least significant byte first |
| `emitBytes` | a `Bytes` value as it is |

The suffix names the byte order. `BE`, big-endian, is the order most network
protocols use, and many file formats use `LE`, little-endian. The format's
specification says which, and nothing is assumed.

An emit function takes the value and then the builder, and returns `Unit`. A
builder is created with `newBuilder ()` and turned into a `Bytes` with
`buildBytes`.

## Reading a layout: `byteparser`

`byteparser` is the reading side. A `ByteParser a` consumes some bytes and
produces an `a`, or fails with a message and the position where it failed.
There is a reader for each emit function, `beU16` for `emitU16BE` and so on, and
`anyByte`, `byte`, `takeBytes` and `eof` for single bytes, an expected byte, a
run of bytes, and the end of the input.

Parsers are combined in a `defer` block, where each line runs one parser and
names its result. A `defer` block is a `do` block for types that hold a function,
which a parser does.
[A Thenable of Your Own](interfaces-3-thenable.md#when-the-type-holds-a-function)
explains why the two are separate. The last line produces the block's value with
`deferPure`.

## A worked format

Here is a file format for the guide's expense ledger. All integers are
big-endian.

| Field | Size | Contents |
|---|---|---|
| magic | 4 bytes | the ASCII letters `EXP1` |
| count | 2 bytes | the number of entries |
| entries | | `count` entries, each as below |

Each entry is:

| Field | Size | Contents |
|---|---|---|
| cents | 4 bytes | the amount in cents |
| category | 1 byte | a category number |
| length | 1 byte | the length of the payee in bytes |
| payee | `length` bytes | the payee, in UTF-8 |

The encoder writes those fields in order, and the decoder reads them in the same
order:

```medaka
import bytebuilder.{
  Builder, buildBytes, emitBytes, emitU16BE, emitU32BE, emitU8, newBuilder
}
import byteparser.{
  ByteParser, anyByte, beU16, beU32, byte, eof, failWith, runByteParser,
  takeBytes
}
import bytes as B
import bytes.{Bytes}
import hex as H
import u16 as U16
import u32 as U32
import u8 as U8

data Entry = {
  cents : Int,
  category : Int,
  payee : String,
} deriving (Eq, Debug)

writeEntry : Builder -> Entry -> Unit
writeEntry out e =
  let name = B.encodeUtf8 e.payee
  emitU32BE (U32.truncate e.cents) out
  emitU8 (U8.truncate e.category) out
  emitU8 (U8.truncate (B.length name)) out
  emitBytes name out

encode : List Entry -> Bytes
encode entries =
  let out = newBuilder ()
  emitBytes (B.encodeUtf8 "EXP1") out
  emitU16BE (U16.truncate (length entries)) out
  each (writeEntry out) entries
  buildBytes out

entry : ByteParser Entry
entry = defer
  cents <- beU32
  category <- anyByte
  size <- anyByte
  name <- takeBytes (U8.toInt size)
  match B.decodeUtf8 name
    Some payee => deferPure Entry {
      cents = U32.toInt cents,
      category = U8.toInt category,
      payee = payee,
    }
    None => failWith "payee is not UTF-8"

entries : Int -> ByteParser (List Entry)
entries 0 = deferPure []
entries n = defer
  first <- entry
  rest <- entries (n - 1)
  deferPure (first :: rest)

ledger : ByteParser (List Entry)
ledger = defer
  _ <- byte 0x45
  _ <- byte 0x58
  _ <- byte 0x50
  _ <- byte 0x31
  count <- beU16
  found <- entries (U16.toInt count)
  _ <- eof
  deferPure found

decode : Bytes -> Result String (List Entry)
decode bytes = runByteParser ledger bytes

main =
  let sample = [
    Entry { cents = 450, category = 1, payee = "Cafe Fish" },
    Entry { cents = 120000, category = 2, payee = "Landlord" },
  ]
  let bytes = encode sample
  println (B.length bytes)
  println (H.encode bytes)
  println (decode bytes == Ok sample)
  println (debug (decode (B.take 12 bytes)))
  println (debug (decode (B.fromU8Array [|0x45, 0x58, 0x50, 0x32|])))
```

```medaka-expect
35
455850310002000001c201094361666520466973680001d4c002084c616e646c6f7264
True
Err "unexpected end of input at byte 12"
Err "unexpected byte at byte 3"
```

The hexadecimal line can be read against the tables. `45585031` is `EXP1`, `0002`
is the count, `000001c2` is 450, `01` is the category, `09` is the length of
"Cafe Fish", and its nine bytes follow.

Three points about the decoder:

- **The round trip is the test.** `decode (encode sample) == Ok sample` holds
  because the two functions name the same fields in the same order with the same
  widths. A `prop` over generated entries would check it for more than one
  sample.
- **Truncated and malformed input are reported, with a position.** Cutting the
  file short gives "unexpected end of input", and a wrong magic number gives
  "unexpected byte" at the offset of the byte that did not match. Neither case
  needed any code in the decoder. A parser that runs out of bytes fails, and a
  failure anywhere stops the whole `defer` block.
- **`eof` rejects trailing bytes.** Without it, a file with extra data after the
  last entry would decode successfully and the extra bytes would be ignored.

The encoder has a weakness that the types make visible. `U8.truncate` on the
payee length silently shortens the number if a payee is longer than 255 bytes,
and the file it writes would then be wrong. An encoder for real use would check
with `U8.tryFromInt` and report the entry that does not fit. The rule of thumb is
that `truncate` belongs where discarding high bits is the intent, and
`tryFromInt` wherever the value is supposed to fit.

## Where the bytes come from

`readFileBytes` and `writeFileBytes` move a whole file at once, as an array of
integers that `bytes.fromArray` and `bytes.toArray` convert. For a file too large
to hold in memory, the [`file`](../stdlib/file.md) module reads and writes
`Bytes` through a handle, a chunk at a time. The network modules send and
receive `Bytes` directly.

For formats that already exist, look in the standard library before writing a
parser: [`base64`](../stdlib/base64.md), [`hex`](../stdlib/hex.md), and
SHA-256 in [`crypto.sha256`](../stdlib/crypto.sha256.md) all take or produce
`Bytes`.
