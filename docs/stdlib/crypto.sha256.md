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

[Source of `resumeFrom`](../../stdlib/crypto/sha256.mdk#L249)

## `foldKeyBlock`

```
foldKeyBlock : Bytes -> (U32, U32, U32, U32, U32, U32, U32, U32)
foldKeyBlock block
```

Types: [`Bytes`](bytes.md#bytes-1)

[Source of `foldKeyBlock`](../../stdlib/crypto/sha256.mdk#L267)

## `digest`

```
digest : Bytes -> Bytes
digest msg
```

Types: [`Bytes`](bytes.md#bytes-1)

The 32-byte SHA-256 digest of `msg`.

[Source of `digest`](../../stdlib/crypto/sha256.mdk#L280)

