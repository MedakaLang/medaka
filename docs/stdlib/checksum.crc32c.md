# checksum.crc32c

The CRC-32C checksum of a byte string, the Castagnoli variant of CRC-32.

Import it in either form:

```
import checksum.crc32c           -- Crc32c.digest
import checksum.crc32c.{digest}  -- digest
```

CRC-32C is the checksum of iSCSI, ext4, SCTP, LevelDB and RocksDB, Snappy
framing, and the object checksums of S3 and Cloud Storage. It catches
accidental corruption, such as flipped bits or a truncated file. It is not
a cryptographic hash: anyone can make two inputs with the same checksum,
so it never shows that data was not tampered with. `crypto.sha256` is the
hash for that.

It differs from `checksum.crc32` only in its polynomial, so the two give
different values for the same bytes.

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

The CRC-32C of the bytes.

```medaka
> digest (encodeUtf8 "123456789")
3808858755
```

[Source of `digest`](../../stdlib/checksum/crc32c.mdk#L29)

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
3808858755
```

[Source of `update`](../../stdlib/checksum/crc32c.mdk#L40)

