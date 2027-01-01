# checksum.crc_table

Table-driven CRC-32 checksums over any reflected polynomial.

This is a support module, written for the library itself and its tests. Programs rarely import it.

Import it in either form:

```
import checksum.crc_table                             -- CrcTable.fromPolynomial
import checksum.crc_table.{CrcTable, fromPolynomial}  -- fromPolynomial
```

A `CrcTable` holds the 256 precomputed remainders of one 32-bit
polynomial. `checksum.crc32` (the gzip, zip and PNG checksum) and
`checksum.crc32c` (the Castagnoli checksum) are built on it. Use this
module directly only for a CRC-32 variant those two do not cover.

The variants this module computes all read bits least significant first,
start the register at all ones and invert it at the end. That is what
makes the running value the finished checksum: summing starts from `0`,
and no separate finishing step exists.

## `CrcTable`

```
data CrcTable  -- abstract: the constructors are not exported
```

The remainders of one polynomial, the first argument of `update`.

Build one with `fromPolynomial`, once, as a top-level value: building
costs 2048 steps, and a table never changes.

[Source of `CrcTable`](../../stdlib/checksum/crc_table.mdk#L25)

## `fromPolynomial`

```
fromPolynomial : U32 -> CrcTable
fromPolynomial poly
```

The table for a polynomial written in reflected form.

Reflected form puts the coefficient of x^0 in the most significant bit
and that of x^31 in the least; the coefficient of x^32 is always one and
is left out. In this form 3988292384 (hexadecimal edb88320) is the IEEE
802.3 polynomial, and 2197175160 (hexadecimal 82f63b78) is Castagnoli's.

```medaka
> update (fromPolynomial 3988292384) (encodeUtf8 "123456789") 0
3421780262
```

[Source of `fromPolynomial`](../../stdlib/checksum/crc_table.mdk#L36)

## `update`

```
update : CrcTable -> Bytes -> U32 -> U32
update table bs crc
```

Types: [`Bytes`](bytes.md#bytes-1)

The checksum of the bytes already summed into `crc`, followed by `bs`,
under the polynomial of `table`.

Start from `0`. Summing a stream piece by piece gives the same result as
summing the whole in one call.

```medaka
> 0 |> update (fromPolynomial 2197175160) (encodeUtf8 "123456789")
3808858755
```

[Source of `update`](../../stdlib/checksum/crc_table.mdk#L62)

