# base32

Base32 encoding and decoding, per RFC 4648.

Import it in either form:

```
import base32           -- Base32.encode
import base32.{encode}  -- encode
```

`encode` uses the lowercase alphabet and never emits `=` padding.
`decode` accepts exactly that canonical form: uppercase, `=`
padding, non-alphabet characters, non-zero residual bits, and
non-canonical lengths are rejected rather than normalized.

Under the tree evaluator (`--engine eval`), `decode` fails with
`E-STACK-OVERFLOW` on a text longer than about 25,000 characters. The VM,
which `medaka run` uses by default, and compiled programs have no such
limit.

## `encode`

```
encode : Bytes -> String
encode bs
```

Types: [`Bytes`](bytes.md#bytes-1)

The bytes as lowercase, unpadded base32.

```medaka
> encode (fromU8Array [|102, 111, 111|])
"mzxw6"
```

[Source of `encode`](../../stdlib/base32.mdk#L61)

## `decode`

```
decode : String -> Result String Bytes
decode text
```

Types: [`Result`](core.md#result), [`Bytes`](bytes.md#bytes-1)

The bytes written in canonical (lowercase, unpadded) base32, as a
`Bytes`.

`Err` when the input carries padding, an uppercase letter, a character
outside the alphabet, non-zero trailing bits, or a length that no byte
sequence encodes to.

```medaka
> map toArray (decode "mzxw6")
Ok [|102, 111, 111|]
> decode "MZXW6"
Err "base32: uppercase is not canonical"
```

[Source of `decode`](../../stdlib/base32.mdk#L137)

