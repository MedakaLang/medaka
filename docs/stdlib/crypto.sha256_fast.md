# crypto.sha256_fast

SHA-256 of non-secret data, computed in the runtime.

Import it in either form:

```
import crypto.sha256_fast           -- Sha256Fast.digest
import crypto.sha256_fast.{digest}  -- digest
```

`digest` returns the same 32-byte digest as `crypto.sha256.digest`.
The runtime kernel makes no constant-time promise, so code that hashes
secret material (HMAC, signing) uses `crypto.sha256.digest`, the audited
Medaka implementation, and never this module.

## `digest`

```
digest : Bytes -> Bytes
digest msg
```

Types: [`Bytes`](bytes.md#bytes-1)

The 32-byte SHA-256 digest of `msg`, computed natively.

[Source of `digest`](../../stdlib/crypto/sha256_fast.mdk#L11)

