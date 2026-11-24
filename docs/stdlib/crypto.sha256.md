# crypto.sha256

SHA-256 hashing of a byte string (FIPS 180-4).

A message is `Bytes` and so is the digest, 32 bytes, most significant byte
of each word first.

A message is hashed in one call with `sha256`. The other two functions
are the pieces `crypto.hmac` builds its keyed form from.

## `sha256ResumeFrom`

```
sha256ResumeFrom : (U32, U32, U32, U32, U32, U32, U32, U32) -> Int -> Bytes -> Bytes
sha256ResumeFrom priorState priorBytes msg
```

The digest of a message whose first `priorBytes` bytes were hashed
earlier, leaving the state `priorState`, and whose remaining bytes are
`msg`.

`priorBytes` must be a multiple of 64. This exists for `crypto.hmac`;
to hash a message, use `sha256`.

## `sha256FoldKeyBlock`

```
sha256FoldKeyBlock : Bytes -> (U32, U32, U32, U32, U32, U32, U32, U32)
sha256FoldKeyBlock block
```

The hash state after one 64-byte `block`, for `sha256ResumeFrom` to
continue from. This exists for `crypto.hmac`.

## `sha256`

```
sha256 : Bytes -> Bytes
sha256 msg
```

The 32-byte SHA-256 digest of `msg`.

