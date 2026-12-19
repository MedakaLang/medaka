# crypto.sha1

SHA-1 hashing of a byte string (FIPS 180-4 §6.1, RFC 3174).

The digest is 20 bytes, most significant byte of each word first.

SHA-1 is for legacy protocols that fix it as a constant. RFC 6455 §4.2.2
defines the WebSocket opening handshake's `Sec-WebSocket-Accept` as a SHA-1
of the client key concatenated with a fixed GUID; that value is a protocol
constant and authenticates nothing. Do not use SHA-1 for content
addressing, signing or anything secret: `crypto.sha256` is the hash for
those.

There is no incremental form. A message is hashed in one call.

## `digest`

```
digest : Bytes -> Bytes
digest msg
```

The 20-byte SHA-1 digest of `msg`.

