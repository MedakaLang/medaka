# crypto.sha256

SHA-256 hashing of a byte string (FIPS 180-4).

Import it in either form:

```
import crypto.sha256           -- Sha256.digest
import crypto.sha256.{digest}  -- digest
```

A message is `Bytes` and so is the digest, 32 bytes, most significant byte
of each word first.

There is no incremental form. A message is hashed in one call.

## `resumeFrom`

```
resumeFrom : (U32, U32, U32, U32, U32, U32, U32, U32) -> Int -> Bytes -> Bytes
resumeFrom priorState priorBytes msg
```

Types: [`Bytes`](bytes.md#bytes-1)

The digest of a message that ends in `msg`, given the hash state
`priorState` after its first `priorBytes` bytes.

`crypto.hmac` uses it to hash a key once for many messages. To hash a
whole message, use `digest`.

[Source of `resumeFrom`](../../stdlib/crypto/sha256.mdk#L248)

## `foldKeyBlock`

```
foldKeyBlock : Bytes -> (U32, U32, U32, U32, U32, U32, U32, U32)
foldKeyBlock block
```

Types: [`Bytes`](bytes.md#bytes-1)

The hash state after one block of 64 bytes, for `resumeFrom` to go on
from. Panics when `block` has another length.

[Source of `foldKeyBlock`](../../stdlib/crypto/sha256.mdk#L264)

## `digest`

```
digest : Bytes -> Bytes
digest msg
```

Types: [`Bytes`](bytes.md#bytes-1)

The 32-byte SHA-256 digest of `msg`.

```medaka
> digest (Bytes.encodeUtf8 "abc")
Bytes "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
```

[Source of `digest`](../../stdlib/crypto/sha256.mdk#L280)

