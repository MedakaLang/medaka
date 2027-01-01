# checksum.crc32

The CRC-32 checksum of a byte string, the checksum of gzip, zip and PNG.

Import it in either form:

```
import checksum.crc32           -- Crc32.digest
import checksum.crc32.{digest}  -- digest
```

A CRC-32 catches accidental corruption, such as flipped bits or a
truncated file. It is not a cryptographic hash: anyone can make two
inputs with the same checksum, so it never shows that data was not
tampered with. `crypto.sha256` is the hash for that.

This is the IEEE 802.3 polynomial, the one Ethernet, gzip, zip and PNG
use. `checksum.crc32c` is the Castagnoli variant.

The running value is the finished checksum, so a stream is summed piece
by piece with `update`, starting from `0`. `u32.toHex` writes a checksum
as 8 hexadecimal digits, and `u32.toBytesBE` and `u32.toBytesLE` write it
as 4 bytes.

## `digest`

```
digest : Bytes -> U32
digest bs
```

Types: [`Bytes`](bytes.md#bytes-1)

The CRC-32 of the bytes.

```medaka
> digest (encodeUtf8 "123456789")
3421780262
```

[Source of `digest`](../../stdlib/checksum/crc32.mdk#L27)

## `update`

```
update : Bytes -> U32 -> U32
update bs crc
```

Types: [`Bytes`](bytes.md#bytes-1)

The checksum of the bytes already summed into `crc`, followed by `bs`.

Start from `0`. Summing a stream piece by piece gives the same result as
`digest` of the whole.

```medaka
> 0 |> update (encodeUtf8 "12345") |> update (encodeUtf8 "6789")
3421780262
```

[Source of `update`](../../stdlib/checksum/crc32.mdk#L38)

