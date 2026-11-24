# tls/

The wire codec, the transcript hash, the key schedule and the
ChaCha20-Poly1305 record protection of a future TLS 1.3 client written in
Medaka, and a test-only client that completes a handshake with
`openssl s_server`. There is no state machine, engine, certificate
validation or driver yet. It is a separate project, outside the stdlib. The
design, and the reasons for each decision, are in
[docs/design/TLS-DESIGN.md](../docs/design/TLS-DESIGN.md); the sibling projects
are [xcrypto/](../xcrypto/README.md) (the primitives, and the opaque key types
this project uses) and [x509/](../x509/README.md) (the certificate reader, signature verification and path validation).

`tls/` has no CI gate: nothing runs these tests unless you do. Run one natively
from the repository root:

```sh
MEDAKA_ROOT="$PWD" ./medaka test tls/test/wire_test.mdk
```

The live test `tls/test/loopback_test.mdk` needs `openssl` on the path.
Regenerating `tls/test/recorded/record_vectors.json` needs `python3` with
`cryptography`. This README writes no test count and no run time; `medaka test`
prints the count of a file.

## The modules

| Path | Holds |
|---|---|
| `tls/lib/alert.mdk` | the alert level and description enumerations and their codes (RFC 8446 § 6, Appendix B.2) |
| `tls/lib/codec_error.mdk` | `CodecError`, the one error type of the codec, with `alertOf` and `errorOffset` |
| `tls/lib/wire.mdk` | the presentation language of RFC 8446 § 3: windows, numbers, vectors and their writers |
| `tls/lib/record.mdk` | record framing (§ 5.1) and the alert and change_cipher_spec payloads |
| `tls/lib/handshake.mdk` | the handshake header and reassembly of messages from fragments (§ 4, § 5.1) |
| `tls/lib/extensions.mdk` | the extension block (§ 4.2) and the typed bodies of the extensions a client sends or reads |
| `tls/lib/messages.mdk` | the handshake messages as one sum type, read from a frame and written framed |
| `tls/lib/transcript.mdk` | the running transcript and its SHA-256, with HelloRetryRequest's synthetic `message_hash` (§ 4.4.1) |
| `tls/lib/key_schedule.mdk` | the labels, `HkdfLabel` and the derivation chain of § 7.1, as calls on `xcrypto`'s opaque exports |
| `tls/lib/record_protection.mdk` | one direction's `Protection` state: `protect`, `unprotect` and `updated` with ChaCha20-Poly1305 (§ 5.2 to 5.5, § 7.2) |
| `tls/testkit/{rfc8448,rfc8446,build,codec}.mdk` | the loader of RFC 8448's labelled blocks and records, the Appendix B token check, the builder of test bytes, the refusal helpers |
| `tls/testkit/schedule_trace.mdk` | the steps, messages and transcript points of RFC 8448 as the schedule and transcript tests read them |
| `tls/testkit/recorded.mdk` | the reader and checker of `tls/test/RECORDED.toml` |
| `tls/testkit/loopback.mdk` | the straight-line test client over a transport, its key-log grading and the codec of a recording |
| `tls/testkit/openssl_server.mdk` | starts `openssl s_server` for a test and stops it on every path |
| `tls/testkit/record_loopback.mdk` | the recorder: runs one live session and writes `tls/test/recorded/openssl_session.json` |
| `tls/testkit/gen/record_vectors.py` | the generator of `tls/test/recorded/record_vectors.json` |
| `tls/testkit/*_test.mdk`, `tls/test/*_test.mdk` | each module's tests; `codepoints_test.mdk` checks the code points of `lib/` against RFC 8446 Appendix B |
| `tls/test/VECTORS.toml`, `tls/test/vectors/` | the vendored RFC 8446 and RFC 8448, whole, and their ledger |
| `tls/test/RECORDED.toml`, `tls/test/recorded/` | the generated fixtures, and their ledger |

### The generated fixture class

`tls/test/recorded/` holds two files that a command made. `record_vectors.json`
is made by `tls/testkit/gen/record_vectors.py` from RFC 8448's `s hs traffic`
secret with Python `cryptography`'s ChaCha20-Poly1305 and HKDF-Expand (the
label is encoded by the script itself), reading no entropy. `openssl_session.json` is one session recorded from
`openssl s_server` by `tls/testkit/record_loopback.mdk`. Neither is in
`VECTORS.toml`, whose rows each name an upstream file. `RECORDED.toml` has one
row per file: `path`, `sha256`, `bytes`, `command`, `python`, `library`,
`entropy` and `varies`. `tls/testkit/recorded_test.mdk` holds every file to its
row and every row to a file.

## The import rule

`tls/lib` may import from `xcrypto` only the names on `fenceAllow` in
`tls/test/boundary_test.mdk`, each as a group import,
`import xcrypto.lib.<module>.{a, b}`. A name import, an alias, a wildcard and a
bare import are refused, and so is a module or a name not on the list, so a new
`xcrypto` export is out of reach until it is listed. The list holds no export
that returns a secret as `Bytes` (`expand`, `scalarMult`, `sharedSecret`,
`encrypt`, `block`), no audited bit, no `...Matches` verdict, no constructor of a
`Prk`, an `AeadKey` or a nonce from bytes (the X25519 key constructors are
listed), and none of `lib.{chacha20, poly1305, words,
field25519}`. The real-tree test reads the compiler's parse of every `tls/lib`
module and counts the imports it judged, so a fence over nothing is red.

`mac` is deliberately off the list. It returns the tag of a message as `Bytes`;
a verifier that compared that tag with `==` would leak by timing, because
`Bytes ==` stops at the first differing byte (`stdlib/bytes.mdk`, `eqGo`). A verifier uses `macVerify`, which is on the list.
No `tls/lib` module needs `mac` yet: what the client's Finished bytes are
exported as is an open design question for the engine.

The fence reads `tls/lib` only. The test kit is not fenced:
`tls/testkit/loopback.mdk` imports `mac` and `prkMatches`, which `tls/lib` may
not.

The checker of `xcrypto/testkit/boundary.mdk` also holds `tls/lib` to its pure
directory rules: it loads the stdlib, its own modules, `xcrypto/lib` and
`x509/lib`, never a test kit, and does not spell `xcrypto.vartime`. The rules
are in `xcrypto/README.md`, "What the checker is".

## Claims

One row per export group. The test is where it is checked: a file and words
from a test's title, which `--filter` takes. A row says its test passes over the
claim; the mutation controls that were run belong to the sprint reports, not to
this file. A claim with no row is not made.

| Group | Claim | Test |
|---|---|---|
| `lib/alert.mdk` | Every named description reads back from its code, every byte reads as a description and writes back as itself, and each name and code is a whole token of RFC 8446 Appendix B. | `alert_test.mdk`: "every named description reads back from its code", "every byte read as a description writes back as itself"; `codepoints_test.mdk`: "alert: each description is a whole token of Appendix B" |
| `lib/codec_error.mdk` | Each class of error names the alert RFC 8446 § 6 prescribes, and each error carries the offset of the field it refused. | `codec_error_test.mdk`: "alertOf maps each class to the alert", "errorOffset is each class's first payload" |
| `lib/wire.mdk` (readers) | Numbers read big-endian and refuse a window that ends inside them; a vector's length prefix is as wide as its ceiling needs; its length is checked against its bounds, its element size and its window, and a length past the input is refused before its bytes are copied; offsets are into the original input; `finish` refuses a byte left over; reading takes under 10 times as long at 4 times the size. | `wire_test.mdk`: "uint8, uint16, uint24 and uint32 read big-endian", "prefixWidth is the bytes that hold the ceiling", "a vector <0..32> takes a one-byte length", "refuses 2^24 - 1 on a four-byte input before copying", "a vector of uint16 elements takes whole elements", "a vector inside a vector inside a vector is truncated at its parent's window", "finish takes an empty window", "scaling: a 2^15-element uint16 vector is read in linear time" |
| `lib/wire.mdk` (writers, loops) | A writer refuses a value its field cannot hold and never wraps it; what a writer writes the readers read back; a step of `readEach` that consumes no byte is refused. | `wire_test.mdk`: "the number writers refuse a value their field cannot hold", "vectorBytes writes the prefix the ceiling fixes and refuses", "reading what vectorBytes wrote gives the contents back", "readEach reads one item per step" |
| `lib/record.mdk` | A record is read only when whole; its type and length are judged from the five header bytes (an unassigned type, a length over 2^14 for handshake, alert and change_cipher_spec or over 2^14 + 256 for application_data, a zero-length handshake or alert); `legacy_record_version` is read and kept, never judged; `recordBytes` writes what `nextRecord` reads and refuses what it would refuse; `fragments` cuts at 2^14; an alert payload is two bytes and a change_cipher_spec payload is `01`; the vendored plaintext records are written back byte for byte. | `record_test.mdk`: "no record is whole until its header and its fragment are all there", "an unassigned content type is refused as soon as", "the plaintext limit is 2^14", "the ciphertext limit is 2^14 + 256", "a zero-length handshake or alert record is refused", "legacy_record_version is read and kept, never judged", "what recordBytes writes, nextRecord reads back", "fragments cuts a payload into pieces of at most 2^14 bytes", "an alert payload of other than two bytes is refused", "a change_cipher_spec payload is exactly 01", "the plaintext records are written back byte for byte by recordBytes" |
| `lib/handshake.mdk` | A header whose type is not one of the ten of Appendix B.3 is refused when its four bytes are there; a message over its bound (2^16 bytes of body, 2^18 for a Certificate) is refused when its header is whole; a message is reassembled the same however its bytes were split; `isAligned` is true only when no byte is buffered; `frameBytes` refuses a body over the bound. | `handshake_test.mdk`: "a header whose type is not one of the ten", "the bound of each type is 2^16, and 2^18 for Certificate", "a message is whole when its last byte arrives, however the bytes were split", "isAligned is true only when no byte is buffered", "frameBytes writes a body of exactly maxMessage" |
| `lib/extensions.mdk` | A second extension of one type is refused at the second; an extension's data is read inside its block; the typed bodies (server_name, supported_groups, signature_algorithms, supported_versions in both forms, cookie, key_share in three forms) read, write and refuse as their tests' titles say. | `extensions_test.mdk`: "two extensions of one type are refused at the second", "an extension's data is read inside the block", "versionsOffered refuses the selected form 03 04", "a ClientHello key_share is read with its entries in order", "a cookie is read at its floor of one byte" |
| `lib/messages.mdk` | Every arm is written, read back as the same arm and written again to the same bytes; the vector bounds of Appendix B.3 hold with erratum 8423 (a ClientHello's extension block is at least 7 bytes); a ServerHello whose random is SHA-256 of "HelloRetryRequest" is the HelloRetryRequest arm; a Finished is exactly the hash length given; a KeyUpdate is 0 or 1; a frame whose header disagrees with its type or length is refused; every vendored message is read to the arm its header names and written back to its frame's bytes. | `messages_test.mdk`: "a message of every arm is written, read back as the same arm", "a ClientHello's extension block holds 7 bytes at least (erratum 8423)", "a ServerHello whose random is SHA-256(HelloRetryRequest)", "Finished is exactly the hash length", "KeyUpdate is one byte, 0 or 1", "a frame whose header disagrees with its type or its length is refused", "vendored: the messages are read, each to the arm its header names", "every message is rewritten by messageBytes" |
| code points of `lib/` | The content types, handshake types, extension types, groups, signature schemes, cipher suites and `request_update` values the library names are whole tokens or rows of RFC 8446 Appendix B. | `codepoints_test.mdk`: "record: each content type is a whole token", "handshake: each handshake type", "extensions: each extension type", "messages: each cipher suite is a row of the B.4 table" |
| vendored RFCs | RFC 8446 and RFC 8448 are vendored whole; each file is its `VECTORS.toml` row (SHA-256, bytes); a changed byte, an extra file and a missing file are found. | `vector_provenance_test.mdk`: "real tree: every vendored file is its ledger row, no findings", "control (a): one byte changed", "control (b): an extra file with no row", "control (c): a row with no file" |
| test kit | The loader reads every labelled block of RFC 8448 with as many bytes as it states, and each complete record's length field; the Appendix B check finds a name and a value as a whole token; the builder rebuilds the first ServerHello, the Certificates and the whole message blocks byte for byte. | `testkit/rfc8448_test.mdk`: "every labelled block holds as many bytes as it states"; `testkit/rfc8446_test.mdk`: "a name and a value are found as a whole token"; `testkit/build_test.mdk`: "the whole message blocks are rebuilt from their type and body, byte for byte" |
| `lib/transcript.mdk` | The hash is SHA-256 of the messages joined in the order added, and adding a message leaves the earlier transcript as it was. `retryTranscript` turns a transcript of exactly one framed ClientHello into `fe 00 00 20` and its hash, and refuses none, several, a non-ClientHello, and a message that is not a framed ClientHello. The 47 `hash` blocks of RFC 8448 are the transcript hash at the point their step names, section 5's through `retryTranscript`. | `transcript_test.mdk`: "the hash is SHA-256 of the messages joined", "adding a message leaves the earlier transcript", "retryTranscript: a transcript of exactly one ClientHello becomes fe 00 00 20", "a transcript of no message, of several", "a message that is no framed ClientHello is refused", "vendored: all 47 hash blocks" |
| `lib/key_schedule.mdk`: `hkdfLabel` | `hkdfLabel` is the `HkdfLabel` of RFC 8446 § 7.1: a two-byte length, the `tls13 ` prefix, a label up to 249 bytes, a context up to 255 and a length of 0 to 65535, each accepted at its edge and refused one past it. The 101 `info` blocks of RFC 8448 equal it. | `key_schedule_test.mdk`: "hkdfLabel: the encoding of RFC 8446 § 7.1 for the iv label", "hkdfLabel: the bounds of the label, the context and the length", "vendored: all 101 info blocks" |
| `lib/key_schedule.mdk`: the chain | Every `expanded` (59), `iv expanded` (21), `key expanded` at 16 bytes (21), `secret` (15) and `finished` (11) block of RFC 8448 is reproduced, and the chain from the private keys of sections 3, 6 and 7 (X25519, no PSK) reproduces every `secret` block, the server handshake write IV, both application write IVs and both Finished messages. The client handshake write IV and the resumption secret are graded block by block only. Section 4 (it starts from a PSK, which `key_schedule` does not take) and section 5 (it turns to P-256) are graded block by block, not as a chain. Secrets are compared by `prkMatches`, `ivMatches` and `macVerify`, never read out; only the Finished tag, which is public once sent, is read out and compared with `==` in the test. `handshakeSecret` refuses an all-zero shared secret. | `key_schedule_test.mdk`: "vendored: all 59 expanded blocks", "the 21 iv expanded blocks", "the 21 key expanded blocks", "the 15 secret blocks", "the 11 finished blocks", "the chain from the private keys of sections 3, 6 and 7", "handshakeSecret: a shared secret that is all zero is refused" |
| `lib/key_schedule.mdk`: traffic keys | `writeKey`, `writeIv`, `finishedKey` and `nextTrafficSecret` agree with `hkdf.expand` of their `hkdfLabel`; that is agreement with the library, not an oracle. RFC 8448 has no 32-byte key and no key update; those two are graded against Python through the record rows below. | `key_schedule_test.mdk`: "writeKey, writeIv, finishedKey and nextTrafficSecret: each agrees with hkdf.expand of its hkdfLabel (agreement, not an oracle)" |
| `lib/record_protection.mdk`: records | `protect` and `unprotect` agree byte for byte with Python `cryptography`'s ChaCha20-Poly1305 records at generations 0 to 3 (by `traffic upd`), sequence numbers 0, 1, 255, 256, 2^32 - 1, 2^32, 2^48 + 5 and 2^62 - 2, contents of 0, 1, 255 and 2^14 bytes, and paddings of 0, 1, 15 and the largest that fits. `updated` resets the sequence number. Each record takes the next sequence number, and `protect` then `unprotect` is the identity over lengths, paddings and types. | `record_protection_test.mdk`: "rows: the file holds generations 0 to 3", "rows: protect makes every generated record byte for byte", "rows: unprotect reads every generated record back", "rows: updated, after one record per generation, resets the sequence number", "sequence: each record takes the next number", "identity: protect then unprotect returns the type and content" |
| `lib/record_protection.mdk`: refusals | On receipt a tag that does not verify or a ciphertext under 17 bytes is bad_record_mac; an inner plaintext over 2^14 + 1 bytes is record_overflow; an all-zero inner plaintext, an inner type of change_cipher_spec or an unassigned one, a zero-length handshake or alert content, and an outer type other than application_data are unexpected_message. On sending, a content, type byte and padding over 2^14 + 1 bytes, a negative padding, an empty handshake or alert content, and a change_cipher_spec content are refused. A sequence number at `sequenceLimit` (2^62 - 1) is refused in both directions and the one below is made and read. | `record_protection_test.mdk`: "refuse (receive): a tag that does not verify", "a ciphertext under 17 bytes", "an inner plaintext over 2^14 + 1", "an inner plaintext of zeros only", "an inner type of change_cipher_spec or an unassigned one", "a zero-length handshake or alert content", "an outer type other than application_data", "refuse (send): content, type byte and padding over 2^14 + 1", "refuse (send): a negative padding", "refuse (send): a change_cipher_spec content", "limit: the sequence number at sequenceLimit is refused in both directions", "alerts: each refusal asks for the alert of RFC 8446 section 5" |
| `Protection` | A `Protection` has no `==`, `debug`, interpolation, `hash` or `deriving`, and its fields cannot be read, updated, matched or built from outside. An `impl` written in a consumer type-checks, and cannot read a field. | `record_protection_test.mdk`: "must-refuse: ==, debug, interpolation, hash and deriving of a Protection", "must-refuse control" |
| the fence | Every `xcrypto` import of `tls/lib` is a group of listed names, and the fence judged at least one; a name outside the list, a module outside it, an alias, a wildcard, a name import and a bare import are each refused; `mac` is refused and `macVerify` accepted. | `boundary_test.mdk`: "real tree: every xcrypto import of tls/lib is a group of listed names", "fence: a group import of listed names is accepted", "fence: the tag of mac, which returns Bytes, is refused" |
| the boundary checker | `tls/lib` holds exactly the modules `expectedLib` names and the checker finds nothing; a module that spells `xcrypto.vartime`, prints, or imports a dependency's or `x509`'s test kit is found, one that imports `xcrypto.lib.hkdf` or `x509.lib.algorithms` is not. | `boundary_test.mdk`: "real tree: tls/lib holds exactly the named modules", "module list: an unlisted module added to lib", "scratch: lib modules importing xcrypto.lib.hkdf and x509.lib.algorithms are clean", "scratch: a lib module spelling xcrypto.vartime, and one that prints", "scratch: a lib module importing a dependency's test kit is found" |
| generated fixtures | Each file of `tls/test/recorded/` is its `RECORDED.toml` row (sha256, bytes); each row names its command, versions, entropy source and what varies; a changed byte, a file with no row, a row with no file, a wrong size and a row without its entropy field are each found. | `testkit/recorded_test.mdk`: "real tree: every recorded file is its ledger row", "real tree: the row of record_vectors.json names its command", "real tree: the row of openssl_session.json names its recorder", "control (a)" to "control (e)" |
| live loopback | A client that offers `TLS_CHACHA20_POLY1305_SHA256`, X25519 and TLS 1.3 completes a handshake with `openssl s_server` over loopback, verifies the server Finished, sends data and gets OpenSSL's `-rev` replies, sends a KeyUpdate that asks for one and exchanges data under the new keys, and sends close_notify; the server reports the KeyUpdate and the close_notify. Every key-log secret OpenSSL wrote for the session, the `CLIENT_TRAFFIC_SECRET_N` and `SERVER_TRAFFIC_SECRET_N` lines included, equals the client's by `prkMatches`. | `loopback_test.mdk`: "live: handshake, data both ways, KeyUpdate, close_notify, and the key log" |
| replay | From the recorded session the client re-derives the bytes it sent, opens every server record, verifies the server Finished, delivers the recorded plaintext and matches the recorded key log, also when the server stream arrives in other chunk sizes. One flipped byte inside an encrypted server record is bad_record_mac; the server Finished with its last byte changed is refused; the client's X25519 key one bit off stops at the first encrypted record. Only a single `01` change_cipher_spec before the server Finished is dropped; any other is unexpected_message. | `recorded_test.mdk`: "replay: client bytes, delivered plaintext, whole server stream and key log are the recorded ones", "replay: a second run, in other chunk sizes", "control: one byte inside an encrypted server record is bad_record_mac", "control: the server Finished with its last byte changed", "control: the client's X25519 key one bit off", "ccs: before the Finished, a value other than 01", "ccs: after the server Finished, any change_cipher_spec" |

The constant-time audit and the type-level claims about `Prk`, `AeadKey`, `Iv` and
`MacKey` are in `xcrypto/README.md`, "Derivations".

## Not claimed

- **Constant time, for anything in `tls/`.** `tls/lib` holds no secret byte:
  every key, IV and traffic secret in it is an opaque `xcrypto` type, and what it
  branches on is plaintext and public lengths, the padding scan of
  `record_protection.mdk` included (it reads the inner plaintext after the tag
  verified, and the peer sees the padding length by the protocol's design). So
  there is nothing in it to time. The constant-time claims are `xcrypto/`'s, for
  the inputs its probes run.
- **Audit, or proof of security.** No one outside the project has audited it.
  Agreement with RFC 8448, with OpenSSL and with Python `cryptography` shows
  agreement with those, not that the code is safe.
- **That a `Protection` is used once.** A state value used twice seals two
  records under one nonce, and nothing in the type stops it; only the state that
  `protect` or `unprotect` returns may be used again. The obligation is the
  caller's: each direction's `Protection` must live in exactly one mutable cell.
- **A protected change_cipher_spec.** It is refused on receipt as
  unexpected_message and on send as a local refusal (`internal_error`); nothing
  here sends or reads one.
- **A local refusal as an alert to the peer.** `ProtectionError`'s local
  refusals (a sequence number at the limit, a negative or oversized send, a
  change_cipher_spec send) map to `internal_error`, which is for the caller, not
  the peer; an empty handshake or alert send maps to unexpected_message.
- **`protectionAt` refuses only a negative number.** `sequenceLimit` is
  2^62 - 1, the largest `Int`, so no larger start can be written; a state at the
  limit is refused by `protect` and `unprotect`.
- **Certificate validation in the loopback.** The test client parses the
  server's Certificate and CertificateVerify and checks nothing else about
  them, so it never establishes the server's identity. That is allowed in
  `testkit` only: `lib` has no switch for it and is fenced from `testkit`. The
  validation is `x509/`'s: `lib/chain.mdk` validates a server's path, and `tls/`
  does not call it yet.
- **More than one OpenSSL and one session.** Interoperation is shown against
  OpenSSL 3.5.7 and one recorded session, with ChaCha20-Poly1305 and X25519. The
  ChaCha20 records are also checked against Python `cryptography` 43.0.0.
- **Paths nothing tests.** A server-initiated KeyUpdate, a second KeyUpdate, a
  HelloRetryRequest in the loopback, the message the live test gives when
  `openssl` is missing, and the terminate and kill paths of `withServer`. A
  panic in a test body leaves `openssl s_server -naccept 1` waiting, with no
  timeout.
- **That no other module gives `Protection` an impl.** The must-refuse test
  holds it over a scratch copy of `record_protection.mdk`; an `impl` in another
  `tls/lib` module is not caught by a tree-wide check.
- **`deriveSecret` on a label or context outside `hkdfLabel`'s bounds.** It
  panics; only `hkdfLabel` refuses.
- **That the generator or the recorder runs.** No test runs
  `record_vectors.py` or the entry of `record_loopback.mdk` that writes
  `openssl_session.json` (the live test calls its `session` function); the
  ledger holds the files, not how they were made.
- **The size of the fixtures.** `tls/test/recorded/record_vectors.json` is 4303245 bytes
  (its `RECORDED.toml` row), each test of `record_protection_test.mdk` that uses
  `withVectors` parses it, and the ledger test hashes it.
- **That a test is turned red by a change to the code.** A row says its test
  passes; the controls that were run are in the sprint reports.
- **The state machine and the rules that compare a message with what was
  offered.** The codec judges syntax and the rules one message alone carries.
  Version negotiation, the selected suite and group, the echo of the session id,
  which extension may appear in which message, a second HelloRetryRequest,
  alert timing and the length of a key share for its group are not judged. PSK,
  0-RTT and post-handshake authentication have no typed reader.
- **Certificate contents and host names.** `cert_data` is opaque bytes, and a
  server_name's host name is kept as bytes and not validated.
- **The codec's size bounds.** A body over 2^16 bytes (2^18 for a Certificate)
  is refused by reader and writer; they are this codec's policy, not the RFC's,
  so a legal message over them is refused.
- **The interpreter.** The tests are run natively; no claim is made about how
  the interpreter runs them.
