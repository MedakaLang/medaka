# crypto.sha256

SHA-256 hashing of a byte string (FIPS 180-4).

A message is `Bytes` and so is the digest, 32 bytes, most significant byte
of each word first.

There is no incremental form. A message is hashed in one call.

## `resumeFrom`

```
resumeFrom : (U32, U32, U32, U32, U32, U32, U32, U32) -> Int -> Bytes -> Bytes
resumeFrom priorState priorBytes msg
```

## `foldKeyBlock`

```
foldKeyBlock : Bytes -> (U32, U32, U32, U32, U32, U32, U32, U32)
foldKeyBlock block
```

## `digest`

```
digest : Bytes -> Bytes
digest msg
```

The 32-byte SHA-256 digest of `msg`.

