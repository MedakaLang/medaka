# tls/

The wire codec, the transcript hash, the key schedule and the
ChaCha20-Poly1305 record protection of a TLS 1.3 client written in Medaka; the
ClientHello it sends, the rules a server's handshake messages are judged by,
the engine, the client itself, a pure state machine, and two drivers that run
the engine over a socket, one blocking and one non-blocking. A test kit drives
the engine against a scripted peer, recorded sessions and `openssl s_server`,
and the drivers against `openssl s_server`, the verdicts of `openssl s_client`
and two Python peers. It is a separate project, outside the stdlib. The
design, and the reasons for each decision, are in
[docs/design/TLS-DESIGN.md](../docs/design/TLS-DESIGN.md); the sibling projects
are [xcrypto/](../xcrypto/README.md) (the primitives, and the opaque key types
this project uses) and [x509/](../x509/README.md) (the certificate reader, signature verification, path validation and the trust store).

**Status.** Built: the client engine, from the ClientHello through `Established`
and application data, KeyUpdate in both directions and close; the two drivers
over `net` and `net_async`, which give every ending as a `TlsError`; the use of
x509's `TrustStore`; and an example, `examples/get.mdk`, with its pinned
manifest. It offers one cipher suite, `TLS_CHACHA20_POLY1305_SHA256`, one group,
X25519, and TLS 1.3 alone. A manual survey of real hosts is in `survey/`; no
test dials one. Not built: AES-GCM suites, a P-256 key share, session resumption and 0-RTT, ALPN,
client certificates beyond the empty one, revocation, a TLS server and other
versions.

`tls/` has no CI gate: nothing runs these tests unless you do. Run one natively
from the repository root:

```sh
MEDAKA_ROOT="$PWD" ./medaka test tls/test/wire_test.mdk
```

The live tests `tls/test/loopback_test.mdk`, `engine_live_test.mdk`,
`client_live_test.mdk`, `client_async_live_test.mdk` and `interop_test.mdk` need
`openssl` on the path; `client_async_live_test.mdk` also needs `python3`, and
`hostile_socket_test.mdk` needs `python3` and no `openssl`. `manifest_test.mdk` runs `medaka` and builds a copy of the
example. All of them open a socket or start a process and run natively only.
`tls/test/hostile_peer_test.mdk` takes minutes. The rows titled `domain:` of
`client_hello_test.mdk`, `handshake_rules_test.mdk`, `alert_classes_test.mdk` and
`drive_test.mdk` read no file and run under both engines:

```sh
MEDAKA_ROOT="$PWD" ./medaka test --engines eval,native --filter "domain:" tls/test/alert_classes_test.mdk
```

Regenerating `tls/test/recorded/record_vectors.json` needs `python3` with
`cryptography`; regenerating `openssl_client_alerts.json` needs both that and
`openssl`; the recorders of the session files need `openssl` (the
generated fixture class, below). This README writes no test count and no run
time; `medaka test` prints the count of a file.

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
| `tls/lib/key_schedule.mdk` | the labels, `HkdfLabel` and the derivation chain of § 7.1, as calls on `xcrypto`'s opaque exports, and the Finished: `VerifyData`, `clientFinished`, `verifyDataBytes`, `finishedMatches` |
| `tls/lib/record_protection.mdk` | one direction's `Protection` state: `protect`, `unprotect` and `updated` with ChaCha20-Poly1305 (§ 5.2 to 5.5, § 7.2) |
| `tls/lib/client_hello.mdk` | what the client offers (`offeredSuites`, `offeredGroups`, `offeredSchemes`, `offeredVersions`), `HandshakeEntropy`, and the framed ClientHello (§ 4.1.2) |
| `tls/lib/handshake_rules.mdk` | the rules RFC 8446 sets on each server message given what was offered, `Reason` (one constructor per class of refusal) with its `Display`, and `alertFor` and `certificateAlert`, the alert of each |
| `tls/lib/engine.mdk` | the client as a pure state machine: `start`, `step`, `Config`, `EngineLimits`, `Input`, `Output` (design § 4.1), and the `Display` of `Ending` |
| `tls/lib/drive.mdk` | what a driver does with the engine's outputs, shared by both drivers and the test kit: `TlsError` with its `Display`, `ConnectOptions` and `defaultConnectOptions`, `endingError`, the loop `driveUntil`, and the session's standing (`Phase`, `held`) |
| `tls/shell/client.mdk` | the blocking driver over `net`: `Session`, `connect`, `connectWith`, `send`, `recv`, `close`, `negotiated`, `withSession` |
| `tls/shell/client_async.mdk` | the non-blocking driver over `net_async`: `AsyncSession` and the same operations but `withSession`, as `Async` values |
| `tls/examples/get.mdk`, `tls/examples/get.manifest.toml` | an example that GETs `https://example.com/` through `systemRoots` and `withSession` and prints the status line, and the manifest `medaka manifest` prints for it |
| `tls/testkit/{rfc8448,rfc8446,build,codec}.mdk` | the loader of RFC 8448's labelled blocks and records, the Appendix B token check, the builder of test bytes, the refusal helpers |
| `tls/testkit/schedule_trace.mdk` | the steps, messages and transcript points of RFC 8448 as the schedule and transcript tests read them |
| `tls/testkit/recorded.mdk` | the reader and checker of `tls/test/RECORDED.toml` |
| `tls/testkit/loopback.mdk` | the straight-line test client over a transport, its key-log grading and the codec of a recording |
| `tls/testkit/authority.mdk` | the test certificate authority for `openssl s_server`: a root, an intermediate and a leaf for `localhost`, made with the `openssl` tool, and a maker for each chain a client must judge (`CertCase`, `allCases`) |
| `tls/testkit/openssl_server.mdk` | starts `openssl s_server` for a test, with the chain of `authority.mdk` and the options a `ServerSetup` names, and stops it when the body returns, whatever it returns (not after a panic: "Not claimed"); `Launch` and `withLaunch`, the bracket that starts and stops a program that prints its `ACCEPT host:port` line (`openssl s_server`, `python3`); `verifyingClient`, the run of `openssl s_client` and `fatalAlertsRead`, the alerts a server's `-msg` log shows |
| `tls/testkit/live.mdk` | what the live tests of the two drivers share: the store of a server's anchor, the helpers of a line-echoing server, the shape of a handshake, a session after a fatal alert, distinct client randoms and the deadline judgement |
| `tls/testkit/tls_peer.mdk`, `tls/testkit/tls_peer.py` | a Python TLS peer that writes the bytes and the timing a test chooses (modes in the docstring of the script), started through the bracket |
| `tls/testkit/slow_peer.py` | a Python peer that speaks no TLS: `silent`, `drip`, `vanish` and `fragments`, for the bounds of both drivers |
| `x509/testkit/fixtures.mdk` | the vendored bundle's path and DER certificates, which the tests of the trust store and `hostile_socket_test.mdk` read |
| `tls/testkit/engine_run.mdk` | drives an engine over a transport, live or replayed: `runEngine`, `runOver`, `replayTransport` |
| `tls/testkit/engine_session.mdk`, `tls/testkit/engine_fixture.mdk` | the values an engine starts from, read out of a recording with no file or process behind them; the session of the loopback fixture, which reads its file |
| `tls/testkit/scripted_peer.mdk` | a recorded session's server stream as messages per key epoch, mutated at the message level and sealed again |
| `tls/testkit/refusal.mdk` | the engine driven over the inputs a test gives it, the plaintext hellos of a hostile server, and `refusal`, the combinator the refusal rows of `alert_classes_test.mdk` and `hostile_peer_test.mdk` run |
| `tls/testkit/record_loopback.mdk` | the recorder of the straight-line client: runs one live session and writes `tls/test/recorded/openssl_session.json` |
| `tls/testkit/record_engine.mdk` | the live sessions of the engine against `openssl s_server`, their grading, and the recorder that writes `tls/test/recorded/engine_sessions.json` |
| `tls/testkit/gen/record_vectors.py` | the generator of `tls/test/recorded/record_vectors.json` |
| `tls/testkit/gen/openssl_client_alerts.py` | the generator of `tls/test/recorded/openssl_client_alerts.json` |
| `tls/testkit/*_test.mdk`, `tls/test/*_test.mdk` | each module's tests; `codepoints_test.mdk` checks the code points of `lib/` against RFC 8446 Appendix B |
| `tls/test/VECTORS.toml`, `tls/test/vectors/` | the vendored RFC 8446 and RFC 8448, whole, and their ledger |
| `tls/test/RECORDED.toml`, `tls/test/recorded/` | the generated fixtures, and their ledger |

### The generated fixture class

`tls/test/recorded/` holds the files that a command made. `record_vectors.json`
is made by `tls/testkit/gen/record_vectors.py` from RFC 8448's `s hs traffic`
secret with Python `cryptography`'s ChaCha20-Poly1305 and HKDF-Expand (the
label is encoded by the script itself), reading no entropy.
`openssl_session.json` is one session of the straight-line client, recorded
from `openssl s_server` by `tls/testkit/record_loopback.mdk`.
`engine_sessions.json` holds the sessions of the engine against `openssl
s_server` that complete, recorded by `tls/testkit/record_engine.mdk`. A
recorded session holds the host, the time, the DER of the anchor (the root of
the test authority, made anew for each recording; no key of it is committed), the
entropy, every byte each side sent, the server's key log and the plaintext
delivered, so a test replays it offline. `openssl_client_alerts.json` is made
by `tls/testkit/gen/openssl_client_alerts.py`: for each deviation of a
ServerHello or a HelloRetryRequest it records the verdict of `openssl
s_client`: an alert, a wait, a close or a second ClientHello. None is in `VECTORS.toml`, whose rows each name an upstream
file. `RECORDED.toml` has one row per file: `path`, `sha256`, `bytes`,
`command`, `python`, `library`, `entropy` and `varies`.
`tls/testkit/recorded_test.mdk` holds every file to its row and every row to a
file.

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

`mac` is on the list for one module, `lib/key_schedule.mdk` (`importerAllow`, in
`tls/test/boundary_test.mdk`), and is refused from every other `tls/lib`
module. It returns the tag of a message as `Bytes`;
a verifier that compared that tag with `==` would leak by timing, because
`Bytes ==` stops at the first differing byte (`stdlib/bytes.mdk`, `eqGo`). A verifier uses `macVerify`, which is on the list.
`key_schedule.mdk` uses `mac` to make the client's Finished and returns it as
`VerifyData`, an abstract type that module writes no impl for ("Not claimed"):
`verifyDataBytes` gives the bytes to send, and `finishedMatches` checks a
received Finished with `macVerify`.

Only `lib/client_hello.mdk` may import `handshakeEntropy`, the one function that
makes a `HandshakeEntropy` from bytes. Any other `tls/lib` module imports
`lib.client_hello` as a group that does not name it; a wildcard, an alias, a
bare import and a name import of the module are refused.

The fence of the `xcrypto` imports and of `mac` reads `tls/lib` only. The test kit
is not fenced: `tls/testkit/loopback.mdk` imports `mac` and `prkMatches`, which
`tls/lib` may not. The entropy fence reads `tls/shell` too: there only the two
`shell/client.mdk` imports `handshakeEntropy` (the non-blocking driver takes its
entropy from that module's `freshEntropy` and is held to the fence), and no module of `tls/shell` names a seeded
generator of `stdlib/runtime.mdk` or an `Arbitrary` method of `core`, so a
connection's entropy is `osEntropyBytes`.

The checker of `xcrypto/testkit/boundary.mdk` also holds `tls/lib` to its pure
directory rules: it loads the stdlib, its own modules, `xcrypto/lib` and
`x509/lib`, never a test kit, and does not spell `xcrypto.vartime`. It holds
`tls/shell` to the labels `Net`, `Rand` and `Clock`: a shell module that prints
is found. The rules are in `xcrypto/README.md`, "What the checker is".

## The engine

`lib/engine.mdk` is the client: a pure state machine. It owns no socket and
reads no clock, entropy or file. The caller draws the entropy, reads the clock,
moves the bytes, and keeps exactly one live `Engine` (see "Not claimed"); the
drivers below do.

```
start : Config -> HandshakeEntropy -> DateTime -> ServerIdentity -> (Engine, List Output)
step  : Engine -> Input -> (Engine, List Output)
```

`start` returns the engine and the ClientHello as a `Transmit`. The `DateTime`
is the instant every certificate is judged at. The `ServerIdentity` of
`x509.lib.names` is the one name the engine has: it is the ClientHello's
server_name (an IP identity sends none, RFC 6066 § 3) and the name the server's
certificate is judged for. A `Config` holds the anchors, x509's `Limits` for
the path search and an `EngineLimits`; `configFor anchors` takes x509's
`defaultLimits` and `defaultEngineLimits`.

`step` takes one `Input` and returns the next engine with its `Output`s in
order:

| Input | Meaning |
|---|---|
| `Received bytes` | bytes from the peer, split anywhere; the engine acts on whole records only |
| `Send bytes` | application data to send |
| `UpdateKeys` | send a KeyUpdate that asks the server to update too, then turn the write keys |
| `Close` | close the connection |

| Output | Meaning |
|---|---|
| `Transmit bytes` | one record to send |
| `Deliver bytes` | the data of an application record that holds data |
| `Established negotiated` | the handshake is done: the suite, the group, the scheme of the CertificateVerify, the validated path, whether the server retried, whether it asked for a certificate |
| `PeerClosed` | the peer's close_notify: the engine reads nothing more |
| `Unsent input` | a `Send` or an `UpdateKeys` that came after our close_notify: nothing of it was sent and the engine is as it was |
| `Closed ending` | the connection is over: `Shutdown`, `Canceled`, `AlertSent description reason` or `AlertReceived alert` |

The states are one private sum, one constructor for each point of RFC 8446
Appendix A.1 where the client waits (for the ServerHello, the
EncryptedExtensions, a Certificate or a CertificateRequest, the Certificate
that follows a request, the CertificateVerify, the Finished), then connected,
write side closed, read side closed and ended. A message that no state's rule
takes lands on the arm that refuses it as unexpected_message.

**A refusal.** The engine transmits one fatal alert, protected under the
client's write keys of the moment (a plaintext record while no ServerHello has
been accepted, unless the alert cannot be sealed, a sequence number at its
limit, when only `Closed` is given), and then `Closed (AlertSent d reason)`. After that every input
gives `[Closed e]` and nothing is transmitted. After our own close_notify the
ending is the same but no alert is transmitted (RFC 8446 § 6.1).

**An alert received** before `Established`, of any kind, gives `Closed
(AlertReceived a)` and transmits nothing. After `Established`, a close_notify gives
`PeerClosed` and every later byte is ignored; a user_canceled is dropped; any
other alert ends the connection as above.

**Before `Established`** `Send` and `UpdateKeys` are held and done, in order,
after the client Finished. `Close` sends user_canceled and then close_notify and
ends `Closed Canceled`. A change_cipher_spec of the single byte `01` is dropped
before the ServerHello and after it (the recorded flight holds one), at most
`maxDroppedCcs` in all, and the engine sends none.

**After `Established`**

- A server KeyUpdate turns the read keys to the next generation, and a record
  under the old generation is bad_record_mac. One that asks for an update is
  answered by one KeyUpdate that asks for none, under the write keys the engine
  has, which then turn (after our own close_notify none is sent); the requests
  among the records of one `Received` are answered once. A KeyUpdate must end its record (§ 5.1), and a value other than
  0 or 1 is illegal_parameter.
- A NewSessionTicket is read and dropped. Any other handshake message, a
  CertificateRequest included (post_handshake_auth is not offered, § 4.6.2), is
  unexpected_message.
- `Close` sends close_notify and closes the write side. A later `Send` or
  `UpdateKeys` gives `Unsent`, a later `Close` gives no output, and the read side
  still delivers. The peer's close_notify closes the read side, and the
  connection is `Closed Shutdown` once both sides are closed, in either order.

**What a server's messages are judged by** is `lib/handshake_rules.mdk`, one
function for each message, against the offer read back from the ClientHello
that was sent.

- *ServerHello* (`serverHelloRule`). No supported_versions is protocol_version
  whatever else the hello holds, unless its extension block cannot be read. A
  legacy_version of 0x0300 is protocol_version; another value is ignored. The
  selected version, the suite, the session id echo and the group must be what
  was offered, and the key share must be one X25519 accepts. An extension must be
  one that was offered and that § 4.2 lets the message hold; a key_share is
  required. A hello that holds supported_versions and whose random ends in a
  downgrade sentinel is accepted: this
  client offers TLS 1.3 alone.
- *HelloRetryRequest* (`retryRule`). It must hold supported_versions and have a
  legacy_version of 0x0303, and its suite must be one that was offered. It
  must carry a cookie and no key_share: the one group offered was already
  shared, so a retry that changes nothing is refused. The second ClientHello is
  the first with the cookie extension added, in a record of version 0x0303, and
  the transcript begins with the synthetic `message_hash`. A second
  HelloRetryRequest is unexpected_message, and a ServerHello after one must hold
  the suite the retry selected.
- *Key changes.* A ServerHello and a HelloRetryRequest must end their record
  (§ 5.1).
- *EncryptedExtensions.* Only an extension that was offered and that the message
  may hold.
- *CertificateRequest.* An empty context and a signature_algorithms extension.
- *Certificate.* An empty context; at least one and at most `maxCertificates`
  certificates (counted before any is read); every entry one x509 reads. The
  first is the leaf and the rest are the presented intermediates of a path that
  x509's `verifyServerPath` accepts, for the anchors, the time and the identity
  the engine was given.
- *CertificateVerify.* A scheme that was offered, other than RSASSA-PKCS1-v1_5,
  which RFC 8446 § 4.4.3 keeps for certificates; a scheme that fits the leaf's
  key; and a signature that verifies over `signedContent`, the 64 spaces, the
  context string, a zero byte and the transcript hash (§ 4.4.3).
- *Finished.* `finishedMatches` over the transcript hash through the
  CertificateVerify. The client's Finished is over the hash through the server
  Finished, or through the client's empty Certificate when a CertificateRequest
  asked for one.

**The alert table.** Every refusal is a `Reason` of `lib/handshake_rules.mdk`,
and `alertFor` names its alert; a `PathRefusal` of x509 goes through
`certificateAlert`. Neither has a `_` arm (`protectionAlert` ends in one that names internal_error). `alertOf` of `lib/codec_error.mdk` and
`protectionAlert` of `lib/record_protection.mdk` name the alerts of the codec's
and the protection's refusals. A row is a class; "Not claimed" lists the classes
no engine test names an input for.

| Class | Alert | Reason |
|---|---|---|
| a syntax error: a field cut short, a length out of range, a partial element, trailing bytes, an empty record, a message over its bound | decode_error | `CodecRefused` |
| a forbidden value (a compression method other than 0, a KeyUpdate value other than 0 or 1) or a duplicate extension | illegal_parameter | `CodecRefused` |
| an unassigned record type, a change_cipher_spec payload other than `01`, an unassigned handshake type | unexpected_message | `CodecRefused` |
| a record or an inner plaintext over its limit | record_overflow | `CodecRefused`, `RecordRefused` |
| a tag that does not verify, a ciphertext too short to hold one | bad_record_mac | `RecordRefused` |
| an all-zero inner plaintext, an inner type that is change_cipher_spec or unassigned, an empty handshake or alert content, an outer type other than application_data | unexpected_message | `RecordRefused` |
| a failure that is the engine's own (an unencodable value, a sequence number at its limit) | internal_error | `CodecRefused`, `RecordRefused` |
| a message, a record type or a change_cipher_spec the state does not allow; a key change not aligned with a record end; a handshake message interleaved with another record type; a second HelloRetryRequest; any post-handshake message but a ticket and a KeyUpdate | unexpected_message | `OutOfState` |
| more change_cipher_spec records than `maxDroppedCcs`, or more post-handshake records than `maxPostHandshakeRun` | unexpected_message | `OverBound` |
| a ServerHello without supported_versions; a legacy_version of 0x0300 in a ServerHello or a HelloRetryRequest | protocol_version | `VersionMissing`, `LegacyVersionObsolete` |
| a HelloRetryRequest whose legacy_version is neither 0x0303 nor 0x0300 | illegal_parameter | `RetryLegacyVersion` |
| a version, suite, group or session id echo that was not offered; a key share of the wrong length or all zero; a retry that changes nothing, shares a group already shared or names one not offered; another suite after a retry; a CertificateVerify scheme not offered or offered for certificates only | illegal_parameter | `OfferMismatch` |
| an offered extension in a message that may not hold it | illegal_parameter | `ExtensionMisplaced` |
| an extension that was not offered, in a ServerHello, a HelloRetryRequest, an EncryptedExtensions or a certificate entry | unsupported_extension | `ExtensionNotOffered` |
| a key_share missing from a ServerHello, supported_versions from a HelloRetryRequest, signature_algorithms from a CertificateRequest | missing_extension | `ExtensionMissing` |
| a certificate_request_context that is not empty, in a CertificateRequest or a Certificate | illegal_parameter | `ContextNotEmpty` |
| an empty certificate_list; a certificate x509 cannot read | decode_error | `CertificateListEmpty`, `CertificateUnreadable` |
| more certificates than `maxCertificates` | bad_certificate | `TooManyCertificates` |
| a path x509 refuses: a validity, no issuer, an algorithm, key or usage the policy refuses, the rest | certificate_expired, unknown_ca, unsupported_certificate, bad_certificate | `PathRefused`, by `certificateAlert` |
| a CertificateVerify scheme that does not fit the leaf's key | illegal_parameter | `SignatureRefused` |
| a CertificateVerify signature that does not verify | decrypt_error | `SignatureRefused` |
| a key the policy refuses, in the leaf | unsupported_certificate | `SignatureRefused` |
| a Finished that does not match | decrypt_error | `FinishedRefused` |
| an alert received | none sent: `Closed (AlertReceived a)` | |

**Limits.** The fields of `EngineLimits` are bounds, and `defaultEngineLimits` holds
their values. `maxCertificates` bounds the certificates of the server's list.
`maxDroppedCcs` bounds the change_cipher_spec records dropped in all.
`maxPostHandshakeRun` bounds the post-handshake records counted since the last
application record that holds data: NewSessionTickets, KeyUpdates and
user_canceled alerts. An empty application record neither counts nor ends the
run. A bound below zero reads as zero. The path search is bounded by x509's
`Limits`; the codec bounds a record (2^14 bytes of plaintext, 2^14 + 256 of
ciphertext) and a handshake message (2^16 bytes of body, 2^18 for a Certificate).

**Cost.** The engine keeps the bytes it receives as chunks and joins them when
they complete a record's header and again when they complete the record, and it
keeps what it joined. A record that arrives one byte per `Received` costs time
linear in its size, and an input that completes nothing joins nothing. A
Certificate of the largest size in records of one byte and an extension list near
the largest are read in linear time. The rows are in `hostile_peer_test.mdk`,
"cost:"; `expectLinear` of `x509/testkit/shared.mdk` holds that 4 times the
input costs under 10 times the time.

## The drivers

`shell/client.mdk` runs the engine over `net`, blocking; `shell/client_async.mdk`
runs it over `net_async`, as `Async` values for a program under `runAsync`
(import it qualified, as `net_async` is). Each makes a session at a host's
authority, `Session h` and `AsyncSession h`, both abstract, and exports
`connect`, `connectWith`, `send`, `recv`, `close` and `negotiated`; only the
blocking one has `withSession`. What both do with the engine's outputs is in
`lib/drive.mdk`, so the engine's outputs are handled alike; the timeouts, the dial
and the sharing of a session differ and are named below.

```
connect     : (host : String) -> Int -> TrustStore -> <Net host, Rand, Clock> Result TlsError (Session host)
connectWith : ConnectOptions -> (host : String) -> Int -> TrustStore -> <Net host, Rand, Clock> Result TlsError (Session host)
send        : Session h -> Bytes -> <Net h> Result TlsError Unit
recv        : Session h -> <Net h> Result TlsError (Option Bytes)
close       : Session h -> <Net h> Result TlsError Unit
withSession : (host : String) -> Int -> TrustStore -> (Session host -> <Net host | e> Result TlsError a) -> <Net host, Rand, Clock | e> Result TlsError a
```

The non-blocking `send`, `recv` and `close` have the same arguments and give
`Async <Clock, Net h | e> (Result TlsError ...)`; its `connect` and
`connectWith` give `Async <Clock, Net host, Rand | e> (Result TlsError
(AsyncSession host))`. A block of that module is `defer`, not `do`.

- **The host is dialled and judged.** One `host` argument is the name dialled
  and, as `serverIdentity host`, the name the server's certificate is judged
  for, and it is the authority `Session` is indexed by, so a program bounded to
  one host cannot open a session to another (the refused programs below). The
  blocking driver is held to the name dialled by a row that dials `127.0.0.1`
  against a leaf that does not name it.
- **Entropy and the clock are `connect`'s.** `connect` draws the bytes
  `handshakeEntropy` takes from `osEntropyBytes`, fresh for each connection, and
  reads the clock once the TCP connection is open, for the instant certificates
  are judged at. After the handshake the blocking driver reads no clock and
  draws no entropy: its `send`, `recv` and `close` name `Net h` alone. The
  non-blocking driver's name `Clock` beside `Net h`, which a parked task needs
  to wait with a timeout.
- **One engine, one cell.** A session keeps its engine in one `Ref`. A step
  reads the cell and writes the engine `step` returned back before any IO its
  outputs ask for, so no engine value is stepped twice and none is held across
  a call to the transport or an await; the server opens every record a run of
  sends seals.
- **The trust store is x509's.** `connect` takes a `TrustStore` (`rootsFromPem`,
  `systemRoots` or `rootsFromFile`, `x509/README.md`), and the engine's anchors
  are its `storeAnchors`.
- **Endings.** `recv` is `None` once the peer's close_notify is read; a TCP end
  without one is `PeerVanished`. `close` sends close_notify and closes the
  socket without waiting for the peer's. A `send` or `recv` after `close` is
  `SessionClosed`. A failure ends the session: a later operation returns it
  with no step and no IO, except `OperationTimedOut`. Data the engine
  delivered before a failure in the same read is given first, and the failure on
  the next call. `withSession` closes the session after its body, whatever the
  body returns, and gives the body's error before the close's.

### `TlsError`

| Constructor | When |
|---|---|
| `TransportFailed message` | the host's transport failed: the dial, a send or a receive, with the host's message |
| `DeadlinePassed duration` | the handshake did not complete within its deadline, judged by the clock; a handshake wait that expires at `operationTimeout` before the deadline is `TransportFailed` with the host's text instead |
| `OperationTimedOut duration` | a receive after the handshake waited its whole timeout (non-blocking driver only); it lost nothing and does not end the session |
| `WriteTimedOut duration` | a write after the handshake waited its whole timeout (non-blocking driver only); part of a record may be on the wire, so the session ends |
| `OverBudget bytes` | the peer sent at least that many bytes without completing the handshake or a record of data |
| `PeerVanished` | the peer ended TCP without close_notify |
| `PeerAlert alert` | the peer ended the connection with an alert: any but close_notify and, after the handshake, user_canceled, of any level |
| `LocalRefusal alert reason fate` | this client refused the server for `reason` and sent `alert`, or could not (`AlertTransmitted`, `AlertWithheld`) |
| `CertificateRefused alert refusal` | this client refused the server's certificate path (x509's `PathRefusal`) |
| `SessionClosed` | the session is closed |
| `NotAnIdentity refusal` | the host is not a name a certificate can be checked against |
| `BadOptions refusal` | a field of `ConnectOptions` that no connection can use |

`Display` of `TlsError` names the value at fault and, but for `TransportFailed`,
which gives the host's message alone, what to do. A refused
certificate names the remedy of its refusal's class: the host name for a name
refusal, the trust store for a missing issuer, the certificate's dates or this
machine's clock for a validity, and the server's chain for the rest. The text of
a fault of the peer's ends with what to do. `Display` of `Reason` and of
`Ending` names the value or the clause of RFC 8446. No text holds the bytes of a
key, and no payload does.

### Options and bounds

`connect` takes `defaultConnectOptions`; `connectWith` takes a `ConnectOptions`
and refuses a field no connection can use as `BadOptions`, before it dials: a
`readChunk` or `readBudget` below one, and an `operationTimeout` that is not
positive (zero would mean no bound at the socket).

| Field | Bounds |
|---|---|
| `handshakeDeadline` | the handshake. Each receive and each send of it is the lesser of `operationTimeout` and what is left, never zero. A silent server is `DeadlinePassed` only when `operationTimeout` is not below `handshakeDeadline`; below it the first wait that expires is `TransportFailed`. The blocking driver's deadline starts when the TCP connection is open; the non-blocking driver's covers the dial, which waits the whole `handshakeDeadline` after the DNS lookup, not `operationTimeout` |
| `operationTimeout` | each socket wait after the handshake: a receive, and a write of one record |
| `readChunk` | the bytes one receive asks for |
| `readBudget` | the bytes the handshake may read in all, and the bytes each `recv` reads before a record of data completes: it is compared before each receive, so a call reads less than `readBudget` plus one `readChunk` |
| `pathBounds` | x509's `Limits` for the path search |
| `engineBounds` | the engine's `EngineLimits` |

The values are those of `defaultConnectOptions`, `defaultLimits` and
`defaultEngineLimits`. A call after the handshake is bounded per operation, not
in total (see "Not claimed").

### A session shared by tasks (non-blocking driver)

Every await yields, so a step and the writes of its records are not one unit.
A session keeps an outbox. A step puts the records it seals there inside the
`liftIO` that runs it, so the outbox holds records in the order they were sealed,
and one task at a time drains it, writing from the front. Records reach the wire
in seal order whichever task writes them; a `send` or `close` waits until its
own records are written. A receive step that seals a record (a KeyUpdate answer,
an alert) never waits for another task's write: it drains only when no task
does. So two tasks may send at once, a sender and a receiver may share a session
when the peer asks for a KeyUpdate, and a sender and a receiver complete a
streaming duplex.

A receive waits for the read turn before it reads, so two receivers feed the
engine the bytes in the order the socket gave them, each byte delivered once. A
receive step that refuses waits, outside the turn, until its alert is written,
and then closes the socket. A write that fails ends the session: the failure
sticks, the outbox is emptied, and a task waiting for its records, a `close`
included, wakes to the failure. What a receiver may see when another task fails
the session is in "Not claimed".

### The interoperation rows

`interop_test.mdk` serves each chain of `allCases` from `openssl s_server` to
two clients, `connect "localhost"` trusting the case's anchor and `openssl
s_client -verify_return_error -verify_hostname localhost` trusting the same,
and compares the alert the server reads from each. A row either holds the two
equal or names the rule this client follows where they differ, and fails if
OpenSSL ever gives this client's alert.

| Chain | This client | `s_client` |
|---|---|---|
| the good chain | accepted | accepted |
| an expired leaf | certificate_expired | certificate_expired |
| a leaf for another name | bad_certificate | bad_certificate |
| a root the client does not trust | unknown_ca | unknown_ca |
| a leaf for client authentication only | unsupported_certificate | unsupported_certificate |
| a self-signed leaf | bad_certificate (`CaAsLeaf`: `openssl req -x509` writes CA:TRUE) | unknown_ca |
| a leaf with a bad signature | bad_certificate | decrypt_error |
| a chain longer than the intermediate limit | bad_certificate (past `defaultLimits`) | accepted |
| an intermediate constrained to another name | bad_certificate | certificate_unknown |
| a leaf that is not yet valid | certificate_expired | bad_certificate |
| a CA below an intermediate of path length zero | bad_certificate | unknown_ca |
| an anchor that is not a CA | bad_certificate | unknown_ca |
| a server certificate that is the anchor | unknown_ca | accepted |

Some departures are prose only, with no row: a leaf signed with SHA-1 (this
client refuses it as `unsupported_certificate`, `s_client` sends
bad_certificate), which `s_server` serves only at a lowered security level the
rows do not set; and a partial wildcard `s*.test.localhost` (this client
refuses it, `s_client` accepts it), which needs a dialled name of three labels
where each row's effect row names `localhost`. No committed file reproduces
either verdict of `s_client`, so neither is held. Each departure follows x509's
documented profile (`x509/README.md`), not a defect.

### The example and its manifest

`examples/get.mdk` GETs `https://example.com/` with the machine's roots and
prints the status line of the answer; a refused store and a failed connection
each print their reason to standard error and end with status 1 (a run holds
those two), and an answer with no status line does too, by the source of
`get.mdk`. `medaka manifest tls/examples/get.mdk` prints the checked-in
`tls/examples/get.manifest.toml`, byte for byte: `Clock`, `FileRead` (the six
literal paths of `systemRoots`), `Net = "example.com"`, `Rand`, `Stderr`,
`Stdout` and `Trust = ["system"]`. The programs design § 2.2 refuses are refused
with the diagnostic of their class: a function bounded to one host that dials
another, a literal or a computed one, a function bounded to `Trust "system"`
that makes a store from a named file, and one bounded to a literal `FileRead`
that reads a computed path. Each is an inline source in a scratch project, so
no file of the tree fails to type-check.

### Hostile sockets

`hostile_socket_test.mdk` runs each peer of `testkit/slow_peer.py`
against both drivers, under a lowered deadline or byte budget:

| Peer | Both drivers end with |
|---|---|
| `silent`: accepts and says nothing | `DeadlinePassed`, within the deadline and a slack the test states |
| `drip`: a record header, then a byte of its body at a time | `DeadlinePassed`, within the same |
| `vanish`: closes after the ClientHello | `PeerVanished` or a transport error, never a session |
| `fragments`: a ServerHello header cut into one-byte records | `OverBudget` |

Each row also reads that the peer was stopped: its port refuses a connection
and the bracket reports its exit status.

### The live harness and the Python peers

The live rows start `openssl s_server` through `testkit/openssl_server.mdk`,
which serves the chain of `testkit/authority.mdk`, and stop it when the body
returns, whatever it returns (not after a panic: "Not claimed").
`testkit/tls_peer.py` is a TLS peer written in Python that decides which bytes
it writes and when (a record that fails its tag, a record in halves, a KeyUpdate
sealed by hand, a peer that reads nothing for a while); `testkit/slow_peer.py`
speaks no TLS. Both are started through the same bracket, need `python3`, and
exist only for native tests.

## How the engine is tested

- **A scripted peer** (`testkit/scripted_peer.mdk`) opens the server stream of a
  recorded session with the keys the client's recorded entropy derives, applies a
  mutation to its messages (drop, swap, replace, truncate, insert, split over
  records), derives the server handshake keys again when the ServerHello changed,
  recomputes the server Finished when a message it covers changed, and seals the
  stream again. It holds no key of the server's, so it cannot sign the
  CertificateVerify again: a mutation before it is refused at the mutated message
  or at that signature.
- **The refusal harness** (`testkit/refusal.mdk`) holds a refusal row to one
  alert and the ending, an alert that opens under the keys of its epoch and is the
  one `alertFor` names for the reason, and silence after it: a closed engine
  answers every later input with its ending alone. `alert_classes_test.mdk` runs it
  over constructed plaintext messages, and `hostile_peer_test.mdk` over the
  recorded flight, its records and the deviation fixture.
- **The session fixture** (`testkit/engine_session.mdk`, `engine_fixture.mdk`)
  reads a recording's anchors, time, host and entropy into the values an engine
  starts from, and `engine_test.mdk` replays each recorded session through the
  engine in chunks of `replayChunk` bytes and of 1 byte (the loopback fixture
  whole as well), to the client bytes, the plaintext and the handshake the recording
  holds.
- **The live recorders.** `testkit/record_loopback.mdk` records the straight-line
  client against `openssl s_server` serving the chain of `testkit/authority.mdk`.
  `testkit/record_engine.mdk` runs the engine against `s_server` for each row of
  `rows`: a P-256 leaf with data both ways, a KeyUpdate each way and close_notify;
  an RSA-2048 leaf; the server's cookie HelloRetryRequest (`-stateless`); a client
  certificate asked for (`-verify 1`), answered with an empty Certificate; one
  required (`-Verify 1`) and one with no common group (`-groups P-256`), each
  ended by the server's alert. It grades each by the server's exit, its `-msg`
  lines and its key log, and writes `engine_sessions.json` for the rows that
  complete. `engine_live_test.mdk` runs the rows.
- **The deviation fixture** `openssl_client_alerts.json`: for each deviation of a
  ServerHello or HelloRetryRequest, the verdict of `openssl s_client`. The engine
  is held to it, except for the rows that name the clause of RFC 8446 the engine
  follows where `s_client` differs. A fixture name with no recipe in the test is a
  failing row, and so is a recipe with no fixture row.

## Claims

One row per export group. The test is where it is checked: a file and words
from a test's title, which `--filter` takes. A row says its test passes over the
claim. A claim with no row is not made.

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
| `lib/key_schedule.mdk`: the Finished | `clientFinished` over the hash through the server Finished is the client Finished of RFC 8448 section 3, and `finishedMatches` holds both Finisheds of that section and not the client's over the hash through the ServerHello. | `key_schedule_test.mdk`: "vendored: the client Finished of section 3 is clientFinished over the hash through the server Finished" |
| `lib/record_protection.mdk`: records | `protect` and `unprotect` agree byte for byte with Python `cryptography`'s ChaCha20-Poly1305 records at generations 0 to 3 (by `traffic upd`), sequence numbers 0, 1, 255, 256, 2^32 - 1, 2^32, 2^48 + 5 and 2^62 - 2, contents of 0, 1, 255 and 2^14 bytes, and paddings of 0, 1, 15 and the largest that fits. `updated` resets the sequence number. Each record takes the next sequence number, and `protect` then `unprotect` is the identity over lengths, paddings and types. | `record_protection_test.mdk`: "rows: the file holds generations 0 to 3", "rows: protect makes every generated record byte for byte", "rows: unprotect reads every generated record back", "rows: updated, after one record per generation, resets the sequence number", "sequence: each record takes the next number", "identity: protect then unprotect returns the type and content" |
| `lib/record_protection.mdk`: refusals | On receipt a tag that does not verify or a ciphertext under 17 bytes is bad_record_mac; an inner plaintext over 2^14 + 1 bytes is record_overflow; an all-zero inner plaintext, an inner type of change_cipher_spec or an unassigned one, a zero-length handshake or alert content, and an outer type other than application_data are unexpected_message. On sending, a content, type byte and padding over 2^14 + 1 bytes, a negative padding, an empty handshake or alert content, and a change_cipher_spec content are refused. A sequence number at `sequenceLimit` (2^62 - 1) is refused in both directions and the one below is made and read. | `record_protection_test.mdk`: "refuse (receive): a tag that does not verify", "a ciphertext under 17 bytes", "an inner plaintext over 2^14 + 1", "an inner plaintext of zeros only", "an inner type of change_cipher_spec or an unassigned one", "a zero-length handshake or alert content", "an outer type other than application_data", "refuse (send): content, type byte and padding over 2^14 + 1", "refuse (send): a negative padding", "refuse (send): a change_cipher_spec content", "limit: the sequence number at sequenceLimit is refused in both directions", "alerts: each refusal asks for the alert of RFC 8446 section 5" |
| `Protection` | A `Protection` has no `==`, `debug`, interpolation, `hash` or `deriving`, and its fields cannot be read, updated, matched or built from outside. An `impl` written in a consumer type-checks, and cannot read a field. | `record_protection_test.mdk`: "must-refuse: ==, debug, interpolation, hash and deriving of a Protection", "must-refuse control" |
| the fence | Every `xcrypto` import of `tls/lib` is a group of listed names, and the fence judged at least one; a name outside the list, a module outside it, an alias, a wildcard, a name import and a bare import are each refused; `mac` is accepted from `lib/key_schedule.mdk` alone, refused from any other module, and `macVerify` is accepted. No `tls/lib` module but `lib/client_hello.mdk` imports `handshakeEntropy`, which that module defines; a group import of `lib.client_hello` that leaves it out is accepted, and naming it, an alias, a wildcard, a bare import and a name import are each refused. | `boundary_test.mdk`: "real tree: every xcrypto import of tls/lib is a group of listed names", "fence: a group import of listed names is accepted", "fence: the tag of mac, which returns Bytes, is refused", "fence: mac is accepted from lib/key_schedule.mdk alone", "real tree: no module of tls/lib but client_hello.mdk imports handshakeEntropy", "entropy fence: a group import that leaves handshakeEntropy out is accepted" |
| the boundary checker | `tls/lib` holds exactly the modules `expectedLib` names and the checker finds nothing; a module that spells `xcrypto.vartime`, prints, or imports a dependency's or `x509`'s test kit is found, one that imports `xcrypto.lib.hkdf` or `x509.lib.algorithms` is not. | `boundary_test.mdk`: "real tree: tls/lib and tls/shell hold exactly the named modules", "module list: an unlisted module added to lib", "scratch: lib modules importing xcrypto.lib.hkdf and x509.lib.algorithms are clean", "scratch: a lib module spelling xcrypto.vartime, and one that prints", "scratch: a lib module importing a dependency's test kit is found", "scratch: a lib module importing x509's test kit is found" |
| generated fixtures | Each file of `tls/test/recorded/` is its `RECORDED.toml` row (sha256, bytes); each row names its command, versions, entropy source and what varies; a changed byte, a file with no row, a row with no file, a wrong size and a row without its entropy field are each found. | `testkit/recorded_test.mdk`: "real tree: every recorded file is its ledger row", "real tree: the row of record_vectors.json names its command", "real tree: the row of openssl_session.json names its recorder", "real tree: the row of engine_sessions.json names its recorder", "real tree: the row of openssl_client_alerts.json names its generator", "control (a)" to "control (e)" |
| live loopback | A client that offers `TLS_CHACHA20_POLY1305_SHA256`, X25519 and TLS 1.3 completes a handshake with `openssl s_server` over loopback, serving the chain of `testkit/authority.mdk`, verifies the server Finished, sends data and gets OpenSSL's `-rev` replies, sends a KeyUpdate that asks for one and exchanges data under the new keys, and sends close_notify; the server reports the KeyUpdate and the close_notify. Every key-log secret OpenSSL wrote for the session, the `CLIENT_TRAFFIC_SECRET_N` and `SERVER_TRAFFIC_SECRET_N` lines included, equals the client's by `prkMatches`. | `loopback_test.mdk`: "live: handshake, data both ways, KeyUpdate, close_notify, and the key log" |
| replay | From the recorded session the client re-derives the bytes it sent, opens every server record, verifies the server Finished, delivers the recorded plaintext and matches the recorded key log, also when the server stream arrives in other chunk sizes. The recording's time is inside the validity of every certificate the server sent, and its anchor is the issuer of the last of them. One flipped byte inside an encrypted server record is bad_record_mac; the server Finished with its last byte changed is refused; the client's X25519 key one bit off stops at the first encrypted record. A `01` change_cipher_spec before the server Finished is dropped; a value other than `01`, a payload of two bytes, and any change_cipher_spec after the Finished are unexpected_message. | `recorded_test.mdk`: "replay: client bytes, delivered plaintext, whole server stream and key log are the recorded ones", "replay: a second run, in other chunk sizes", "recording: the host is an identity, the time is inside the validity of every certificate sent", "control: one byte inside an encrypted server record is bad_record_mac", "control: the server Finished with its last byte changed", "control: the client's X25519 key one bit off", "ccs: before the Finished, a value other than 01", "ccs: after the server Finished, any change_cipher_spec" |
| `lib/client_hello.mdk` | The ClientHello is legacy_version 0x0303, the entropy's random and session id, the one suite, the null compression method and the extensions in ascending type order: server_name for a DNS identity (in the lower case the identity folds it to), none for an IPv4 or an IPv6 identity, then supported_groups, signature_algorithms, supported_versions, the cookie (the second hello only) and one X25519 key_share. The hello after a HelloRetryRequest is the first with the cookie extension and nothing else. `handshakeEntropy` takes exactly 96 bytes, the random, the session id and the private key in that order, and refuses 95 and 97. The offer is one suite, one group, TLS 1.3 and the schemes of `offeredSchemes` in order. The ClientHello of the recorded session is the message for its host and entropy, in a plaintext record of version 0x0301. | `client_hello_test.mdk`: "domain: a DNS identity sends server_name first, then groups, schemes, versions and the key share", "domain: a DNS name is sent in the lower case", "domain: an IPv4 identity sends no server_name", "domain: an IPv6 identity sends no server_name", "domain: the hello after a HelloRetryRequest is the first with the cookie extension", "domain: 96 bytes are the random, the session id and the private key, in that order", "domain: 95 bytes are EntropyShort, 97 bytes are EntropyLong", "domain: the offer is one suite, one group, TLS 1.3", "the ClientHello of the recorded session is the message for its host and entropy" |
| `lib/handshake_rules.mdk` | Each class of the alert table that stops before a signature is refused on a named input with its alert, the class of its `Reason` and silence after it, over constructed bytes and under both engines. A hello without supported_versions is protocol_version whatever else it holds unless its extension block cannot be read, and a HelloRetryRequest without it is missing_extension; a legacy_version of 0x0300 is protocol_version in either hello, a HelloRetryRequest's other than 0x0303 is illegal_parameter, and a ServerHello's other values are ignored. A HelloRetryRequest with a cookie is answered by one second hello in a record of version 0x0303; a second HelloRetryRequest, and one that does not end its record, are unexpected_message. Change_cipher_spec records up to `maxDroppedCcs` are dropped before the ServerHello and one more is refused. An alert received before the handshake is done closes the connection with it and sends nothing. `certificateAlert` names certificate_expired for a validity, unknown_ca for no issuer, unsupported_certificate for an algorithm, a key or a usage the policy refuses, bad_certificate for the rest; its rows name some constructors, and the other arms are the match's own. A CertificateVerify may use the offered schemes but RSASSA-PKCS1-v1_5 and signs the content of § 4.4.3. The classes that need a signature or a sealed record are rows of the engine, below. | `handshake_rules_test.mdk`: "domain: one row per refusal class that stops before a signature", "domain: two change_cipher_spec records before the ServerHello are dropped", "domain: an alert received before the handshake is done closes with it and sends nothing", "domain: a HelloRetryRequest with a cookie is answered with one record of version 0x0303", "domain: a HelloRetryRequest must end its record", "domain: certificateAlert names certificate_expired", "domain: a CertificateVerify may use the offered schemes but RSASSA-PKCS1-v1_5"; `alert_classes_test.mdk`: "domain: one control per class of", "domain: change_cipher_spec records up to the bound are dropped", "domain: a hello that holds supported_versions is protocol_version for a legacy_version of 0x0300", "domain: a ServerHello without supported_versions is protocol_version whatever else it holds" |
| `lib/engine.mdk`: the handshake | A recorded session replays through `start` and `step` in chunks of `replayChunk` bytes, of 1 byte and whole: the bytes sent equal the recorded client bytes, the recorded plaintext is delivered, `Established` comes once with ChaCha20-Poly1305, X25519 and an ECDSA P-256 CertificateVerify over the path of the recorded chain, with no retry and no certificate asked for, both directions close, and a second run gives the same outputs. Each session of `engine_sessions.json` (an RSA-2048 leaf, a cookie HelloRetryRequest, an empty client Certificate) replays in chunks of `replayChunk` bytes and of 1 to its client bytes, plaintext and handshake, and the straight-line client sends the same bytes over the same server stream, with every key-log secret its own, for the sessions it can play. Without the root among the anchors the path has no issuer and unknown_ca is sent; a day after the leaf's notAfter certificate_expired is sent; each with nothing after. A path that is refused, a signature that does not verify and a scheme that does not fit the key are each refused with their alert. No prefix of the recorded server stream makes an alert, and the handshake is established exactly when the last byte of the Finished arrives. | `engine_test.mdk`: "replay: in chunks of 97, of 1 and whole", "replay: the handshake agreed", "replay: a second run gives the same outputs", "recorded sessions: each completed live row is a session", "recorded sessions: the straight-line client plays the sessions it can", "control: without the root among the anchors", "control: a day after the leaf's notAfter", "certificate classes: the recorded anchor presented as the leaf"; `hostile_peer_test.mdk`: "truncation: no prefix of the recorded server stream makes an alert" |
| `lib/engine.mdk`: refusals | A refusal sends the alert the table names, once, under the keys of the moment, and the engine is silent afterwards: on a named input for each class of the table but those "Not claimed" lists, over the recorded flight, over its records and after the handshake. An alert of the peer's ends the connection and transmits nothing. The ServerHello and HelloRetryRequest deviations of `openssl_client_alerts.json` are each held to the verdict of `openssl s_client`, or to the clause of RFC 8446 a named row follows in its place, and each the engine refuses is refused with silence after it. | `hostile_peer_test.mdk`: "recorded session: each class that needs a sealed record or a certificate is refused", "records: the classes a record makes are refused", "after the handshake: a flood of tickets and of KeyUpdates", "deviations: each ServerHello and HelloRetryRequest deviation", "unheld rows: an alert of the peer's ends the connection and sends nothing" |
| `lib/engine.mdk`: after the handshake | A KeyUpdate that asks for none turns the read keys, and data under the old generation is bad_record_mac. One that asks is answered by one KeyUpdate under the old write keys, and a run of them in one input by one; a request_update of 2 is illegal_parameter and a KeyUpdate that does not end its record is unexpected_message. A NewSessionTicket is read and dropped. Tickets, KeyUpdates and user_canceled alerts are counted until an application record that holds data: one at the bound is accepted and one past it is unexpected_message, and an empty application record neither counts nor ends the run. A CertificateRequest, and every handshake message but a ticket and a KeyUpdate, is unexpected_message. user_canceled is dropped, close_notify closes the read side and what follows it is ignored, and any other alert ends the connection. `Close` sends close_notify and nothing after it, `Send` and `UpdateKeys` then give `Unsent`, the peer's data is still read and its close_notify closes both directions; a refusal after our close_notify ends the connection and transmits nothing. Before the handshake is done `Close` sends user_canceled and then close_notify and ends `Canceled`, and `UpdateKeys` and `Send` are held and done in order after the client Finished. A record under a key already discarded is refused. | `engine_test.mdk`: "after the handshake: a KeyUpdate not_requested turns the read keys", "after the handshake: a KeyUpdate requested is answered with one KeyUpdate", "after the handshake: five KeyUpdates that ask for an update", "after the handshake: a KeyUpdate with request_update 2 is illegal_parameter", "after the handshake: a NewSessionTicket is read and dropped", "after the handshake: a user_canceled alert counts in the run", "after the handshake: a CertificateRequest, which post_handshake_auth was never offered for", "after the handshake: user_canceled is dropped and the data after it is read", "after the handshake: Close sends close_notify and closes the write side", "after the handshake: the peer's close_notify gives PeerClosed", "after the handshake: a refusal after our close_notify ends the connection", "before the handshake: Close sends user_canceled and then close_notify", "before the handshake: UpdateKeys and Send are held"; `hostile_peer_test.mdk`: "a record under a key already discarded is refused" |
| `lib/engine.mdk`: limits and cost | A list of certificates at `maxCertificates` reaches its first certificate and one past it is refused before any is read. Change_cipher_spec records up to `maxDroppedCcs` are dropped and one more is refused. A bound below zero reads as zero. A record that arrives one byte per `Received`, a Certificate of the largest size in records of one byte and an extension list near the largest are each read in time that grows with the size by less than the bound of `expectLinear`; empty inputs behind a waiting record allocate about what they allocate behind a small one. | `hostile_peer_test.mdk`: "cost: a Certificate of the bound's size reaches its first certificate", "a bound below zero reads as zero", "cost: a Certificate message of the largest size", "cost: an extension list near the largest", "cost: a record that arrives one byte per Received", "cost: empty inputs after all but the last byte"; `alert_classes_test.mdk`: "domain: change_cipher_spec records up to the bound are dropped" |
| engine, live | The engine completes handshakes with `openssl s_server` serving the chain of `testkit/authority.mdk`: a P-256 chain with data both ways, a KeyUpdate each way and close_notify; an RSA-2048 leaf with a rsa_pss_rsae_sha256 CertificateVerify; the server's cookie HelloRetryRequest; a client certificate asked for, answered with an empty Certificate. Each is graded by the engine's ending and `Established`, the data delivered, the server's `-msg` lines and exit, and its key log. A client certificate required ends with the server's certificate_required alert and no common group with its handshake_failure, each as `AlertReceived`. | `engine_live_test.mdk`: "live: a P-256 chain, data both ways, a KeyUpdate each way, close_notify, and the key log", "live: an RSA-2048 leaf", "live: the server's cookie HelloRetryRequest", "live: a client certificate asked for is answered with an empty Certificate", "live: a client certificate required ends with the server's certificate_required alert", "live: no common group ends with the server's handshake_failure alert" |
| test kit: scripted peer and refusal harness | An unchanged scripted peer rebuilds the recorded handshake byte for byte and the engine establishes on it; the Finished it recomputes is the recorded one; with the Finished changed and recomputed the engine establishes, and without recomputing it the engine refuses; a ServerHello changed in one byte changes the keys, so the flight opens and the CertificateVerify, signed over the old transcript, is refused. Every refusal row of `alert_classes_test.mdk` and `hostile_peer_test.mdk` is held to one alert and the ending, an alert that opens under the keys of its epoch and is the one `alertFor` names for the reason, and silence after it. | `hostile_peer_test.mdk`: "scripted peer: an unchanged peer rebuilds the recorded handshake byte for byte", "recorded session: each class that needs a sealed record or a certificate is refused"; `alert_classes_test.mdk`: "domain: one control per class of" |
| test kit: session fixture and engine runner | The values an engine starts from are read from a recording in one place, and `runEngine` over `replayTransport` gives the outputs and the bytes sent that the replay rows compare; a `Send` given after the `Close` is kept among the outputs as `Unsent` and sends nothing. | `engine_test.mdk`: "replay: in chunks of 97, of 1 and whole", "recorded sessions: each completed live row is a session", "replay: a Send given after the Close is kept among the outputs as Unsent" |
| `lib/drive.mdk`: errors | `endingError` maps every `Ending`, a refused path to `CertificateRefused`; a refusal's alert is read as transmitted when its record is the output before `Closed` and as withheld otherwise; every `TlsError`, `Reason` and `Ending` has a text that names its value or its clause and holds no bytes; a refused certificate's text gives the remedy of its refusal's class; the text of a fault of the peer's ends with what to do. | `drive_test.mdk`: "domain: endingError maps every ending", "domain: a refusal's alert is transmitted when its record is the output before Closed", "domain: the text of every Reason names its value or its clause", "domain: the text of every Ending names its alert or its clause", "domain: the text of every TlsError names its value and what to do", "domain: a refused certificate's text gives the remedy of its refusal's class", "domain: the text of a fault of the peer's ends with what to do" |
| `lib/drive.mdk`: options and the loop | `checkedOptions` refuses a `readChunk` or `readBudget` below one and an `operationTimeout` that is not positive, and passes the defaults; the loop checks its byte budget before a receive and its stop predicate before the first, and stops at the transport's end and at the engine's; data delivered before a failure in the same read is handed out first, then the failure, which sticks, and the transport's end after data is `PeerVanished`. | `drive_test.mdk`: "domain: checkedOptions refuses each field no connection can use", "domain: the loop checks its budget before a receive", "domain: data delivered before a failure in the same read is handed out first" |
| `shell/client.mdk`: sessions | Through `connect "localhost"` with the test authority's root as a `rootsFromPem` store: a P-256 leaf and an RSA-2048 leaf each carry a line sent and its reversal received over `-rev`, and `close` puts close_notify in the server's `-msg` log; lines sent one after the other are each echoed, so the server opens every record the one engine sealed; the server's cookie HelloRetryRequest is answered; a certificate asked for is answered and the session carries data; one required ends with the server's certificate_required alert, which a later call returns again; a GET over `-www` is read until `recv` is `None`; two connections send different client randoms; a send after `close` is `SessionClosed`, and so is a `recv`; a dial of `127.0.0.1`, which the leaf does not name, is refused for that name; a peer that sends nothing ends the handshake at its lowered deadline. | `client_live_test.mdk`: "live: a P-256 leaf, a line sent and its reversal received", "live: an RSA-2048 leaf, a line sent and its reversal received", "live: ten lines sent one after the other, each echoed reversed", "live: the server's cookie HelloRetryRequest is answered", "live: a client certificate asked for is answered", "live: a client certificate required ends with the server's certificate_required alert, which sticks", "live: a GET over -www is read until recv is None", "live: two connections send different client randoms", "live: a send after close is SessionClosed, and so is a recv", "live: dialling 127.0.0.1, which the leaf does not name, is refused for the name dialled", "live: a handshake with a peer that sends nothing ends at its lowered deadline" |
| `shell/client.mdk`: `withSession` | The body's value is the result and the session is closed after it; the session is closed after the body's error; the body's error comes before the close's. | `client_live_test.mdk`: "withSession: the body's value is the result, and the session is closed after it", "withSession: the session is closed after the body's error", "withSession: the body's error comes before the error of the close" |
| `shell/client_async.mdk`: sessions | The blocking driver's rows hold for the non-blocking one over `runAsync`: a P-256 leaf with close_notify sent, ten lines each echoed through one cell across awaits, a GET read to `None`, a required certificate that sticks, distinct client randoms, a send and a `recv` after `close` that are `SessionClosed`; two tasks share one session, one sending lines and one reading the echoes, every line echoed; data and a bad record in one read give the data first and then the refusal, which sticks, through both drivers. | `client_async_live_test.mdk`: "live: a P-256 leaf, a line sent and its reversal received, close_notify sent", "live: ten lines sent one after the other, each echoed reversed", "live: a GET over -www is read until recv is None", "live: a client certificate required ends with the server's certificate_required alert, which sticks", "live: two connections send different client randoms", "live: a send after close is SessionClosed, and so is a recv", "live: two tasks share one session", "live: data and a bad record in one read give the data first and then the refusal, which sticks, through the non-blocking driver", "... through the blocking driver" |
| `shell/client_async.mdk`: tasks that share a session | Two tasks that send at once to a peer that reads nothing for a while reach it with every record in seal order; a sender and a receiver that answers a KeyUpdate reach it in order; a `recv` returns the peer's data while another task's write is parked, and a sender and a receiver complete a streaming duplex in both sizes of record; two receivers deliver every byte once and both end `None` at the peer's close_notify, a third `recv` and `close` clean; a record that fails its tag, met while another task sends or while another task's write is parked on a full socket, is answered with its alert before the socket closes; a task waiting for its records, and a `close` behind a stalled write, wake to the failure of the write ahead; a `close` among three senders leaves the peer exactly the plaintext of the sends that returned `Ok`, in order. | `client_async_live_test.mdk`: "live: two tasks send at once to a peer that reads nothing for a while", "live: one task sends while another receives a KeyUpdate that asks for an answer", "live: a recv returns the peer's data while another task's write is parked", "live: one task sends mebibytes while another receives what the peer streams back", "live: one task sends 16 KiB at a time while another receives what the peer streams back", "live: two tasks receive from one session", "live: two tasks receive to the peer's close_notify", "live: a record that fails its tag, met while another task is sending", "live: a record that fails its tag, met while another task's write is parked on a full socket", "live: a task waiting for its records is released with the failure when the write ahead of it times out", "live: a task calling close while the write ahead is stalled is released with that write's failure", "live: a task calling close while three tasks send ends them with SessionClosed" |
| `shell/client_async.mdk`: timeouts | A receive that waits its whole `operationTimeout` is `OperationTimedOut`, loses nothing, also in the middle of a record, and the next `recv` returns what arrives; a write that waits its whole `operationTimeout` is `WriteTimedOut`, ends the session and sticks with no further wait, a later `recv` included. | `client_async_live_test.mdk`: "live: a recv that times out loses nothing", "live: a recv that times out in the middle of a record keeps the part read", "live: a send that times out is WriteTimedOut" |
| both drivers: bounds | A peer that says nothing, and one that sends a record header and then drips the record's body a byte at a time, end each driver with `DeadlinePassed` within the lowered deadline and a slack the test states; a peer that closes after the ClientHello ends each with the peer's vanishing or a transport error, never a session; a peer that fragments a ServerHello into one-byte records ends each over a lowered byte budget; options no connection can use are `BadOptions` from each, before it dials; after each row the peer's port refuses a connection and the bracket read its exit. | `hostile_socket_test.mdk`: "hostile socket: a peer that says nothing ends each driver at its lowered deadline", "hostile socket: a peer that drips a record a byte at a time", "hostile socket: a peer that closes after the ClientHello", "hostile socket: a peer that fragments a ServerHello into one-byte records", "hostile socket: options no connection can use are refused by each driver before it dials" |
| interoperation | Each chain of `allCases` is judged by `connect` as the row records, and the alert the OpenSSL server reads from this client is the recorded one; where `s_client`'s alert for the same server is this client's the two are held equal, and a departure row fails if OpenSSL ever gives this client's alert; the departures are those of the table above. | `interop_test.mdk`: "every chain a server can present is judged as OpenSSL's client judges it, or by the rule a row names" |
| the example and the refused programs | `medaka manifest` of the example is the checked-in file byte for byte and `medaka check` accepts the example; a copy aimed at a local port with no listener ends with status 1, nothing on standard output and its reason on standard error; each program of design § 2.2 that must not type-check (another host, a computed host, a named file under `Trust "system"`, a computed path under a literal `FileRead`) exits 1 with the diagnostic of its class. | `manifest_test.mdk`: "the manifest of the example is the checked-in file, byte for byte", "the example type-checks", "the example ends with status 1 and its reason on standard error", "each program the compiler refuses for a session or a store is refused with the diagnostic of its class" |
| the shell boundary | `tls/lib` and `tls/shell` hold exactly the modules the test lists, all scanned, and the tls instance finds nothing; a shell module that prints is found; in `tls/shell` only `shell/client.mdk` imports `handshakeEntropy`, and any other shell module that does, `shell/client_async.mdk` included, is found; no module of `tls/shell` names a seeded generator, the scan read its references, and a shell module naming a generator or an `Arbitrary` method of `core` is found, one drawing `osEntropyBytes` is not. | `boundary_test.mdk`: "real tree: tls/lib and tls/shell hold exactly the named modules", "scratch: a shell module that prints is found", "real tree: in tls/shell only the driver modules import handshakeEntropy", "shell entropy fence: a driver may import handshakeEntropy", "real tree: no module of tls/shell names a seeded generator", "seeded-generator scan: a shell module naming each generator is found", "seeded-generator scan: a shell module naming an Arbitrary method of core is found" |
| test kit: live helpers and bracket | The live files of both drivers judge a handshake, a session after a fatal alert, distinct client randoms and a deadline through the helpers of `testkit/live.mdk`; `withLaunch` starts `openssl s_server` or `python3`, runs the body on the port the program prints and stops the program, which the rows of the hostile sockets read after each run. | `client_live_test.mdk`, `client_async_live_test.mdk` and `interop_test.mdk` import `testkit/live.mdk` and `testkit/openssl_server.mdk`; `hostile_socket_test.mdk`: "hostile socket: a peer that says nothing ends each driver at its lowered deadline" |
| test kit: peers, cases and fixtures | `testkit/tls_peer.py` writes the bytes and timing the async rows above name (a record that fails its tag with data in one write, a peer that reads nothing for a while, a KeyUpdate sealed by hand, a streaming echo); `testkit/slow_peer.py` is the peer of the hostile sockets; `testkit/authority.mdk` has one maker per `CertCase`, each served by `s_server` in the interoperation row; `x509/testkit/fixtures.mdk` gives the vendored bundle's path and DER certificates the trust-store tests read. | the rows named in the drivers' rows above that start `tls_peer.py` and `slow_peer.py`; `interop_test.mdk` (the makers); `x509/test/trust_test.mdk`, `x509/test/system_roots_test.mdk` (the fixtures) |

The constant-time audit and the type-level claims about `Prk`, `AeadKey`, `Iv` and
`MacKey` are in `xcrypto/README.md`, "Derivations".

## Not claimed

- **Constant time, for anything in `tls/`.** `tls/lib` holds no secret byte once
  a key is made: every key, IV and traffic secret in it is an opaque `xcrypto` type, and what it
  branches on is plaintext and public lengths, the padding scan of
  `record_protection.mdk` included (it reads the inner plaintext after the tag
  verified, and the peer sees the padding length by the protocol's design). The
  `Bytes` in it that come from a key are the client's Finished, in `VerifyData`,
  which is public once sent, and the 32 bytes of X25519 private key inside the 96
  bytes `handshakeEntropy` takes, which `lib/client_hello.mdk` slices and gives to
  `privateKeyFromBytes` without a branch on them. So there is nothing in it to time.
  The constant-time claims are `xcrypto/`'s, for the inputs its probes run.
- **Audit, or proof of security.** No one outside the project has audited it.
  Agreement with RFC 8448, with OpenSSL and with Python `cryptography` shows
  agreement with those, not that the code is safe.
- **That a `Protection` is used once.** A state value used twice seals two
  records under one nonce, and nothing in the type stops it; only the state that
  `protect` or `unprotect` returns may be used again. The obligation is the
  caller's: each direction's `Protection` must live in exactly one mutable cell.
- **That an `Engine` is stepped once.** An `Engine` holds the two directions'
  `Protection`s, so a value stepped twice protects two records under one nonce,
  and nothing in the type stops it. A caller of `start` and `step` keeps exactly
  one live `Engine` and uses only the one `step` returns. The drivers keep it
  in one cell, and a run of sends is opened by OpenSSL record by record (the
  rows of "The drivers"); a caller of `step` outside them keeps the obligation.
- **That entropy is fresh.** A second `start` from the same `HandshakeEntropy`
  gives the same ClientHello (the replay rows start the engine twice from one
  recorded entropy and get the same bytes), so the same private key. A caller of
  `start` draws new entropy for every connection. The drivers draw it in
  `connect`, and two connections send different client randoms.
- **A protected change_cipher_spec.** It is refused on receipt as
  unexpected_message and on send as a local refusal (`internal_error`); nothing
  here sends or reads one.
- **`protectionAt` refuses only a negative number.** `sequenceLimit` is
  2^62 - 1, the largest `Int`, so no larger start can be written; a state at the
  limit is refused by `protect` and `unprotect`.
- **Certificate validation in the loopback.** The straight-line test client
  parses the server's Certificate and CertificateVerify and checks nothing else
  about them, so it never establishes the server's identity. That is allowed in
  `testkit` only: `lib` has no switch for it and is fenced from `testkit`. The
  engine judges them.
- **Classes of the alert table with no engine row.** `codec_error_test.mdk` and
  `record_protection_test.mdk` hold `alertOf` and `protectionAlert` class by class.
  No engine test names an input for a message over its bound, a zero-length
  handshake or alert record, an unassigned record type, a field cut short, a length
  out of range or a partial element inside a message (the codec's tests hold each),
  an extension on a certificate entry, a
  server_name that is not empty in an EncryptedExtensions, a server Finished that
  does not end its record, a change_cipher_spec after the server Finished
  (the engine refuses it; only the straight-line client's `ccs:` rows hold that
  rule), a record the protection
  refuses for any reason but its tag and its length, or a failure of the
  engine's own (`internal_error`).
- **That the engine, started directly, refuses a certificate for another name.**
  The engine hands the `ServerIdentity` it was started with to x509's
  `verifyServerPath`, which judges names (`x509/README.md`). The rows that
  present a certificate for another name go through the blocking driver: a dial
  of `127.0.0.1` against a leaf that does not name it, and the interoperation
  row of a leaf for another name. No row of the engine's own does, and none goes
  through the non-blocking driver.
- **More than one OpenSSL.** Interoperation is shown against OpenSSL 3.5.7: the
  engine's live rows, the recorded sessions, and the verdict of every row of
  `openssl_client_alerts.json`, which is that version's on one run of its
  generator. The rows of the drivers and of `interop_test.mdk` run the `openssl`
  on the path and pin no version. The named rows of `departures` in
  `hostile_peer_test.mdk` follow the clause of RFC 8446 they cite where that
  verdict differs. The ChaCha20 records are also checked against Python
  `cryptography` 43.0.0.
- **The key log of the sessions the straight-line client cannot play.** Every
  key-log secret is compared with the client's by `prkMatches` for the P-256
  and the RSA-2048 sessions only. For the cookie HelloRetryRequest and the
  client-certificate sessions the test checks that each line of the key log
  carries this session's client random and that the labels of the handshake and
  of the first traffic generation are all there, not each secret.
- **Paths nothing tests.** The message a live test gives when `openssl` or
  `python3` is missing, and the kill path of the bracket, for a program that
  ignores terminate. A panic in a test body leaves `openssl s_server -naccept 1`
  waiting, with no timeout; a Python peer ends itself after a lifetime of its
  own.
- **That no other module gives `Protection` an impl.** The must-refuse test
  holds it over a scratch copy of `record_protection.mdk`; an `impl` in another
  `tls/lib` module is not caught by a tree-wide check.
- **That `Engine`, `VerifyData` and `HandshakeEntropy` carry no impl.** No `impl`
  is written for them in `tls/lib`. A compile probe run once outside the tree
  refused `debug` and `==` on a `HandshakeEntropy`, `debug` on an `Engine`, and a
  field read or update of either; `VerifyData` was not probed. No committed test
  holds it.
- **Inputs held during the handshake, when it ends without `Established`.** A
  `Send` or an `UpdateKeys` held before `Established` is dropped, with no
  `Unsent`, when the engine refuses, `Close` cancels or the peer's alert ends the
  connection; `Closed` says the
  connection never established. The drivers give the engine only `Received`
  before `Established`, so a held input cannot arise through them; that is a
  reading of `connect`, and no row holds it.
- **A warning user_canceled before the ServerHello.** It ends the connection
  (`AlertReceived`), where `openssl s_client` waits (the row "a warning-level
  alert (user_canceled) first" of `openssl_client_alerts.json`); any alert before
  `Established` ends it.
- **A HelloRetryRequest and a ServerHello in one record.** The engine refuses
  the pair, since a ServerHello must end its record (RFC 8446 § 5.1). No row
  compares that with `openssl s_client`.
- **`certificateAlert` is not rustls's mapping.** It differs in the places the
  comment of `certificateAlert` in `lib/handshake_rules.mdk` lists: an issuer
  signature that does not verify, a signature algorithm refused or an issuer's key
  or scheme that does not fit, an issuer without keyCertSign, and a refusal of the
  path's shape.
- **Revocation.** The engine does not check revocation: no CRL, no OCSP, no
  stapled response (`x509/README.md`, "Not claimed").
- **A ServerHello's legacy_version.** A value other than 0x0300 is ignored when
  supported_versions is present (RFC 8446 § 4.2.1).
- **An RSA key that carries the RSASSA-PSS object identifier.** A CertificateVerify
  of an `rsa_pss_rsae` scheme over such a key is not a test row, and the engine's
  verdict on it is whatever x509's `publicKeyOf` and `verifyingKeyOf` give.
- **The cost of judging a real trust store.** The engine takes its anchors from
  the caller and x509 judges every anchor once per call. The `cost:` row of
  `x509/test/trust_test.mdk` holds the allocation of a call over the vendored
  bundle as a ratio to a call over one root; the wall time of a `connect` over a
  real store, and a store of another size, are not measured here. The path
  search's bounds are x509's.
- **`deriveSecret` on a label or context outside `hkdfLabel`'s bounds.** It
  panics; only `hkdfLabel` refuses.
- **That a generator or a recorder runs.** No test runs `record_vectors.py`,
  `openssl_client_alerts.py`, or the entries of `record_loopback.mdk` and
  `record_engine.mdk` that write `openssl_session.json` and
  `engine_sessions.json` (the live tests call the functions the recorders
  share); the ledger holds the files, not how they were made.
- **The size and the keys of the fixtures.** `tls/test/recorded/record_vectors.json`
  is 4303245 bytes (its `RECORDED.toml` row), each test of
  `record_protection_test.mdk` that uses `withVectors` parses it, and the ledger
  test hashes it. The recorded sessions and that file are test data: the entropy
  of each recorded session is SHA-256 of a public string its ledger row names,
  every key log is in the file, and the authority's keys are not committed.
- **That a test is turned red by a change to the code.** A row says its test
  passes; whether a change to the code turns it red is not held by a committed
  check.
- **PSK, 0-RTT and post-handshake authentication** have no typed reader.
- **Certificate contents and host names in the codec.** `lib/messages.mdk` reads
  `cert_data` as opaque bytes and a server_name's host name as bytes it does
  not validate; the engine reads each certificate with x509 and takes the host
  name from a `ServerIdentity`.
- **The codec's size bounds and the engine's limits.** A body over 2^16 bytes
  (2^18 for a Certificate) is refused by reader and writer; they are this
  codec's policy, not the RFC's, so a legal message over them is refused. The
  limits of `defaultEngineLimits` are the engine's policy likewise: a legal
  server that sends more certificates, change_cipher_spec records or
  post-handshake records than a limit allows is refused.
- **The interpreter.** The tests are run natively, except the `domain:` rows
  named above; no claim is made about how the interpreter runs the others, and
  none for code that opens a socket, which `net` offers to native programs only.
- **A bound on DNS and on a blocking TCP connect.** The blocking driver's
  deadline starts when `net.connect` returns, and `net.connect` takes no
  timeout, so a slow name server or an address that drops SYNs holds `connect`
  as long as the host allows. In the non-blocking driver the TCP connect is
  inside the deadline and the DNS lookup, which blocks, is outside it.
- **The first address of a name, in the non-blocking driver.** `net_async`
  dials only the first address a lookup returns, so a name whose first address
  refuses fails there where the blocking driver goes on to the next: `localhost`
  resolving to `::1` first, against a server bound to `127.0.0.1` only.
- **The blocking driver's timeout after the handshake.** It is per socket
  operation, and it is fatal and anonymous: it names no clock, so the expired
  wait is a `TransportFailed` with the host's text and the session ends. A
  caller that wants a retryable receive uses the non-blocking driver or a long
  `operationTimeout`.
- **A total time after the handshake.** Every bound is per operation. An
  asynchronous `send` waits for the records ahead of its own, each under its own
  `operationTimeout`, so it may take several in total. A `recv` queued on the
  read turn waits outside any timeout, bounded by the receives ahead of it, each
  under its own.
- **The outbox's growth and its atomic append.** The outbox grows without bound
  while a drain is parked, until its write times out; `maxPostHandshakeRun`
  bounds the answers one run of records can ask for, and an answer is smaller
  than what asked for it, so it is not an amplification. That a step and the
  queuing of its records are one `liftIO` is held by construction and by no row
  that goes red when they are split.
- **The order of two receivers.** They are served in turn by the read turn; no
  row goes red without the turn, and a third receiver is not exercised. A
  receiver whose read ends at the transport's end before the receiver that read
  the peer's close_notify has stored it can see `PeerVanished` for a clean close;
  no row builds it.
- **What a receiver sees when another task fails the session.** A `recv` that
  another task's failure overtakes while it waits returns that failure, and a
  record the engine delivered from the same chunk is dropped with the session. A
  `send` that lands between a refusing receive step and its close can replace the
  refusal as its own result, and a second parked receiver would step on the
  closed engine; no row builds either.
- **A closed descriptor number reused under a parked task.** A task parked on a
  socket that another task closes might read a new connection's bytes if the
  number is reused before it wakes. A probe in which a second task closed the
  session found it clean; the variant for a transport failure was not
  attempted.
- **Cancellation.** The stdlib's `async` has no cancel, so a task left parked
  in a `send` when `runAsync` returns leaves the engine ahead of the wire.
- **That nothing else makes a session.** `Session` and `AsyncSession` are
  abstract and only `connect` and `connectWith` make one; that is the language's
  `export data`, probed once by compile attempts that are not committed.
- **That the non-blocking driver judges the dialled name.** It passes the same
  `host` to the dial and to `serverIdentity`; no row dials a wrong name through
  it.
- **Where the anchors came from.** `Trust "system"` is a claim any importer of
  `x509.lib.trust.systemStoreFromPem` can make about its own text, since the
  language has no module-private export: the label's arithmetic is sound and its
  provenance is self-declared (`x509/README.md`). The engine's `Config` and x509's
  `verifyServerPath` take certificate lists with no `Trust` label, so a program
  that calls them directly bypasses it; `connect` takes a `TrustStore`.
- **What a manifest says.** It lists the capabilities of a program, not what it
  does with them: that the example reads a file and dials a host does not show
  that it reads the right file or sends the right request.
- **The departures from `s_client` are x509's profile.** The departures of the
  table, and the two with no row, follow x509's documented profile
  (`x509/README.md`) and are not defects.
- **The survey of real hosts.** No test dials a real host: `survey/` is a script a
  person runs and a dated record of one run (`survey/RESULTS-2026-11-25.md`), from
  one network on one day. A client that offers ChaCha20-Poly1305 alone may be
  refused by a real server, and a server with no TLS 1.3 is refused with
  protocol_version.
- **Other machines and the bundle's licence.** `systemRoots` reads the paths of
  a Linux system; macOS and a bundle other than the Debian one the tests vendor
  are not tried. Whether the vendored bundle may be vendored whole under its
  licence (MPL-2.0) is the project's open question, and nothing here claims it.
