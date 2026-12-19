# crypto.sha256_fast

SHA-256 of non-secret data, computed in the runtime.

`digest` returns the same 32-byte digest as `crypto.sha256.digest`.
The runtime kernel makes no constant-time promise, so code that hashes
secret material (HMAC, signing) uses `crypto.sha256.digest`, the audited
Medaka implementation, and never this module.

## `digest`

```
digest : Bytes -> Bytes
digest msg
```

The 32-byte SHA-256 digest of `msg`, computed natively.

