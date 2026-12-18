# tls/

The wire codec, the transcript hash, the key schedule and the
ChaCha20-Poly1305 and AES-128-GCM record protection of a TLS 1.3 client written
in Medaka, which also speaks a narrow subset of TLS 1.2; the ClientHello it sends, the rules a server's handshake messages are judged by,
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
and application data and close, with KeyUpdate in both directions under TLS 1.3;
the two drivers over `net` and `net_async`, which give every ending as a
`TlsError`; the use of x509's `TrustStore`; and an example, `examples/get.mdk`,
with its pinned manifest. By default the client offers TLS 1.3 and TLS 1.2, and
the engine settles on the version at the ServerHello (design § 5.1). The
default offer is six cipher suites, in this order: under TLS 1.3
`TLS_CHACHA20_POLY1305_SHA256` and `TLS_AES_128_GCM_SHA256`; and for TLS 1.2,
ECDHE over X25519 or secp256r1 (whichever of the two the ServerKeyExchange
names) with `TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256` and
`TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256` (RFC 7905), then
`TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256` and
`TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256` (RFC 5289, cited from memory; the codes
are the ones `openssl ciphers -V` lists). Under TLS 1.2 it requires
extended_master_secret and renegotiation_info. The offer is a function of the
`Config` field `ciphers`, a list of AEADs in order of preference whose default
is `[ChaCha20Poly1305, Aes128Gcm]`; `[ChaCha20Poly1305]` alone is the offer of
a client that speaks ChaCha20-Poly1305 alone, byte for byte, and the pins of
the recorded tests are that list (below, "How the engine is tested").
`ConnectOptions` has no `ciphers` field and no `groups` field: `connect` and
`connectWith` offer the default lists, so a program that uses the drivers lists
X25519 and then secp256r1 in `supported_groups` and shares X25519 alone in the
first ClientHello, and cannot offer X25519 alone. The offer's groups are the
`Config` field `groups`, a list in order of preference whose default is
`[X25519, Secp256r1]` and whose first group is the one shared; `[X25519]` alone
is the offer of a client that lists and shares X25519 alone, byte for byte, and
the pins of the recorded tests are that list too. A server that is given the
X25519 share and takes it costs no round trip (OpenSSL 3.5.7 on loopback, both
versions). A TLS 1.3 server of P-256 alone answers the first hello with a
HelloRetryRequest, which the client follows with one P-256 share, and under
TLS 1.2 the client makes its P-256 key at the ClientKeyExchange of a
ServerKeyExchange that names the group ("The P-256 groups").
`ConnectOptions.minimumVersion = Tls13` pins TLS 1.3 alone, and
`alpnProtocols` offers ALPN names under either version. A manual survey of real
hosts is in `survey/`; no test dials one. Not built: AES-256 and the
`*_SHA384` suites, CCM, a P-384 or P-521 key exchange, session resumption and
0-RTT, TLS 1.2 resumption, renegotiation, RSA key exchange, DHE, CBC,
compression and session tickets, client certificates beyond the empty one,
revocation, a TLS server and TLS 1.1 and below.

`tls/` has no CI gate: nothing runs these tests unless you do. `medaka check` of
a file that loads `tls/testkit/authority.mdk` fails (`arrayGetUnsafe is an
internal-only primitive`, at `authority.mdk`) where `medaka test` passes the
same file, and `medaka check --allow-internal` passes it. Run one natively
from the repository root:

```sh
MEDAKA_ROOT="$PWD" ./medaka test tls/test/wire_test.mdk
```

The live tests `tls/test/loopback_test.mdk`, `engine_live_test.mdk`,
`engine12_test.mdk`, `client_live_test.mdk`, `client_async_live_test.mdk` and `interop_test.mdk` need
`openssl` on the path; `client_async_live_test.mdk` also needs `python3`, and
`hostile_socket_test.mdk` needs `python3` and no `openssl`. `manifest_test.mdk` runs `medaka` and builds a copy of the
example. All of them open a socket or start a process and run natively only.
`tls/test/hostile_peer_test.mdk` takes minutes. The rows titled `domain:` of
`client_hello_test.mdk`, `handshake_rules_test.mdk`, `handshake_rules12_test.mdk`,
`messages12_test.mdk`, `alert_classes_test.mdk` and `drive_test.mdk` read no
file and run under both engines:

```sh
MEDAKA_ROOT="$PWD" ./medaka test --engines eval,native --filter "domain:" tls/test/alert_classes_test.mdk
```

Regenerating `tls/test/recorded/record_vectors.json` or `record_vectors12.json`
needs `python3` with `cryptography`; regenerating `openssl_client_alerts.json`
or `openssl_client_alerts12.json` needs both that and `openssl`; the recorders of the session files need `openssl` (the
generated fixture class, below). Apart from the failing lines quoted in the
Control column of the claims tables, which are what a control printed once, and
the one throughput measurement of "Not claimed", this README writes no test
count and no run time; `medaka test` prints the count of a file.

## The modules

| Path | Holds |
|---|---|
| `tls/lib/alert.mdk` | the alert level and description enumerations and their codes (RFC 8446 § 6, Appendix B.2) |
| `tls/lib/codec_error.mdk` | `CodecError`, the one error type of the codec, with `alertOf` and `errorOffset` |
| `tls/lib/wire.mdk` | the presentation language of RFC 8446 § 3: windows, numbers, vectors and their writers |
| `tls/lib/record.mdk` | record framing (§ 5.1) and the alert and change_cipher_spec payloads |
| `tls/lib/handshake.mdk` | the handshake header and reassembly of messages from fragments (§ 4, § 5.1): the types of RFC 8446 and the four of RFC 5246 that it dropped (hello_request, server_key_exchange, server_hello_done, client_key_exchange), and `WireTypes`, the set of types a joiner reads |
| `tls/lib/extensions.mdk` | the extension block (§ 4.2) and the typed bodies of the extensions a client sends or reads, among them ec_point_formats, ALPN, extended_master_secret and renegotiation_info (RFC 8422, RFC 7301, RFC 7627, RFC 5746) |
| `tls/lib/messages.mdk` | the handshake messages as one sum type, read from a frame and written framed |
| `tls/lib/messages12.mdk` | the TLS 1.2 handshake messages as their own sum, `Message12`: HelloRequest, Certificate, ServerKeyExchange, CertificateRequest, ServerHelloDone and Finished, read from a frame, and the writers of the ClientKeyExchange, the Certificate and the Finished (RFC 5246 § 7.4, RFC 8422 § 5). The ServerHello is read by `lib/messages.mdk` |
| `tls/lib/transcript.mdk` | the running transcript and its SHA-256, with HelloRetryRequest's synthetic `message_hash` (§ 4.4.1) |
| `tls/lib/key_schedule.mdk` | the labels, `HkdfLabel` and the derivation chain of § 7.1, as calls on `xcrypto`'s opaque exports, and the Finished: `VerifyData`, `clientFinished`, `verifyDataBytes`, `finishedMatches`; `writeKey aead secret`, the record key of the suite's AEAD at its length |
| `tls/lib/record_protection.mdk` | one direction's `Protection` state: `protect`, `unprotect` and `updated` with ChaCha20-Poly1305 or AES-128-GCM, the AEAD the state's key was made for and `updated` keeps (§ 5.2 to 5.5, § 7.2), and the usage limit of AES-128-GCM (`AeadLimitReached`, `gcmRecordLimit`, `withinLimit`) |
| `tls/lib/record_protection12.mdk` | one direction's `Protection12` under TLS 1.2: `protect12` and `unprotect12` with ChaCha20-Poly1305 (RFC 5246 § 6.2.3.3, RFC 7905 § 2) or AES-128-GCM (the record that carries an 8-byte explicit nonce: RFC 5288 § 3, from memory, and the form measured against OpenSSL), with no inner content type, no padding and no key update |
| `tls/lib/client_hello.mdk` | `Version` (`Tls12`, `Tls13`), the suite table (`Suite`, `SuiteUse`, `suiteTable`, `tls13SuiteOf`, `tls12SuiteOf`: each of the six suites with its code, its version and, under TLS 1.2, the key type of its certificate, and the `Aead` it protects records with), what the client offers for a version floor and a list of AEADs (`offeredSuites`, `offeredGroups`, `offeredSchemes`, `offeredVersions`), `HandshakeEntropy` (`entropyLength` bytes, and `entropyShare`, the key share of a group), `RetryAsk` (the group and the cookie a HelloRetryRequest asked for), and the framed ClientHello of a floor, a list of AEADs, a list of groups and a list of ALPN names (§ 4.1.2) |
| `tls/lib/handshake_rules.mdk` | the rules RFC 8446 sets on each server message given what was offered, `Offer`, the offer read back from the ClientHello that was sent, `helloVersion`, the seam that settles a ServerHello's version, `Reason` (one constructor per class of refusal, and a `12` form where a TLS 1.2 text differs) with its `Display`, and `alertFor` and `certificateAlert`, the alert of each |
| `tls/lib/handshake_rules12.mdk` | the rules the TLS 1.2 subset sets on a ServerHello, a Certificate and a ServerKeyExchange, against the `Offer`; `keyExchangeAlgorithm` reads the key type of a suite from the suite table |
| `tls/lib/engine.mdk` | the client as a pure state machine, with the states of both versions: `start`, `step`, `Config` (with `minimumVersion`, `ciphers`, `groups` and `alpnProtocols`), `EngineLimits`, `Input`, `Output` (design § 4.1), `Negotiated`, and the `Display` of `Ending` |
| `tls/lib/drive.mdk` | what a driver does with the engine's outputs, shared by both drivers and the test kit: `TlsError` with its `Display`, `ConnectOptions` (with `minimumVersion` and `alpnProtocols`) and `defaultConnectOptions`, `endingError`, the loop `driveUntil`, and the session's standing (`Phase`, `held`) |
| `tls/shell/client.mdk` | the blocking driver over `net`: `Session`, `connect`, `connectWith`, `send`, `recv`, `close`, `negotiated`, `withSession` |
| `tls/shell/client_async.mdk` | the non-blocking driver over `net_async`: `AsyncSession` and the same operations but `withSession`, as `Async` values |
| `tls/examples/get.mdk`, `tls/examples/get.manifest.toml` | an example that GETs `https://example.com/` through `systemRoots` and `connectWith`, offering `http/1.1`, and prints the status line, and the manifest `medaka manifest` prints for it |
| `tls/testkit/{rfc8448,rfc8446,build,codec}.mdk` | the loader of RFC 8448's labelled blocks and records, the Appendix B token check, the builder of test bytes, the refusal helpers |
| `tls/testkit/schedule_trace.mdk` | the steps, messages and transcript points of RFC 8448 as the schedule and transcript tests read them |
| `tls/testkit/recorded.mdk` | the reader and checker of `tls/test/RECORDED.toml` |
| `tls/testkit/loopback.mdk` | the straight-line test client over a transport, its key-log grading and the codec of a recording |
| `tls/testkit/authority.mdk` | the test certificate authority for `openssl s_server`: a root, an intermediate and a leaf for `localhost`, made with the `openssl` tool, and a maker for each chain a client must judge (`CertCase`, `allCases`) |
| `tls/testkit/openssl_server.mdk` | starts `openssl s_server` for a test, with the chain of `authority.mdk` and the options a `ServerSetup` names (the version it speaks, its suites and signature algorithms, ALPN names, extended_master_secret, and a standard input it holds open), and stops it when the body returns, whatever it returns (not after a panic: "Not claimed"); `Launch` and `withLaunch`, the bracket that starts and stops a program that prints its `ACCEPT host:port` line (`openssl s_server`, `python3`); `verifyingClient`, the run of `openssl s_client` and `fatalAlertsRead`, the alerts a server's `-msg` log shows |
| `tls/testkit/live.mdk` | what the live tests of the two drivers share: the store of a server's anchor, the helpers of a line-echoing server, the shape of a handshake, a session after a fatal alert, distinct client randoms and the deadline judgement |
| `tls/testkit/tls_peer.mdk`, `tls/testkit/tls_peer.py` | a Python TLS peer that writes the bytes and the timing a test chooses (modes in the docstring of the script), started through the bracket |
| `tls/testkit/slow_peer.py` | a Python peer that speaks no TLS: `silent`, `drip`, `vanish` and `fragments`, for the bounds of both drivers |
| `x509/testkit/fixtures.mdk` | the vendored bundle's path and DER certificates, which the tests of the trust store and `hostile_socket_test.mdk` read |
| `tls/testkit/engine_run.mdk` | drives an engine over a transport, live or replayed: `runEngine`, `runOver`, `replayTransport` |
| `tls/testkit/engine_session.mdk`, `tls/testkit/engine_fixture.mdk` | the values an engine starts from, read out of a recording with no file or process behind them; the session of the loopback fixture, which reads its file; and the pins, the one home of the offers a recording was made under: `pinnedConfig` and `pinnedHello` (the floor `Tls13`, `[ChaCha20Poly1305]` and `pinnedGroups`, `[X25519]`), `recorded12Config` and `startedRecorded12` (the default floor, `[ChaCha20Poly1305]` and `[X25519]`), `defaultAeadsConfig` and `startedDefaultAeads` (the default floor and AEADs and `[X25519]`) for the AES sessions, and `defaultGroupsConfig` (the pin of the floor and the AEAD with the default groups); and `withRecordedTail`, which gives a recording of 96 bytes of entropy the fixed 64-byte tail of its P-256 candidates |
| `tls/testkit/scripted_peer.mdk` | a recorded session's server stream as messages per key epoch, mutated at the message level and sealed again; and the TLS 1.2 opening of a server's flight, the secrets the engine derives from its entropy and the two hellos, the master secret of a key log line, and records sealed or opened under those secrets, with the AEAD the suite of the peer's ServerHello names in the suite table (`peerAead`) |
| `tls/testkit/refusal.mdk` | the engine driven over the inputs a test gives it, the plaintext hellos of a hostile server, and `refusal`, the combinator the refusal rows of `alert_classes_test.mdk` and `hostile_peer_test.mdk` run |
| `tls/testkit/record_loopback.mdk` | the recorder of the straight-line client: runs one live session and writes `tls/test/recorded/openssl_session.json` |
| `tls/testkit/record_engine.mdk` | the live sessions of the engine against `openssl s_server`, their grading, and the recorder that writes `tls/test/recorded/engine_sessions.json`, `engine_sessions12.json` for the TLS 1.2 rows when `MEDAKA_RECORD=tls12`, or `engine_sessions_aes.json` for the AES-128-GCM rows when `MEDAKA_RECORD=aes`, `engine_sessions_p256.json` for the rows against a server of P-256 alone when `MEDAKA_RECORD=p256`, or `engine_sessions12_p256.json` for the TLS 1.2 rows of P-256 when `MEDAKA_RECORD=p256_12`; the rows of each carry the offer they were made under (ChaCha20-Poly1305 alone, the default, or AES-128-GCM alone, and the groups) |
| `tls/testkit/vector_rows.mdk` | what the two record-protection tests share: the JSON row accessors, `loadRows`, the content pattern of a row and its type codes |
| `tls/testkit/gen/record_vectors.py` | the generator of `tls/test/recorded/record_vectors.json` |
| `tls/testkit/gen/openssl_client_alerts.py` | the generator of `tls/test/recorded/openssl_client_alerts.json` |
| `tls/testkit/gen/record_vectors12.py` | the generator of `tls/test/recorded/record_vectors12.json` |
| `tls/testkit/gen/record_vectors_gcm.py` | the generator of `tls/test/recorded/record_vectors_gcm.json`: AES-128-GCM records of both versions, with Python `cryptography`'s AESGCM, which is OpenSSL's AES-GCM and so not independent of the interop peer |
| `tls/testkit/gen/openssl_client_alerts12.py` | the generator of `tls/test/recorded/openssl_client_alerts12.json` |
| `tls/testkit/gen/openssl_client_alerts_p256.py`, `tls/testkit/gen/openssl_client_alerts12_p256.py`, `tls/testkit/gen/p256_points.py` | the generators of `tls/test/recorded/openssl_client_alerts_p256.json` and `openssl_client_alerts12_p256.json` (the verdicts of `openssl s_client -groups X25519:P-256` for the P-256 deviations), and the P-256 points both make, with Python `cryptography` |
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
s_server` that complete, recorded by `tls/testkit/record_engine.mdk`.
`engine_sessions12.json` holds the TLS 1.2 sessions (an RSA leaf, the key
exchange signed with RSASSA-PSS and with PKCS #1 v1.5), recorded by the same
recorder under `MEDAKA_RECORD=tls12`: the client's bytes are the engine's own,
so no Python script could write them. `record_vectors12.json` is made by
`tls/testkit/gen/record_vectors12.py` with Python `cryptography`'s
ChaCha20-Poly1305, reading no entropy. `record_vectors_gcm.json` is made by
`tls/testkit/gen/record_vectors_gcm.py` with Python `cryptography`'s AESGCM and
its HKDF-Expand, reading no entropy; that AES-GCM is OpenSSL's, the interop
peer's library, so the file holds the records to a second implementation and
not to an independent one, and its `RECORDED.toml` row says so.
`engine_sessions_aes.json` holds sessions of the engine against `openssl
s_server` under the default offer, where the server takes AES-128-GCM (a TLS 1.3
session with a P-256 leaf, one with an RSA-2048 leaf and a TLS 1.2 session with
an RSA-2048 leaf), recorded by `record_engine.mdk` under `MEDAKA_RECORD=aes`.
`engine_sessions_p256.json` holds two TLS 1.3 sessions against `openssl
s_server -groups P-256` that complete after a HelloRetryRequest for P-256
(`MEDAKA_RECORD=p256`), and `engine_sessions12_p256.json` three TLS 1.2
sessions against `s_server -tls1_2 -groups P-256` (`MEDAKA_RECORD=p256_12`);
each holds 160 bytes of entropy, where the files before them hold 96, and each
has a `RECORDED.toml` row. A
recorded session holds the host, the time, the DER of the anchor (the root of
the test authority, made anew for each recording; no key of it is committed), the
entropy, every byte each side sent, the server's key log and the plaintext
delivered, so a test replays it offline. `openssl_client_alerts.json` is made
by `tls/testkit/gen/openssl_client_alerts.py`: for each deviation of a
ServerHello or a HelloRetryRequest it records the verdict of `openssl
s_client`: an alert, a wait, a close or a second ClientHello.
`openssl_client_alerts12.json`, made by `tls/testkit/gen/openssl_client_alerts12.py`
from the recorded TLS 1.2 ClientHello, holds that verdict for each deviation of
a TLS 1.2 server's flight. `openssl_client_alerts_p256.json` and
`openssl_client_alerts12_p256.json` hold it for the deviations of a group retry
and of a TLS 1.2 ServerKeyExchange naming P-256, under an offer of
`-groups X25519:P-256` ("The P-256 deviation rows"). None is in `VECTORS.toml`, whose rows each name an upstream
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
`encrypt`, `block`), no audited bit, no constructor of a
`Prk`, an `AeadKey`, a `TrafficKey` or a nonce from bytes (`keyShareOf` and
`peerShareOf` of `xcrypto.lib.key_share`, which make a key share and a checked
peer share, are listed; `trafficKeyFromBytes`, `aesKeyFromBytes`,
`gcmKeyFromBytes` and `hashKeyFromBytes` are not), no `...Matches` verdict of a
secret but `serverFinishedMatches`, none of `lib.prf`'s `masterOfShared`,
`masterCheck`, `masterMatches` and `serverFinishedCheck`, none of
`lib.{chacha20, poly1305, words, field25519, x25519, field_p256, p256, aes, ghash, aes_gcm}`,
and of `lib.key_share` neither `shared`, `sharedCheck` nor `sharedSecretBytes`:
`agree` is the one route from a key share and a peer share to a secret that
`tls/lib` may take, and it is the one place the exchange is declassified. The record
key and the cipher choice come through `xcrypto.lib.aead`, whose listed names
are `Aead`, `TrafficKey`, `aeadOf`, `keyLength`, `seal` and `open`, and through
`expandTrafficKey` and `explicitNonce` of `xcrypto.lib.derive`. The real-tree test reads the compiler's parse of every `tls/lib`
module and counts the imports it judged, so a fence over nothing is red.

`mac` is on the list for one module, `lib/key_schedule.mdk` (`importerAllow`, in
`tls/test/boundary_test.mdk`), and is refused from every other `tls/lib`
module; so is `clientVerifyData` of `xcrypto.lib.prf`, for `lib/engine.mdk`
alone, which returns the 12 bytes of a TLS 1.2 Finished to send. `mac` returns
the tag of a message as `Bytes`;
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
the path search, an `EngineLimits`, the `minimumVersion` (`Tls12` or `Tls13`),
the `ciphers` (a list of AEADs in order of preference), the `groups` (a list of
groups in order of preference) and the `alpnProtocols`;
`configFor anchors` takes x509's `defaultLimits` and `defaultEngineLimits`, the
floor `Tls12`, `[ChaCha20Poly1305, Aes128Gcm]`, `[X25519, Secp256r1]` and no
ALPN names. The ClientHello is a function of the floor, the AEADs, the groups
and the names: the floor
`Tls13` with `[ChaCha20Poly1305]`, `[X25519]` and no names is the ClientHello of a client
that speaks TLS 1.3, ChaCha20-Poly1305 and X25519 alone, byte for byte (the pin), and
the floor `Tls12` offers both versions. A list names each AEAD's suites in the
order given and offers a repeated AEAD once; an empty list leaves no suite to
offer, and `start` ends `Closed (HelloUnwritable _)` with nothing transmitted.
A list of groups follows the same rule: each group is listed once, at its first
place, the first is the one the first ClientHello shares, and an empty list ends
`start` the same way.
The default offer is ChaCha20-Poly1305 first in each version, so a server that
takes the client's order is meant to choose it, and one that takes its own may
choose AES-128-GCM. Only OpenSSL 3.5.7 under TLS 1.3 is held to the outcome
0x1303 by a row, with a list that puts ChaCha20-Poly1305 first (the live row of
the claims table); the order a server follows is held by no row, and the other
servers, and TLS 1.2, are not held ("Not claimed").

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
| `Established negotiated` | the handshake is done: the version, the suite, the group, the scheme the server signed with (its CertificateVerify, or its ServerKeyExchange), the validated path, whether the server retried (never under TLS 1.2), whether it asked for a certificate, and the ALPN protocol it selected, if any |
| `PeerClosed` | the peer's close_notify: the engine reads nothing more |
| `Unsent input` | a `Send` or an `UpdateKeys` that came after our close_notify: nothing of it was sent and the engine is as it was |
| `UnsupportedInput input` | an input the version of the connection has no message for, an `UpdateKeys` under TLS 1.2: nothing was sent and the engine is as it was |
| `Closed ending` | the connection is over: `Shutdown`, `Canceled`, `AlertSent description reason`, `AlertReceived alert` or `HelloUnwritable e`, a configuration no ClientHello can be written from, found at `start` with nothing transmitted and no alert sent |

The states are one private sum, one constructor for each point where the client
waits. Under TLS 1.3 (RFC 8446 Appendix A.1), for the ServerHello, the
EncryptedExtensions, a Certificate or a CertificateRequest, the Certificate
that follows a request, the CertificateVerify and the Finished. Under TLS 1.2
(RFC 5246 § 7.3, § 7.4), for the Certificate, the ServerKeyExchange, a
CertificateRequest or the ServerHelloDone, the ServerHelloDone after a request,
and, with the client's flight sent, the server's change_cipher_spec and then its
Finished. Then connected, write side closed, read side closed and ended. A state
of TLS 1.3 and the wait for the ServerHello read `lib/messages.mdk`, a state of
TLS 1.2 reads `lib/messages12.mdk`, and each key direction is a `Protection` or
a `Protection12`. A message that no state's rule takes lands on the arm that
refuses it as unexpected_message.

**A refusal.** The engine transmits one fatal alert, protected under the
client's write keys of the moment (a plaintext record while no ServerHello has
been accepted, unless the alert cannot be sealed, a sequence number at its
limit, when only `Closed` is given), and then `Closed (AlertSent d reason)`. After that every input
gives `[Closed e]` and nothing is transmitted. After our own close_notify the
ending is the same but no alert is transmitted (RFC 8446 § 6.1). A
configuration no ClientHello can be written from (an ALPN name the codec cannot
carry, a list that makes the hello over one record) is not a refusal of the
peer's: `start` gives `[Closed (HelloUnwritable e)]` and transmits nothing, since
no peer has seen a byte.

**An alert received** before `Established`, of any kind, gives `Closed
(AlertReceived a)` and transmits nothing. After `Established`, a close_notify gives
`PeerClosed` and every later byte is ignored; a user_canceled is dropped; any
other alert ends the connection as above.

**Before `Established`** `Send` and `UpdateKeys` are held and done, in order,
after the client Finished under TLS 1.3, and under TLS 1.2 only after the
server's Finished has verified: no data goes before the server is authenticated. `Close` sends user_canceled and then close_notify and
ends `Closed Canceled`. A change_cipher_spec of the single byte `01` is dropped
before the ServerHello and, under TLS 1.3, after it (the recorded flight holds
one), at most `maxDroppedCcs` in all. Under TLS 1.3 the engine sends none; under
TLS 1.2 it sends its own in the clear, and reads the server's once (below).

**After `Established`**

Under TLS 1.2 a KeyUpdate and a NewSessionTicket are unexpected_message and a
HelloRequest is answered by one no_renegotiation warning (below). Under TLS 1.3:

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

- *ServerHello* (`serverHelloRule`). Under the floor `Tls13`, no
  supported_versions is protocol_version whatever else the hello holds, unless
  its extension block cannot be read; under the floor `Tls12` a hello with none
  goes to the seam below. A legacy_version of 0x0300 is protocol_version; with
  supported_versions another value is ignored. The selected version, which must
  be 0x0304 and nothing else, the suite, which must be one the offer carried
  and the suite table names for TLS 1.3 (0x1301 only when AES-128-GCM was
  offered), and whose AEAD the engine takes its record keys for, the session id echo and the group must be what was offered (the group must be one a share was sent for), and the key
  share must be one that group accepts (X25519: 32 bytes, and not a secret of zero; P-256: the 65-byte uncompressed point of RFC 8446 § 4.2.8.2, with both coordinates below p, on the curve). An extension must be one that was offered
  and that § 4.2 lets the message hold; a key_share is required. A hello that
  holds supported_versions and whose random ends in a downgrade sentinel is
  accepted: the sentinel binds a server that settles on TLS 1.2 or below.
- *HelloRetryRequest* (`retryRule`). It must hold supported_versions and have a
  legacy_version of 0x0303, and its suite must be one that was offered. It
  must ask for something: a key_share naming a group the ClientHello listed and
  did not share, a cookie, or both (RFC 8446 § 4.1.4, § 4.2.8, read from the
  vendored text). A group already shared is `GroupAlreadyShared`, one the offer
  did not list is `GroupNotOffered`, and a retry that asks for neither a group
  nor a cookie changes nothing and is `RetryChangesNothing`, each
  illegal_parameter. Under the pin, which lists and shares X25519 alone, every
  key_share is refused: x25519 is `GroupAlreadyShared` and any other group
  `GroupNotOffered`. The second ClientHello is the first with its key_share
  replaced by one entry for the group asked for, when a group was asked for, and
  with the cookie extension added, when a cookie was sent, in a record of
  version 0x0303, and the transcript begins with the synthetic `message_hash`.
  A second HelloRetryRequest is unexpected_message, and a ServerHello after one
  must hold the suite the retry selected and, when the retry asked for a group,
  that group (`GroupChangedAfterRetry`, illegal_parameter, § 4.2.8).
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

**The version is settled at the ServerHello** (`helloVersion` of
`lib/handshake_rules.mdk`, the seam), before either version's rules read the
hello.

- A ServerHello that holds supported_versions selects 0x0304 and nothing else
  (RFC 8446 § 4.2.1; illegal_parameter otherwise), and is judged by the rules
  above.
- One that holds none is, under the floor `Tls13`, `VersionMissing` as ever.
  Under the floor `Tls12` its legacy_version must be 0x0303 (a lower value, or
  a higher one, is protocol_version, and 0x0300 keeps its own refusal) and its
  random must not end in either downgrade sentinel of RFC 8446 § 4.1.3
  (illegal_parameter). It is then a TLS 1.2 ServerHello and is judged by
  `lib/handshake_rules12.mdk`. A TLS 1.2 ServerHello with no extension block
  at all is read as holding an empty one, as RFC 5246 § 7.4.1.3 has it, so it
  is refused for the extension it lacks (handshake_failure) and not as
  malformed; under the floor `Tls13`, and after a HelloRetryRequest, a hello
  with no block stays decode_error.
- A HelloRetryRequest is TLS 1.3's.
- hello_request, server_key_exchange, server_hello_done and client_key_exchange
  are unexpected_message at their header before a ServerHello and in every
  TLS 1.3 state, whatever their length, and decode_error over their bound in a
  TLS 1.2 state (`WireTypes`).

**TLS 1.2.** The rules of `lib/handshake_rules12.mdk` judge what a TLS 1.2
server sends against the offer read back from the ClientHello.

- *ServerHello* (`serverHelloRule12`). One of the TLS 1.2 suites the hello
  carried and the suite table names for TLS 1.2, whose AEAD the engine takes
  its key block for (those of both AEADs under the default offer, those of
  ChaCha20-Poly1305 alone under the pin); the null compression method; a session id that is not the one offered, since
  an echo would resume a session this client never holds; only extensions that
  were offered and that this subset takes (server_name, which must be empty,
  ec_point_formats, which must hold uncompressed, ALPN, which must be exactly one
  name offered, extended_master_secret and renegotiation_info). The last two are
  required: a ServerHello without extended_master_secret, without
  renegotiation_info or with a renegotiated_connection that is not empty is
  handshake_failure.
- *Certificate* (`certificateRule12`). The bound, the entries and the path are
  TLS 1.3's rules (`countedCertificates`, `certifiedPath`); a TLS 1.2
  Certificate has no context and no entry extensions.
- *ServerKeyExchange* (`keyExchangeRule`). A named curve (an explicit one is
  illegal_parameter); a group the ClientHello listed and the group table names,
  X25519 or secp256r1 (any other, and any group the offer did not list, is
  handshake_failure, `KeyExchangeGroupRefused`, whose text says the group was not
  listed and cites RFC 8422 § 5.4, from memory); a point that group's checks
  accept, judged before the scheme and the signature (X25519: 32 bytes; P-256:
  the 65-byte uncompressed point, in range and on the curve, every other form
  illegal_parameter, a compressed or hybrid point included: a departure, below); a scheme that was offered and is of the suite's key type,
  ECDSA for 0xCCA9 and 0xC02B, RSASSA-PSS or RSASSA-PKCS1-v1_5 for 0xCCA8 and
  0xC02F, as the suite table says (RSASSA-PKCS1-v1_5
  signs a TLS 1.2 ServerKeyExchange and never a TLS 1.3 CertificateVerify); and a
  signature that x509 verifies over the client random, the server random and
  `ServerECDHParams` as sent. An ECDSA signature keeps x509's rule that the hash
  is the curve's ("Not claimed").
- *CertificateRequest.* A well-formed one is answered with an empty
  Certificate, ahead of the ClientKeyExchange.
- *The client's flight*, at the ServerHelloDone: the empty Certificate when asked
  for, a ClientKeyExchange that carries the public share of the key of the group the
  ServerKeyExchange named (the key of the hello's share for X25519; for P-256 the
  first candidate in range of the entropy already drawn, made into a key at this
  point, 65 bytes; no second draw of entropy), a change_cipher_spec
  in the clear, and a Finished sealed under the client write keys. The master
  secret is `xcrypto.lib.prf.masterSecret` of the secret `agree` makes, over the hash through the
  ClientKeyExchange (RFC 7627); the client's verify data is over the same hash
  and the server's over the hash through the client's Finished.
- *The server's end.* Its change_cipher_spec is read once, after our Finished,
  on a record boundary, as the single byte 01; it turns the read keys on and is
  not counted with those dropped before the ServerHello. Its Finished is checked
  with `serverFinishedMatches` (decrypt_error when it does not match). The write
  keys turn on at our change_cipher_spec and the read keys at the server's, once
  each, and each sequence number starts at 0.
- *Order.* In each state only the messages RFC 5246 § 7.3 allows next are
  taken; any other, and any record of another type, is unexpected_message and
  then silence.
- *HelloRequest.* After the handshake each is answered by one warning
  no_renegotiation, and the session goes on; the answers are counted against
  `maxPostHandshakeRun`, and one more than the bound is unexpected_message.
  During the handshake a HelloRequest is unexpected_message, where RFC 5246
  § 7.4.1.1 (from memory) has it ignored (a named departure).
- *Not done.* No resumption (an echoed session id and a session ticket are
  refused), no renegotiation, no key update: `UpdateKeys` gives
  `UnsupportedInput`.

**The `12` forms.** A `Reason` made in a TLS 1.2 state cites TLS 1.2's clause,
not RFC 8446's. Where the text differs there is a second constructor with the
suffix `12`, and the engine, which knows the version of the state it refuses in,
turns the first into the second (`reasonUnder`): `CodecRefused12`,
`CertificateListEmpty12` and `FinishedRefused12` of `Reason`, `MessageArrived12`,
`RecordArrived12` and `HandshakeInterleaved12` of `Arrival`, and `ShareRefused12`
of `Mismatch`. A `12` form has its twin's alert. A caller that matches the TLS
1.3 form on a TLS 1.2 session misses it: `LocalRefusal _ FinishedRefused _` does
not match `FinishedRefused12`, and `OutOfState (MessageArrived _)` does not match
`OutOfState (MessageArrived12 _)`. A refusal made before the ServerHello settles
the version keeps the TLS 1.3 form and its text, under every floor, and so do
the `Ending` texts of a TLS 1.2 connection ("Not claimed").

**The alert table.** Every refusal is a `Reason` of `lib/handshake_rules.mdk`,
and `alertFor` names its alert; a `PathRefusal` of x509 goes through
`certificateAlert`. Neither has a `_` arm, and neither has `protectionAlert`, which names internal_error for the refusals that are the engine's own. `alertOf` of `lib/codec_error.mdk` and
`protectionAlert` of `lib/record_protection.mdk` name the alerts of the codec's
and the protection's refusals. A row is a class; "Not claimed" lists the classes
no engine test names an input for. A `Reason` that has a `12` form is that form
under TLS 1.2, with the same alert. A configuration no ClientHello can be written
from sends no alert and is the ending `HelloUnwritable`.

| Class | Alert | Reason |
|---|---|---|
| a syntax error: a field cut short, a length out of range, a partial element, trailing bytes, an empty record, a message over its bound | decode_error | `CodecRefused` |
| a forbidden value (a compression method other than 0, a KeyUpdate value other than 0 or 1) or a duplicate extension | illegal_parameter | `CodecRefused` |
| an unassigned record type, a change_cipher_spec payload other than `01`, an unassigned handshake type | unexpected_message | `CodecRefused` |
| a record or an inner plaintext over its limit | record_overflow | `CodecRefused`, `RecordRefused` |
| a tag that does not verify, a ciphertext too short to hold one | bad_record_mac | `RecordRefused` |
| an all-zero inner plaintext, an inner type that is change_cipher_spec or unassigned, an empty handshake or alert content, an outer type other than application_data | unexpected_message | `RecordRefused` |
| a failure that is the engine's own (an unencodable value, a sequence number at its limit, the usage limit of AES-128-GCM, `AeadLimitReached`, and an input the AEAD refused, `AeadRefused`) | internal_error | `CodecRefused`, `RecordRefused` |
| a message, a record type or a change_cipher_spec the state does not allow; a key change not aligned with a record end; a handshake message interleaved with another record type; a second HelloRetryRequest; any post-handshake message but a ticket and a KeyUpdate; under TLS 1.2, any message or record RFC 5246 § 7.3 does not allow next, a HelloRequest before the handshake is done included | unexpected_message | `OutOfState` |
| more change_cipher_spec records than `maxDroppedCcs`, or more post-handshake records than `maxPostHandshakeRun` | unexpected_message | `OverBound` |
| a ServerHello without supported_versions under the floor `Tls13` or after a HelloRetryRequest; a legacy_version of 0x0300 in a ServerHello or a HelloRetryRequest | protocol_version | `VersionMissing`, `LegacyVersionObsolete` |
| a HelloRetryRequest whose legacy_version is neither 0x0303 nor 0x0300 | illegal_parameter | `RetryLegacyVersion` |
| a TLS 1.2 ServerHello, with no supported_versions, whose legacy_version is not 0x0303 | protocol_version | `LegacyVersionRefused` |
| a TLS 1.2 ServerHello whose random ends in a downgrade sentinel | illegal_parameter | `DowngradeMarked` |
| a TLS 1.2 ServerHello without extended_master_secret, without renegotiation_info or with one that is not empty; a TLS 1.2 ServerKeyExchange naming a group the ClientHello did not list or the group table does not name | handshake_failure | `RequirementUnmet`, `KeyExchangeGroupRefused` |
| a version, suite, group or session id echo that was not offered; a key share of the wrong length or all zero, or a P-256 point that is compressed, hybrid, off the curve or out of range; a retry that changes nothing, shares a group already shared or names one not offered; another suite after a retry, or another group when the retry asked for one; a CertificateVerify scheme not offered or offered for certificates only; under TLS 1.2, a suite not offered, an echoed session id, an ec_point_formats without uncompressed, an ALPN name not offered, a ServerKeyExchange scheme not of the suite's key type and a ServerKeyExchange point its group refuses | illegal_parameter | `OfferMismatch` |
| an offered extension in a message that may not hold it | illegal_parameter | `ExtensionMisplaced` |
| an extension that was not offered, in a ServerHello, a HelloRetryRequest, an EncryptedExtensions or a certificate entry | unsupported_extension | `ExtensionNotOffered` |
| a key_share missing from a ServerHello, supported_versions from a HelloRetryRequest, signature_algorithms from a CertificateRequest | missing_extension | `ExtensionMissing` |
| a certificate_request_context that is not empty, in a CertificateRequest or a Certificate | illegal_parameter | `ContextNotEmpty` |
| an empty certificate_list; a certificate x509 cannot read | decode_error | `CertificateListEmpty`, `CertificateUnreadable` |
| more certificates than `maxCertificates` | bad_certificate | `TooManyCertificates` |
| a path x509 refuses: a validity, no issuer, an algorithm, key or usage the policy refuses, the rest | certificate_expired, unknown_ca, unsupported_certificate, bad_certificate | `PathRefused`, by `certificateAlert` |
| a CertificateVerify scheme that does not fit the leaf's key | illegal_parameter | `SignatureRefused` |
| a CertificateVerify signature that does not verify | decrypt_error | `SignatureRefused` |
| a ServerKeyExchange signature that does not verify, a scheme that does not fit the leaf's key, or a key the policy refuses | decrypt_error, illegal_parameter, unsupported_certificate (as for a CertificateVerify) | `KeyExchangeRefused`, by `signatureAlert` |
| a key the policy refuses, in the leaf | unsupported_certificate | `SignatureRefused` |
| a Finished that does not match | decrypt_error | `FinishedRefused` |
| an alert received | none sent: `Closed (AlertReceived a)` | |

**The usage limit of AES-128-GCM.** A `Protection` or a `Protection12` whose key
is AES-128-GCM refuses the record at sequence number 2^24 (`gcmRecordLimit`),
whether it is to be sealed or opened, under TLS 1.3 and under TLS 1.2: the
refusal is `RecordRefused (AeadLimitReached n)` and its alert internal_error;
the record at 2^24 - 1 is made and read. RFC 8446 § 5.5 says up to 2^24.5
full-size records of AES-GCM may be encrypted on a given connection, a limit it
states for TLS 1.3; this client stops below that number under TLS 1.3, and keeps
the same number under TLS 1.2 as its own policy, which the text of
`AeadLimitReached` says in so many words and which cites no TLS 1.2 clause. A
`KeyUpdate` keeps the AEAD and resets the count under TLS 1.3 (RFC 8446 § 7.2);
the engine sends none by itself at the limit, so the connection ends. The text
of `AeadRefused` names no cipher. ChaCha20-Poly1305 is not held to this number
and keeps `sequenceLimit` ("Not claimed").

**Limits.** The fields of `EngineLimits` are bounds, and `defaultEngineLimits` holds
their values. `maxCertificates` bounds the certificates of the server's list.
`maxDroppedCcs` bounds the change_cipher_spec records dropped in all.
`maxPostHandshakeRun` bounds the post-handshake records counted since the last
application record that holds data: NewSessionTickets, KeyUpdates and
user_canceled alerts, and under TLS 1.2 HelloRequests. An empty application record neither counts nor ends the
run. A bound below zero reads as zero. The path search is bounded by x509's
`Limits`; the codec bounds a record (2^14 bytes of plaintext, 2^14 + 256 of
ciphertext) and a handshake message (2^16 bytes of body, 2^18 for a Certificate; a TLS 1.2
ServerKeyExchange is bounded by the params of a 65-byte point, the largest a
listed group sends, and a signature of an 8192-bit RSA key, 1097 bytes in all, and a ClientKeyExchange by a point of 255 bytes). The
record limits are `lib/record.mdk`'s under both versions: a TLS 1.2 handshake
or alert record whose plaintext is over 2^14 - 16 bytes is record_overflow
before it is opened, where RFC 5246 § 6.2.3 would allow more. A
ChaCha20-Poly1305 record of TLS 1.2 is its plaintext and 16 bytes, an
AES-128-GCM record its plaintext and 24 (8 explicit nonce bytes and the tag), and a
handshake or alert record that large is one this subset never needs.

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
| `BadOptions refusal` | a field of `ConnectOptions` that no connection can use: a `readChunk`, `readBudget` or `operationTimeout` out of range, or ALPN names the extension's bounds refuse |
| `NotStarted error` | the engine could not write a ClientHello from the options (`HelloUnwritable`): nothing was sent and no alert went to the peer; the call is made after the dial, since a list that fits the extension but not one ClientHello record passes `BadOptions` |

`Display` of `TlsError` names the value at fault and, but for `TransportFailed`,
which gives the host's message alone, what to do. A refused
certificate names the remedy of its refusal's class: the host name for a name
refusal, the trust store for a missing issuer, the certificate's dates or this
machine's clock for a validity, and the server's chain for the rest. The text of
a fault of the peer's ends with what to do. `Display` of `Reason` names the
value or the clause of the version's RFC: RFC 8446 under TLS 1.3 and before a
ServerHello settles the version, RFC 5246 or RFC 8422 under TLS 1.2 (the `12`
forms). `Display` of `Ending` names RFC 8446 whichever version the connection
spoke ("Not claimed"). No text holds the bytes of a key, and no payload does.

### Options and bounds

`connect` takes `defaultConnectOptions`; `connectWith` takes a `ConnectOptions`
and refuses a field no connection can use as `BadOptions`, before it dials: a
`readChunk` or `readBudget` below one, an `operationTimeout` that is not
positive (zero would mean no bound at the socket), and `alpnProtocols` names
that the extension's bounds refuse (an empty name, a name over 255 bytes, a
list the extension's data cannot hold). A list that fits the extension but not
one ClientHello record is not refused there: it opens the socket, sends nothing,
and ends `NotStarted`.

| Field | Bounds |
|---|---|
| `handshakeDeadline` | the handshake. Each receive and each send of it is the lesser of `operationTimeout` and what is left, never zero. A silent server is `DeadlinePassed` only when `operationTimeout` is not below `handshakeDeadline`; below it the first wait that expires is `TransportFailed`. The blocking driver's deadline starts when the TCP connection is open; the non-blocking driver's covers the dial, which waits the whole `handshakeDeadline` after the DNS lookup, not `operationTimeout` |
| `operationTimeout` | each socket wait after the handshake: a receive, and a write of one record |
| `readChunk` | the bytes one receive asks for |
| `readBudget` | the bytes the handshake may read in all, and the bytes each `recv` reads before a record of data completes: it is compared before each receive, so a call reads less than `readBudget` plus one `readChunk` |
| `pathBounds` | x509's `Limits` for the path search |
| `engineBounds` | the engine's `EngineLimits` |

Two fields are not bounds. `minimumVersion` is the lowest version the offer
names: `Tls12`, the default, offers TLS 1.3 and TLS 1.2, and `Tls13` offers
TLS 1.3 alone and pins the connection to it (a server that speaks TLS 1.2 alone
then ends the connection with protocol_version). `alpnProtocols` are the ALPN
names offered, none by default; the one the server answers is in `negotiated`.
The values are those of `defaultConnectOptions`, which reads the two from
`configFor`, `defaultLimits` and `defaultEngineLimits`. A call after the handshake is bounded per operation, not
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

### The TLS 1.2 deviation rows

`hostile_peer_test.mdk` holds each deviation of a TLS 1.2 server's flight to the
verdict of `openssl s_client` on the same recipe, field for field (the random,
the session id, the certificate and the signature differ, since each side
signs for its own client; `openssl_client_alerts12.json`, made by
`tls/testkit/gen/openssl_client_alerts12.py`, holds `s_client`'s). A row either
holds the two equal or names the departure, and fails if OpenSSL ever gives this
client's verdict. No row has this client more permissive than `s_client`.

| Deviation | This client | `s_client` | |
|---|---|---|---|
| a well-formed flight | sends its key exchange, change_cipher_spec and Finished | does the same | equal |
| a random ending in a downgrade sentinel | illegal_parameter | illegal_parameter | equal |
| legacy_version 0x0302 | protocol_version | protocol_version | equal |
| no renegotiation_info | handshake_failure | handshake_failure | equal |
| a renegotiation_info that is not empty | handshake_failure | illegal_parameter | departure: the same refusal under another alert (RFC 5746 § 3.4, from memory, says to abort the handshake) |
| no extended_master_secret | handshake_failure | continues | departure: this client requires it (RFC 7627 § 5.2, from memory) |
| the offered session id echoed | illegal_parameter | continues | departure: this client holds no session to resume |
| a session_ticket extension not offered | unsupported_extension | unsupported_extension | equal |
| compression method 1 | illegal_parameter | illegal_parameter | equal |
| a TLS 1.3 suite in a TLS 1.2 hello | illegal_parameter | illegal_parameter | equal |
| a change_cipher_spec after the ServerHello | unexpected_message | unexpected_message | equal |
| a ServerKeyExchange for secp256r1, under the pin | handshake_failure | illegal_parameter | departure: the pin lists X25519 alone, so secp256r1 is a group the offer did not list; under the default groups it is listed and "The P-256 deviation rows" apply |
| a ServerKeyExchange with an explicit curve | illegal_parameter | illegal_parameter | equal |
| a ServerKeyExchange scheme of the wrong key type | illegal_parameter | illegal_parameter | equal |
| a HelloRequest after the ServerHello | unexpected_message | ignores it | departure: this client refuses it during the handshake (RFC 5246 § 7.4.1.1, from memory, has it ignored) |
| a CertificateStatus that was not offered | unexpected_message | unexpected_message | equal |

A departure the table does not hold, with no row: an alert or application_data
record between the fragments of one handshake message, which RFC 5246 § 6.2.1
(from memory) allows and the engine refuses (`HandshakeInterleaved12`), and the hash-of-curve
rule for ECDSA ("Not claimed").

### The P-256 deviation rows

`hostile_peer_test.mdk` holds a group retry, and a TLS 1.2 ServerKeyExchange
naming P-256, to the verdict of `openssl s_client -groups X25519:P-256` on the
same recipe: `openssl_client_alerts_p256.json`, made by
`tls/testkit/gen/openssl_client_alerts_p256.py` from the recorded TLS 1.3
P-256 session, and `openssl_client_alerts12_p256.json`, made by
`tls/testkit/gen/openssl_client_alerts12_p256.py` from the recorded TLS 1.2 one.
Both import `tls/testkit/gen/p256_points.py`, which makes the P-256 points with
Python `cryptography` (OpenSSL 3.5.7's, so not independent of the peer). Under
TLS 1.3 no row departs:

| Deviation | This client | `s_client` | |
|---|---|---|---|
| a retry for secp256r1 | a second ClientHello | a second ClientHello | equal |
| a retry for x25519, which the first hello shares | illegal_parameter | illegal_parameter | equal |
| a retry for secp384r1, which nobody listed | illegal_parameter | illegal_parameter | equal |
| a ServerHello of secp256r1 after the retry | waits for the rest of the flight | waits | equal |
| a second retry | unexpected_message | unexpected_message | equal |
| a ServerHello of x25519 after the retry | illegal_parameter | illegal_parameter | equal |
| a P-256 share that is compressed, off the curve, of 64 bytes, of 66 bytes or with X = p | illegal_parameter | illegal_parameter | equal |

Under TLS 1.2, with the default groups (the pin is the row of the table above):

| Deviation | This client | `s_client` | |
|---|---|---|---|
| a well-formed flight naming secp256r1 | sends its key exchange, change_cipher_spec and Finished | does the same | equal |
| a point off the curve, of 64 bytes, of 66 bytes, or with X = p | illegal_parameter | illegal_parameter | equal |
| a compressed point | illegal_parameter | continues with its flight | departure: RFC 8446 § 4.2.8.2 fixes the uncompressed form and this client holds the TLS 1.2 point to it; RFC 8422 § 5.4 (from memory) lets a TLS 1.2 server send it |
| a hybrid point (06 or 07) | illegal_parameter | continues with its flight | departure: the same clause |
| the single byte 00 | illegal_parameter | internal_error | departure: the same refusal under another alert, as for every point this client refuses |
| a ServerKeyExchange naming secp384r1, which nobody listed | handshake_failure | illegal_parameter | departure: this client has no key for it and says so (the departure of the table above, for a group the offer did not list) |

The four departures are held in the test's table, `departuresNamingGroup`, each
asserted to differ from the fixture's verdict, so a row fails if OpenSSL's
verdict ever becomes this client's. They are not in the JSON, which holds
`s_client`'s verdicts alone, so a regeneration cannot move them. OpenSSL as a
server accepts a compressed or hybrid client point under TLS 1.2 (measured); that
is not a rule of this client.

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
  required (`-Verify 1`) and one with no common group (`-groups P-256`, under the pinned groups), each
  ended by the server's alert. It grades each by the server's exit, its `-msg`
  lines and its key log, and writes `engine_sessions.json` for the rows that
  complete. `engine_live_test.mdk` runs the rows.
- **The deviation fixture** `openssl_client_alerts.json`: for each deviation of a
  ServerHello or HelloRetryRequest, the verdict of `openssl s_client`. The engine
  is held to it, except for the rows that name the clause of RFC 8446 the engine
  follows where `s_client` differs. A fixture name with no recipe in the test is a
  failing row, and so is a recipe with no fixture row. The TLS 1.2 file,
  `openssl_client_alerts12.json`, holds the deviations of a TLS 1.2 server's
  flight to the same rule ("The TLS 1.2 deviation rows").
- **A TLS 1.2 flight.** `engine12_test.mdk` takes the server's flight from a live
  `openssl s_server -tls1_2` session (`testkit/scripted_peer.mdk`) and feeds the
  engine each state's out-of-order messages (RFC 5246 § 7.3), data before the
  server's Finished, a second change_cipher_spec, HelloRequests, an `UpdateKeys`
  and the record limits, each with its alert and silence after it.
- **The live TLS 1.2 rows.** `s_server -tls1_2` with an RSA-2048 leaf (the key
  exchange signed by RSASSA-PSS, and by PKCS #1 v1.5 under `-sigalgs`), a client
  certificate asked for (`-verify 1`), no extended_master_secret (`-no_ems`), a
  suite the client, pinned to ChaCha20-Poly1305 alone, does not offer, ALPN, and a
  HelloRequest (`R` on its input),
  graded by the engine's ending and `Established`, the server's `-msg` lines
  and exit, the data delivered, and the key log's `CLIENT_RANDOM` master secret,
  which `masterMatches` holds equal to the one the engine derived.
- **The recorded TLS 1.2 sessions** (`engine_sessions12.json`, two) replay in
  chunks of 97, of 1 and whole to the client bytes, the plaintext and the
  handshake they hold, the key log's master secret included.
- **The pins.** A recording whose oracle offered ChaCha20-Poly1305 and X25519
  alone is replayed under an engine that offers exactly that, so its bytes stay
  what they were: `pinnedConfig` and `pinnedHello` of `testkit/engine_session.mdk`
  (floor `Tls13`, `[ChaCha20Poly1305]`, groups `pinnedGroups = [X25519]`) for the
  TLS 1.3 files, and `recorded12Config` and `startedRecorded12` (the default
  floor, `[ChaCha20Poly1305]`, `[X25519]`) for `engine_sessions12.json`. A test
  whose title claims a verdict only that offer gives takes the same pin. The
  default offer is the engine's own and carries AES-128-GCM and secp256r1 too.
  A recording of 96 bytes of entropy has no P-256 candidates, so the kit gives
  it one fixed tail (`withRecordedTail`) and an offer of X25519 alone never
  reads it; the five sessions of `engine_sessions_p256.json` and
  `engine_sessions12_p256.json` hold 160 bytes.
- **The recorded AES-128-GCM sessions** (`engine_sessions_aes.json`) replay under
  the default floor and AEADs with X25519 alone (`defaultAeadsConfig`) in chunks of
  97 and of 1 to the client bytes, the plaintext
  and the handshake they hold, naming AES-128-GCM and the suite of their row;
  their key logs are graded (the TLS 1.3 traffic secrets by the straight-line
  client over the same server stream, the TLS 1.2 master secret by
  `masterMatches`). Python `cryptography` is OpenSSL's AES-GCM, so its AES
  records are not an independent oracle; the independent ones are in the table
  of "The AES-128-GCM groups".

## Claims

One row per export group. The test is where it is checked: a file and words
from a test's title, which `--filter` takes. A row says its test passes over the
claim. A claim with no row is not made. The rows below were written for a client
of TLS 1.3 alone that offers ChaCha20-Poly1305 alone, and the replays, the
hostile rows and the alert-class rows among them run under the pin: a test whose
oracle or recording offered TLS 1.3 and ChaCha20-Poly1305 alone, or whose title
claims a verdict only that offer gives, takes `pinnedConfig`, `pinnedHello` or
`startedOf` of `testkit/engine_session.mdk`, which sets the floor `Tls13`,
`ciphers = [ChaCha20Poly1305]` and `groups = [X25519]`. Where a row below says "the one suite", "the
suite" or "ChaCha20-Poly1305" of the engine or the client, it holds under that
pin; the default offer is six suites (the AES-128-GCM groups, below). The groups
of TLS 1.2 and of the new offer follow in a second table, the groups of
AES-128-GCM in a third and the groups of P-256 in a fourth.

| Group | Claim | Test |
|---|---|---|
| `lib/alert.mdk` | Every named description reads back from its code, every byte reads as a description and writes back as itself, and each name and code is a whole token of RFC 8446 Appendix B. | `alert_test.mdk`: "every named description reads back from its code", "every byte read as a description writes back as itself"; `codepoints_test.mdk`: "alert: each description is a whole token of Appendix B" |
| `lib/codec_error.mdk` | Each class of error names the alert RFC 8446 § 6 prescribes, and each error carries the offset of the field it refused. | `codec_error_test.mdk`: "alertOf maps each class to the alert", "errorOffset is each class's first payload" |
| `lib/wire.mdk` (readers) | Numbers read big-endian and refuse a window that ends inside them; a vector's length prefix is as wide as its ceiling needs; its length is checked against its bounds, its element size and its window, and a length past the input is refused before its bytes are copied; offsets are into the original input; `finish` refuses a byte left over; reading takes under 10 times as long at 4 times the size. | `wire_test.mdk`: "uint8, uint16, uint24 and uint32 read big-endian", "prefixWidth is the bytes that hold the ceiling", "a vector <0..32> takes a one-byte length", "refuses 2^24 - 1 on a four-byte input before copying", "a vector of uint16 elements takes whole elements", "a vector inside a vector inside a vector is truncated at its parent's window", "finish takes an empty window", "scaling: a 2^15-element uint16 vector is read in linear time" |
| `lib/wire.mdk` (writers, loops) | A writer refuses a value its field cannot hold and never wraps it; what a writer writes the readers read back; a step of `readEach` that consumes no byte is refused. | `wire_test.mdk`: "the number writers refuse a value their field cannot hold", "vectorBytes writes the prefix the ceiling fixes and refuses", "reading what vectorBytes wrote gives the contents back", "readEach reads one item per step" |
| `lib/record.mdk` | A record is read only when whole; its type and length are judged from the five header bytes (an unassigned type, a length over 2^14 for handshake, alert and change_cipher_spec or over 2^14 + 256 for application_data, a zero-length handshake or alert); `legacy_record_version` is read and kept, never judged; `recordBytes` writes what `nextRecord` reads and refuses what it would refuse; `fragments` cuts at 2^14; an alert payload is two bytes and a change_cipher_spec payload is `01`; the vendored plaintext records are written back byte for byte. | `record_test.mdk`: "no record is whole until its header and its fragment are all there", "an unassigned content type is refused as soon as", "the plaintext limit is 2^14", "the ciphertext limit is 2^14 + 256", "a zero-length handshake or alert record is refused", "legacy_record_version is read and kept, never judged", "what recordBytes writes, nextRecord reads back", "fragments cuts a payload into pieces of at most 2^14 bytes", "an alert payload of other than two bytes is refused", "a change_cipher_spec payload is exactly 01", "the plaintext records are written back byte for byte by recordBytes" |
| `lib/handshake.mdk` | A header whose type is not one of the fourteen (the ten of Appendix B.3 and the four of RFC 5246 that TLS 1.3 dropped) is refused when its four bytes are there; a message over its bound (2^16 bytes of body, 2^18 for a Certificate) is refused when its header is whole; a message is reassembled the same however its bytes were split; `isAligned` is true only when no byte is buffered; `frameBytes` refuses a body over the bound. | `handshake_test.mdk`: "a header whose type is not one of the fourteen", "the bound of each type is 2^16, and 2^18 for Certificate", "a message is whole when its last byte arrives, however the bytes were split", "isAligned is true only when no byte is buffered", "frameBytes writes a body of exactly maxMessage" |
| `lib/extensions.mdk` | A second extension of one type is refused at the second; an extension's data is read inside its block; the typed bodies (server_name, supported_groups, signature_algorithms, supported_versions in both forms, cookie, key_share in three forms) read, write and refuse as their tests' titles say. | `extensions_test.mdk`: "two extensions of one type are refused at the second", "an extension's data is read inside the block", "versionsOffered refuses the selected form 03 04", "a ClientHello key_share is read with its entries in order", "a cookie is read at its floor of one byte" |
| `lib/messages.mdk` | Every arm is written, read back as the same arm and written again to the same bytes; the vector bounds of Appendix B.3 hold with erratum 8423 (a ClientHello's extension block is at least 7 bytes); a ServerHello whose random is SHA-256 of "HelloRetryRequest" is the HelloRetryRequest arm; a Finished is exactly the hash length given; a KeyUpdate is 0 or 1; a frame whose header disagrees with its type or length is refused; every vendored message is read to the arm its header names and written back to its frame's bytes. | `messages_test.mdk`: "a message of every arm is written, read back as the same arm", "a ClientHello's extension block holds 7 bytes at least (erratum 8423)", "a ServerHello whose random is SHA-256(HelloRetryRequest)", "Finished is exactly the hash length", "KeyUpdate is one byte, 0 or 1", "a frame whose header disagrees with its type or its length is refused", "vendored: the messages are read, each to the arm its header names", "every message is rewritten by messageBytes" |
| code points of `lib/` | The content types, handshake types, extension types, groups, signature schemes, cipher suites and `request_update` values the library names are whole tokens or rows of RFC 8446 Appendix B. | `codepoints_test.mdk`: "record: each content type is a whole token", "handshake: each handshake type", "extensions: each extension type", "messages: each cipher suite is a row of the B.4 table" |
| vendored RFCs | RFC 8446 and RFC 8448 are vendored whole; each file is its `VECTORS.toml` row (SHA-256, bytes); a changed byte, an extra file and a missing file are found. | `vector_provenance_test.mdk`: "real tree: every vendored file is its ledger row, no findings", "control (a): one byte changed", "control (b): an extra file with no row", "control (c): a row with no file" |
| test kit | The loader reads every labelled block of RFC 8448 with as many bytes as it states, and each complete record's length field; the Appendix B check finds a name and a value as a whole token; the builder rebuilds the first ServerHello, the Certificates and the whole message blocks byte for byte. | `testkit/rfc8448_test.mdk`: "every labelled block holds as many bytes as it states"; `testkit/rfc8446_test.mdk`: "a name and a value are found as a whole token"; `testkit/build_test.mdk`: "the whole message blocks are rebuilt from their type and body, byte for byte" |
| `lib/transcript.mdk` | The hash is SHA-256 of the messages joined in the order added, and adding a message leaves the earlier transcript as it was. `retryTranscript` turns a transcript of exactly one framed ClientHello into `fe 00 00 20` and its hash, and refuses none, several, a non-ClientHello, and a message that is not a framed ClientHello. The 47 `hash` blocks of RFC 8448 are the transcript hash at the point their step names, section 5's through `retryTranscript`. | `transcript_test.mdk`: "the hash is SHA-256 of the messages joined", "adding a message leaves the earlier transcript", "retryTranscript: a transcript of exactly one ClientHello becomes fe 00 00 20", "a transcript of no message, of several", "a message that is no framed ClientHello is refused", "vendored: all 47 hash blocks" |
| `lib/key_schedule.mdk`: `hkdfLabel` | `hkdfLabel` is the `HkdfLabel` of RFC 8446 § 7.1: a two-byte length, the `tls13 ` prefix, a label up to 249 bytes, a context up to 255 and a length of 0 to 65535, each accepted at its edge and refused one past it. The 101 `info` blocks of RFC 8448 equal it. | `key_schedule_test.mdk`: "hkdfLabel: the encoding of RFC 8446 § 7.1 for the iv label", "hkdfLabel: the bounds of the label, the context and the length", "vendored: all 101 info blocks" |
| `lib/key_schedule.mdk`: the chain | Every `expanded` (59), `iv expanded` (21), `key expanded` at 16 bytes (21), `secret` (15) and `finished` (11) block of RFC 8448 is reproduced, and the chain from the private keys of sections 3, 6 and 7 (X25519, no PSK) reproduces every `secret` block, the server handshake write IV, both application write IVs and both Finished messages. The client handshake write IV and the resumption secret are graded block by block only. Section 4 (it starts from a PSK, which `key_schedule` does not take) and section 5 (it turns to P-256) are graded block by block, not as a chain. Secrets are compared by `prkMatches`, `ivMatches` and `macVerify`, never read out; only the Finished tag, which is public once sent, is read out and compared with `==` in the test. `agree` refuses an all-zero shared secret, and `handshakeSecret` takes the secret `agree` made. | `key_schedule_test.mdk`: "vendored: all 59 expanded blocks", "the 21 iv expanded blocks", "the 21 key expanded blocks", "the 15 secret blocks", "the 11 finished blocks", "the chain from the private keys of sections 3, 6 and 7", "agree: a shared secret that is all zero is refused, the same call with another peer key is not" |
| `lib/key_schedule.mdk`: traffic keys | `writeKey` (of either AEAD), `writeIv`, `finishedKey` and `nextTrafficSecret` agree with `hkdf.expand` of their `hkdfLabel`; that is agreement with the library, not an oracle. RFC 8448 has no 32-byte key and no key update; those two are graded against Python through the record rows below. | `key_schedule_test.mdk`: "writeKey, writeIv, finishedKey and nextTrafficSecret: each agrees with hkdf.expand of its hkdfLabel (agreement, not an oracle)" |
| `lib/key_schedule.mdk`: the Finished | `clientFinished` over the hash through the server Finished is the client Finished of RFC 8448 section 3, and `finishedMatches` holds both Finisheds of that section and not the client's over the hash through the ServerHello. | `key_schedule_test.mdk`: "vendored: the client Finished of section 3 is clientFinished over the hash through the server Finished" |
| `lib/record_protection.mdk`: records | `protect` and `unprotect` agree byte for byte with Python `cryptography`'s ChaCha20-Poly1305 records at generations 0 to 3 (by `traffic upd`), sequence numbers 0, 1, 255, 256, 2^32 - 1, 2^32, 2^48 + 5 and 2^62 - 2, contents of 0, 1, 255 and 2^14 bytes, and paddings of 0, 1, 15 and the largest that fits. `updated` resets the sequence number. Each record takes the next sequence number, and `protect` then `unprotect` is the identity over lengths, paddings and types. | `record_protection_test.mdk`: "rows: the file holds generations 0 to 3", "rows: protect makes every generated record byte for byte", "rows: unprotect reads every generated record back", "rows: updated, after one record per generation, resets the sequence number", "sequence: each record takes the next number", "identity: protect then unprotect returns the type and content" |
| `lib/record_protection.mdk`: refusals | On receipt a tag that does not verify or a ciphertext under 17 bytes is bad_record_mac; an inner plaintext over 2^14 + 1 bytes is record_overflow; an all-zero inner plaintext, an inner type of change_cipher_spec or an unassigned one, a zero-length handshake or alert content, and an outer type other than application_data are unexpected_message. On sending, a content, type byte and padding over 2^14 + 1 bytes, a negative padding, an empty handshake or alert content, and a change_cipher_spec content are refused. A sequence number at `sequenceLimit` (2^62 - 1) is refused in both directions and the one below is made and read. | `record_protection_test.mdk`: "refuse (receive): a tag that does not verify", "a ciphertext under 17 bytes", "an inner plaintext over 2^14 + 1", "an inner plaintext of zeros only", "an inner type of change_cipher_spec or an unassigned one", "a zero-length handshake or alert content", "an outer type other than application_data", "refuse (send): content, type byte and padding over 2^14 + 1", "refuse (send): a negative padding", "refuse (send): a change_cipher_spec content", "limit: the sequence number at sequenceLimit is refused in both directions", "alerts: each refusal asks for the alert of RFC 8446 section 5" |
| `Protection` | A `Protection` has no `==`, `debug`, interpolation, `hash` or `deriving`, and its fields cannot be read, updated, matched or built from outside. An `impl` written in a consumer type-checks, and cannot read a field. | `record_protection_test.mdk`: "must-refuse: ==, debug, interpolation, hash and deriving of a Protection", "must-refuse control" |
| the fence | Every `xcrypto` import of `tls/lib` is a group of listed names, and the fence judged at least one; a name outside the list, a module outside it, an alias, a wildcard, a name import and a bare import are each refused; `mac` is accepted from `lib/key_schedule.mdk` alone, refused from any other module, and `macVerify` is accepted. No `tls/lib` module but `lib/client_hello.mdk` imports `handshakeEntropy`, which that module defines; a group import of `lib.client_hello` that leaves it out is accepted, and naming it, an alias, a wildcard, a bare import and a name import are each refused. | `boundary_test.mdk`: "real tree: every xcrypto import of tls/lib is a group of listed names", "fence: a group import of listed names is accepted", "fence: the tag of mac, which returns Bytes, is refused", "fence: mac is accepted from lib/key_schedule.mdk alone", "real tree: no module of tls/lib but client_hello.mdk imports handshakeEntropy", "entropy fence: a group import that leaves handshakeEntropy out is accepted" |
| the boundary checker | `tls/lib` holds exactly the modules `expectedLib` names and the checker finds nothing; a module that spells `xcrypto.vartime`, prints, or imports a dependency's or `x509`'s test kit is found, one that imports `xcrypto.lib.hkdf` or `x509.lib.algorithms` is not. | `boundary_test.mdk`: "real tree: tls/lib and tls/shell hold exactly the named modules", "module list: an unlisted module added to lib", "scratch: lib modules importing xcrypto.lib.hkdf and x509.lib.algorithms are clean", "scratch: a lib module spelling xcrypto.vartime, and one that prints", "scratch: a lib module importing a dependency's test kit is found", "scratch: a lib module importing x509's test kit is found" |
| generated fixtures | Each file of `tls/test/recorded/` is its `RECORDED.toml` row (sha256, bytes); each row names its command, versions, entropy source and what varies; a changed byte, a file with no row, a row with no file, a wrong size and a row without its entropy field are each found. | `testkit/recorded_test.mdk`: "real tree: every recorded file is its ledger row", "real tree: the row of record_vectors.json names its command", "real tree: the row of openssl_session.json names its recorder", "real tree: the row of engine_sessions.json names its recorder", "real tree: the row of record_vectors12.json names its command", "real tree: the row of engine_sessions12.json names its recorder", "real tree: the row of openssl_client_alerts.json names its generator", "control (a)" to "control (e)" |
| live loopback | A client that offers `TLS_CHACHA20_POLY1305_SHA256`, X25519 and TLS 1.3 completes a handshake with `openssl s_server` over loopback, serving the chain of `testkit/authority.mdk`, verifies the server Finished, sends data and gets OpenSSL's `-rev` replies, sends a KeyUpdate that asks for one and exchanges data under the new keys, and sends close_notify; the server reports the KeyUpdate and the close_notify. Every key-log secret OpenSSL wrote for the session, the `CLIENT_TRAFFIC_SECRET_N` and `SERVER_TRAFFIC_SECRET_N` lines included, equals the client's by `prkMatches`. | `loopback_test.mdk`: "live: handshake, data both ways, KeyUpdate, close_notify, and the key log" |
| replay | From the recorded session the client re-derives the bytes it sent, opens every server record, verifies the server Finished, delivers the recorded plaintext and matches the recorded key log, also when the server stream arrives in other chunk sizes. The recording's time is inside the validity of every certificate the server sent, and its anchor is the issuer of the last of them. One flipped byte inside an encrypted server record is bad_record_mac; the server Finished with its last byte changed is refused; the client's X25519 key one bit off stops at the first encrypted record. A `01` change_cipher_spec before the server Finished is dropped; a value other than `01`, a payload of two bytes, and any change_cipher_spec after the Finished are unexpected_message. | `recorded_test.mdk`: "replay: client bytes, delivered plaintext, whole server stream and key log are the recorded ones", "replay: a second run, in other chunk sizes", "recording: the host is an identity, the time is inside the validity of every certificate sent", "control: one byte inside an encrypted server record is bad_record_mac", "control: the server Finished with its last byte changed", "control: the client's X25519 key one bit off", "ccs: before the Finished, a value other than 01", "ccs: after the server Finished, any change_cipher_spec" |
| `lib/client_hello.mdk` | Under the floor `Tls13`, the AEAD list `[ChaCha20Poly1305]` and no ALPN names the ClientHello is legacy_version 0x0303, the entropy's random and session id, the one suite, the null compression method and the extensions in ascending type order: server_name for a DNS identity (in the lower case the identity folds it to), none for an IPv4 or an IPv6 identity, then supported_groups, signature_algorithms, supported_versions, the cookie (the second hello only) and one X25519 key_share, under the pinned groups (`[X25519]`; the default groups add secp256r1 to the list and share X25519 alone: "The P-256 groups"). The hello after a HelloRetryRequest that sent a cookie is the first with the cookie extension and nothing else. `handshakeEntropy` takes exactly `entropyLength` bytes, the random, the session id, the X25519 private key and the two P-256 candidates in that order, and refuses one byte fewer and one more. The offer of that floor with `[ChaCha20Poly1305]` and `[X25519]` alone is one suite, one group, TLS 1.3 and the schemes of `offeredSchemes` in order; the offer of the floor `Tls12` and the default offer are rows of the tables below. The ClientHello of the recorded session is the message for its host and entropy, in a plaintext record of version 0x0301. | `client_hello_test.mdk`: "domain: a DNS identity sends server_name first, then groups, schemes, versions and the key share", "domain: a DNS name is sent in the lower case", "domain: an IPv4 identity sends no server_name", "domain: an IPv6 identity sends no server_name", "domain: the hello after a HelloRetryRequest is the first with the cookie extension", "domain: the entropy is the random, the session id and the X25519 private key, in that order, then the P-256 candidates", "domain: one byte under entropyLength is EntropyShort, one over is EntropyLong, and an empty input is EntropyShort", "domain: the offer of the floor TLS 1.3 with ChaCha20-Poly1305 alone and X25519 alone is one suite, one group, TLS 1.3", "the ClientHello of the recorded session is the message for its host and entropy" |
| `lib/handshake_rules.mdk` | Each class of the alert table that stops before a signature is refused on a named input with its alert, the class of its `Reason` and silence after it, over constructed bytes and under both engines. Under the floor `Tls13` a hello without supported_versions is protocol_version whatever else it holds unless its extension block cannot be read (under `Tls12` it goes to the seam, a row of the table of TLS 1.2 below), and a HelloRetryRequest without it is missing_extension; a legacy_version of 0x0300 is protocol_version in either hello, a HelloRetryRequest's other than 0x0303 is illegal_parameter, and a ServerHello's other values are ignored. A HelloRetryRequest with a cookie is answered by one second hello in a record of version 0x0303; a second HelloRetryRequest, and one that does not end its record, are unexpected_message. Change_cipher_spec records up to `maxDroppedCcs` are dropped before the ServerHello and one more is refused. An alert received before the handshake is done closes the connection with it and sends nothing. `certificateAlert` names certificate_expired for a validity, unknown_ca for no issuer, unsupported_certificate for an algorithm, a key or a usage the policy refuses, bad_certificate for the rest; its rows name some constructors, and the other arms are the match's own. A CertificateVerify may use the offered schemes but RSASSA-PKCS1-v1_5 and signs the content of § 4.4.3. The classes that need a signature or a sealed record are rows of the engine, below. | `handshake_rules_test.mdk`: "domain: one row per refusal class that stops before a signature", "domain: two change_cipher_spec records before the ServerHello are dropped", "domain: an alert received before the handshake is done closes with it and sends nothing", "domain: a HelloRetryRequest with a cookie is answered with one record of version 0x0303", "domain: a HelloRetryRequest must end its record", "domain: certificateAlert names certificate_expired", "domain: a CertificateVerify may use the offered schemes but RSASSA-PKCS1-v1_5"; `alert_classes_test.mdk`: "domain: one control per class of", "domain: change_cipher_spec records up to the bound are dropped", "domain: a hello that holds supported_versions is protocol_version for a legacy_version of 0x0300", "domain: a ServerHello without supported_versions is protocol_version whatever else it holds" |
| `lib/engine.mdk`: the handshake | A recorded session replays through `start` and `step` of the pinned engine in chunks of `replayChunk` bytes, of 1 byte and whole: the bytes sent equal the recorded client bytes, the recorded plaintext is delivered, `Established` comes once with ChaCha20-Poly1305, X25519 and an ECDSA P-256 CertificateVerify over the path of the recorded chain, with no retry and no certificate asked for, both directions close, and a second run gives the same outputs. Each session of `engine_sessions.json` (an RSA-2048 leaf, a cookie HelloRetryRequest, an empty client Certificate) replays in chunks of `replayChunk` bytes and of 1 to its client bytes, plaintext and handshake, and the straight-line client sends the same bytes over the same server stream, with every key-log secret its own, for the sessions it can play. Without the root among the anchors the path has no issuer and unknown_ca is sent; a day after the leaf's notAfter certificate_expired is sent; each with nothing after. A path that is refused, a signature that does not verify and a scheme that does not fit the key are each refused with their alert. No prefix of the recorded server stream makes an alert, and the handshake is established exactly when the last byte of the Finished arrives. | `engine_test.mdk`: "replay: in chunks of 97, of 1 and whole", "replay: the handshake agreed", "replay: a second run gives the same outputs", "recorded sessions: each completed live row is a session", "recorded sessions: the straight-line client plays the sessions it can", "control: without the root among the anchors", "control: a day after the leaf's notAfter", "certificate classes: the recorded anchor presented as the leaf"; `hostile_peer_test.mdk`: "truncation: no prefix of the recorded server stream makes an alert" |
| `lib/engine.mdk`: refusals | A refusal sends the alert the table names, once, under the keys of the moment, and the engine is silent afterwards: on a named input for each class of the table but those "Not claimed" lists, over the recorded flight, over its records and after the handshake. An alert of the peer's ends the connection and transmits nothing. The ServerHello and HelloRetryRequest deviations of `openssl_client_alerts.json` are each held to the verdict of `openssl s_client`, or to the clause of RFC 8446 a named row follows in its place, and each the engine refuses is refused with silence after it. | `hostile_peer_test.mdk`: "recorded session: each class that needs a sealed record or a certificate is refused", "records: the classes a record makes are refused", "after the handshake: a flood of tickets and of KeyUpdates", "deviations: each ServerHello and HelloRetryRequest deviation", "unheld rows: an alert of the peer's ends the connection and sends nothing" |
| `lib/engine.mdk`: after the handshake | A KeyUpdate that asks for none turns the read keys, and data under the old generation is bad_record_mac. One that asks is answered by one KeyUpdate under the old write keys, and a run of them in one input by one; a request_update of 2 is illegal_parameter and a KeyUpdate that does not end its record is unexpected_message. A NewSessionTicket is read and dropped. Tickets, KeyUpdates and user_canceled alerts are counted until an application record that holds data: one at the bound is accepted and one past it is unexpected_message, and an empty application record neither counts nor ends the run. A CertificateRequest, and every handshake message but a ticket and a KeyUpdate, is unexpected_message. user_canceled is dropped, close_notify closes the read side and what follows it is ignored, and any other alert ends the connection. `Close` sends close_notify and nothing after it, `Send` and `UpdateKeys` then give `Unsent`, the peer's data is still read and its close_notify closes both directions; a refusal after our close_notify ends the connection and transmits nothing. Before the handshake is done `Close` sends user_canceled and then close_notify and ends `Canceled`, and `UpdateKeys` and `Send` are held and done in order after the client Finished. A record under a key already discarded is refused. | `engine_test.mdk`: "after the handshake: a KeyUpdate not_requested turns the read keys", "after the handshake: a KeyUpdate requested is answered with one KeyUpdate", "after the handshake: five KeyUpdates that ask for an update", "after the handshake: a KeyUpdate with request_update 2 is illegal_parameter", "after the handshake: a NewSessionTicket is read and dropped", "after the handshake: a user_canceled alert counts in the run", "after the handshake: a CertificateRequest, which post_handshake_auth was never offered for", "after the handshake: user_canceled is dropped and the data after it is read", "after the handshake: Close sends close_notify and closes the write side", "after the handshake: the peer's close_notify gives PeerClosed", "after the handshake: a refusal after our close_notify ends the connection", "before the handshake: Close sends user_canceled and then close_notify", "before the handshake: UpdateKeys and Send are held"; `hostile_peer_test.mdk`: "a record under a key already discarded is refused" |
| `lib/engine.mdk`: limits and cost | A list of certificates at `maxCertificates` reaches its first certificate and one past it is refused before any is read. Change_cipher_spec records up to `maxDroppedCcs` are dropped and one more is refused. A bound below zero reads as zero. A record that arrives one byte per `Received`, a Certificate of the largest size in records of one byte and an extension list near the largest are each read in time that grows with the size by less than the bound of `expectLinear`; empty inputs behind a waiting record allocate about what they allocate behind a small one. | `hostile_peer_test.mdk`: "cost: a Certificate of the bound's size reaches its first certificate", "a bound below zero reads as zero", "cost: a Certificate message of the largest size", "cost: an extension list near the largest", "cost: a record that arrives one byte per Received", "cost: empty inputs after all but the last byte"; `alert_classes_test.mdk`: "domain: change_cipher_spec records up to the bound are dropped" |
| engine, live | The engine completes handshakes with `openssl s_server` serving the chain of `testkit/authority.mdk`: a P-256 chain with data both ways, a KeyUpdate each way and close_notify; an RSA-2048 leaf with a rsa_pss_rsae_sha256 CertificateVerify; the server's cookie HelloRetryRequest; a client certificate asked for, answered with an empty Certificate. Each is graded by the engine's ending and `Established`, the data delivered, the server's `-msg` lines and exit, and its key log. A client certificate required ends with the server's certificate_required alert and no common group (a server of P-256 alone, under the pinned groups) with its handshake_failure, each as `AlertReceived`. | `engine_live_test.mdk`: "live: a P-256 chain, data both ways, a KeyUpdate each way, close_notify, and the key log", "live: an RSA-2048 leaf", "live: the server's cookie HelloRetryRequest", "live: a client certificate asked for is answered with an empty Certificate", "live: a client certificate required ends with the server's certificate_required alert", "live: a server of P-256 alone ends the pinned groups (X25519 alone) with its handshake_failure alert" |
| test kit: scripted peer and refusal harness | An unchanged scripted peer rebuilds the recorded handshake byte for byte and the engine establishes on it; the Finished it recomputes is the recorded one; with the Finished changed and recomputed the engine establishes, and without recomputing it the engine refuses; a ServerHello changed in one byte changes the keys, so the flight opens and the CertificateVerify, signed over the old transcript, is refused. Every refusal row of `alert_classes_test.mdk` and `hostile_peer_test.mdk` is held to one alert and the ending, an alert that opens under the keys of its epoch and is the one `alertFor` names for the reason, and silence after it. | `hostile_peer_test.mdk`: "scripted peer: an unchanged peer rebuilds the recorded handshake byte for byte", "recorded session: each class that needs a sealed record or a certificate is refused"; `alert_classes_test.mdk`: "domain: one control per class of" |
| test kit: session fixture and engine runner | The values an engine starts from are read from a recording in one place, and `runEngine` over `replayTransport` gives the outputs and the bytes sent that the replay rows compare; a `Send` given after the `Close` is kept among the outputs as `Unsent` and sends nothing. | `engine_test.mdk`: "replay: in chunks of 97, of 1 and whole", "recorded sessions: each completed live row is a session", "replay: a Send given after the Close is kept among the outputs as Unsent" |
| `lib/drive.mdk`: errors | `endingError` maps every `Ending`, a refused path to `CertificateRefused`; a refusal's alert is read as transmitted when its record is the output before `Closed` and as withheld otherwise; every `TlsError`, `Reason` and `Ending` has a text that names its value or its clause and holds no bytes; a refused certificate's text gives the remedy of its refusal's class; the text of a fault of the peer's ends with what to do. | `drive_test.mdk`: "domain: endingError maps every ending", "domain: a refusal's alert is transmitted when its record is the output before Closed", "domain: the text of every Reason names its value or its clause", "domain: the text of every Ending names its alert or its clause", "domain: the text of every TlsError names its value and what to do", "domain: a refused certificate's text gives the remedy of its refusal's class", "domain: the text of a fault of the peer's ends with what to do" |
| `lib/drive.mdk`: options and the loop | `checkedOptions` refuses a `readChunk` or `readBudget` below one and an `operationTimeout` under one millisecond, and passes the defaults; the loop checks its byte budget before a receive and its stop predicate before the first, and stops at the transport's end and at the engine's; data delivered before a failure in the same read is handed out first, then the failure, which sticks, and the transport's end after data is `PeerVanished`. | `drive_test.mdk`: "domain: checkedOptions refuses each field no connection can use", "domain: the loop checks its budget before a receive", "domain: data delivered before a failure in the same read is handed out first" |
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

### The TLS 1.2 groups

The same rule as above, with a fourth column. A control is a one-line change to
the code (or the data) that was made in place, seen red under the named test,
and restored; the column quotes the failing line. A
row marked `none` or `not mutated` has not been seen red under a change. The
controls were run by hand and are not repeated by any committed check ("Not
claimed"). The rows of the offer of TLS 1.2 keep the control line they were
seen with. Their tests read their lists through `offeredSuites` and the pin, and
the line was not seen again on that form: "Not claimed" says which rows.

| Group | Claim | Test | Control |
|---|---|---|---|
| `lib/record_protection12.mdk`: records | `protect12` and `unprotect12` agree with Python `cryptography`'s ChaCha20-Poly1305 over a generated grid: by SHA-256 of each record, and byte for byte for the empty and one-byte contents. The grid is the sequence numbers 0, 1, 2^32 and 2^62 - 2, and the content lengths 0, 1, 2^14 - 1 and 2^14, each under the content types the generator allows. `protect12` writes 0x0303 and `unprotect12` reads the record's own version into the additional data, which is the sequence number, the type, that version and the plaintext length, and the nonce is the fixed IV xored with the sequence number (RFC 7905 § 2, held by the spec's text from memory and by the grid's nonces). Each record takes the next sequence number, and a record sealed at n does not open at n + 1 or n - 1. | `record_protection12_test.mdk`: "rows: protect12 makes every generated record", "rows: unprotect12 reads every generated record back", "sequence: each record takes the next number", "sequence: a record sealed at n does not open at n + 1 or n - 1" | the sequence number not xored into the nonce: the digest rows go red (`seq 1 type 23 len 0: the digest of the record differs`). The additional data's length field one more: `seq 0 type 23 len 0: the digest of the record differs`. `unprotect12` not advancing the sequence: `member 2 of 4: expected Ok (ApplicationData, Bytes "12") but got Err (BadTag12 17)`. |
| `lib/record_protection12.mdk`: refusals | On receipt a tag that does not verify (each byte changed, the type, the version) and a ciphertext under 16 bytes are bad_record_mac; a ciphertext over 2^14 + 2048 bytes, and a plaintext over 2^14 bytes once opened, are record_overflow; a zero-length handshake or alert plaintext and a change_cipher_spec record are unexpected_message. On sending, a plaintext over 2^14 bytes, an empty handshake or alert plaintext and a change_cipher_spec are refused. A sequence number at `sequenceLimit` is refused in both directions and the one before it is made and read. Each refusal asks for the alert `protectionAlert` names, which has no `_` arm. | `record_protection12_test.mdk`: "refuse (receive): a tag that does not verify", "refuse (receive): a ciphertext under 16 bytes", "refuse (receive): a ciphertext over 2^14 + 2048 bytes", "refuse (receive): a plaintext over 2^14 bytes", "refuse (receive): a zero-length handshake or alert plaintext", "refuse (receive): a change_cipher_spec record", "refuse (send): a plaintext over 2^14 bytes", "refuse (send): an empty handshake or alert plaintext", "refuse (send): a change_cipher_spec plaintext", "limit: the sequence number at sequenceLimit", "alerts: each refusal asks for the alert of RFC 5246 section 7.2 and 6.2" | `protectionAlert (CiphertextTooLong _)` made internal_error: the alerts test and the row of the over-size ciphertext go red (`member 2 of 2: expected RecordOverflow but got InternalError`). The other classes are held by rows and not mutated. |
| `Protection12` | `Protection12` has no `impl` and no `deriving` in `tls/lib`, as the compiler's parse of the module shows; its constructor and fields are not exported. | `record_protection12_test.mdk`: "no impl, no deriving: the module declares no impl" | none: the test was not seen red under an added `impl`, and the scratch-copy fixture of `Protection` is not repeated for `Protection12`. |
| `record_vectors12.json` | The generator, run twice into a scratch directory, writes the committed file both times with one hash, and the file is its `RECORDED.toml` row. | `record_protection12_test.mdk`: "generator: run twice into a scratch directory"; `testkit/recorded_test.mdk`: "real tree: the row of record_vectors12.json names its command" | the ledger's own controls, "control (a)" to "control (e)" of `testkit/recorded_test.mdk`, hold the checker red for a changed byte, a file with no row, a row with no file, a wrong size and a row without its entropy field. No change to the generator was made to see the first test red. |
| the fence, `xcrypto.lib.prf` | `tls/lib` takes `MasterSecret`, `masterSecret`, `KeyBlock`, `keyBlock` and `serverFinishedMatches` from `xcrypto.lib.prf` as one group, and `clientVerifyData` for `lib/engine.mdk` alone; the real-tree arm judges `lib/engine.mdk`'s import of them, and the fence refuses `masterOfShared`, `masterCheck`, `masterMatches` and `serverFinishedCheck`. | `boundary_test.mdk`: "real tree: every xcrypto import of tls/lib is a group of listed names" | none: no name was removed from the `xcrypto.lib.prf` row or from the `importerAllow` row of `lib/engine.mdk` to see the arm red. |
| `tls/lib` module list | `tls/lib` holds exactly the modules `expectedLib` names, `lib/messages12.mdk`, `lib/handshake_rules12.mdk` and `lib/record_protection12.mdk` among them. | `boundary_test.mdk`: "real tree: tls/lib and tls/shell hold exactly the named modules" | the line of `lib/messages12.mdk` dropped, and the line of `lib/handshake_rules12.mdk` dropped: the arm goes red (`member 3 of 6: expected Ok ["lib/alert.mdk", ...`). The line of `lib/record_protection12.mdk` was not dropped. |
| `lib/extensions.mdk`: TLS 1.2 bodies | The bodies of ec_point_formats (1 to 255 formats), ALPN (a list of names of 1 to 255 bytes, and a ServerHello's answer of exactly one name), extended_master_secret (no byte) and renegotiation_info (a vector of 0 to 255 bytes that fills the body) read, write and refuse as the titles say: a body cut short, empty where it may not be, or followed by a byte is decode_error, and a value a rule forbids is illegal_parameter. | `extensions_test.mdk`: "an ec_point_formats body is read with every format kept", "the ec_point_formats writer gives the bytes the builder builds", "an ALPN body is read with its names in order", "the ALPN a ServerHello holds is exactly one name", "the ALPN writer gives the bytes the builder builds", "an extended_master_secret body holds no byte", "a renegotiation_info body is a vector of 0 to 255 bytes", "the renegotiation_info writer gives the bytes the builder builds", "a body cut short, empty or followed by a byte is decode_error" | ec_point_formats accepting an empty list: `expected Err (LengthOutOfRange 0 "ec_point_format_list" 0 1 255) but got Ok []`. ALPN accepting an empty name: `expected Err (LengthOutOfRange 2 "protocol_name" 0 1 255) but got Ok [Bytes "", Bytes "6832"]`. renegotiation_info accepting a trailing byte: `expected Err (TrailingBytes 1 "renegotiated_connection") but got Ok (Bytes "")`. The ServerHello's "exactly one name" and the trailing byte of extended_master_secret are held by rows and not mutated. |
| `lib/handshake.mdk`: the four types of RFC 5246 | hello_request, server_key_exchange, server_hello_done and client_key_exchange read from their headers. hello_request and server_hello_done have no body, a client_key_exchange holds a point of at most 255 bytes, and a server_key_exchange the params of a 65-byte point and a signature of an 8192-bit RSA key; one byte over each is refused. A joiner of TLS 1.3's types refuses each of the four at its header as unexpected_message, whatever its length, where a joiner of every type reads them, and a message is judged under the types its joiner reads when it is popped. The reader of TLS 1.3 refuses the four as unexpected_message, each beside a Finished it reads. | `handshake_test.mdk`: "the four types of RFC 5246 that TLS 1.3 dropped read from their headers", "a joiner of the TLS 1.3 types refuses each of the four types of RFC 5246 at its header", "a message is judged at its header under the types its joiner reads when it is popped", "hello_request and server_hello_done have no body, client_key_exchange holds a point of at most 255 bytes", "frameBytes writes the four types within their bounds"; `messages_test.mdk`: "the four types of TLS 1.2 that TLS 1.3 dropped are refused as unexpected_message" | the bound of server_key_exchange at a 4096-bit key: `3 of 9 rows failed: the bound of server_key_exchange ...: expected 1064 but got 552`. A joiner of TLS 1.3's types that reads the four: `4 of 8 rows failed` (`00 00 00 00 (hello_request, reserved): expected Err (UnexpectedHandshakeType 0 "msg_type" 0) but got Ok False`), and the pop under another set `2 of 4 rows failed`. The reader of TLS 1.3 reading hello_request: `2 of 6 rows failed: hello_request (0), no body: expected Err (UnexpectedHandshakeType 0 "msg_type" 0) but got Ok EndOfEarlyDataMessage`. The bounds of 0 and 256 are held by rows and not mutated. |
| `lib/messages12.mdk` | A Certificate (a list of 0 to 2^24 - 1 bytes of certificates of 1 to 2^24 - 1), a ServerKeyExchange (one named curve, its point, a scheme and a signature, keeping the bytes the signature covers after the randoms; an explicit curve is refused; the largest the codec reads is a 65-byte point with an 8192-bit RSA signature, and one byte more is over the bound), a CertificateRequest, a ServerHelloDone, a HelloRequest and a Finished (exactly 12 bytes) are read, each refusing what its bounds forbid with its alert. A ClientHello, a ServerHello, a ClientKeyExchange and the types only TLS 1.3 uses are unexpected_message in a TLS 1.2 handshake. A ClientKeyExchange (a point of 1 to 255 bytes), a Certificate (an empty one for a client with none) and a Finished are written as they are read, and a Certificate of 2^12 certificates is read in linear time. | `messages12_test.mdk`: "a HelloRequest and a ServerHelloDone have no body", "a Certificate is a list of 0 to 2^24 - 1 bytes of certificates", "a ServerKeyExchange reads one named curve", "domain: a ServerKeyExchange of secp256r1 and an 8192-bit RSA signature is read, and one byte more is over the bound of its type", "a CertificateRequest reads its types", "a Finished is exactly 12 bytes of verify data", "a message of a type only TLS 1.3 uses", "a message cut short, empty where it may not be, partial or followed by a byte is decode_error", "a ClientKeyExchange is the point behind a one-byte length", "a Certificate is written as the reader reads it", "a Finished is written as the reader reads it", "scaling: a Certificate of 2^12 certificates is read in linear time" | a Finished of 13 bytes read: `5 of 5 rows failed: 12 bytes: expected Ok (Finished12 ...) but got Err (Truncated 4 "verify_data" 13 12)`. A ServerKeyExchange reading an explicit curve: `2 of 10 rows failed: expected Err (ForbiddenValue 4 "curve_type" 1 "") but got Err (Truncated 40 "algorithm" 2 0)`. The bound of a ServerKeyExchange at a 4096-bit key: `2 of 2 rows failed: the body at the bound: expected Ok 1064 but got Err (MessageTooLarge 1 "length" 1064 552)`. A ClientKeyExchange point that may be empty: `1 of 10 rows failed`. The bounds of a CertificateRequest and of a Certificate's list, and the linear-time row, are not mutated. |
| `lib/client_hello.mdk`: the offer by floor | The offer of the floor `Tls12` with `[ChaCha20Poly1305]` names TLS 1.3 and TLS 1.2, the TLS 1.3 suite first and then the two ChaCha20-Poly1305 suites of RFC 7905 (0xCCA9, 0xCCA8), and, under `[X25519]`, the one group X25519; the default hello (six suites: the next table) holds ec_point_formats, extended_master_secret and renegotiation_info in ascending type order, and the floor `Tls13` holds none of the three. ALPN is in the hello, between the signature schemes and extended_master_secret, under either floor when names were asked for and never otherwise. The offer read back from the hello's bytes (`offerOf`) is those lists, and `supported_groups` lists the groups of the list in order, with one share, of the first. | `client_hello_test.mdk`: "domain: the offer of the floor TLS 1.2 with ChaCha20-Poly1305 alone and X25519 alone names both versions", "domain: the default hello offers both versions, the six suites and both groups with one x25519 share", "the default hello with ALPN names holds the extension between the schemes and extended_master_secret", "the default hello read back offers TLS 1.3 and 1.2", "the hello of the floor TLS 1.3 read back offers TLS 1.3", "ALPN is in the hello iff names were asked for", "the hello of the floor TLS 1.2 holds the three TLS 1.2 extensions" | the TLS 1.3 suite not first: `member 1 of 4: expected [4867, 52393, 52392] but got [52393, 52392, 4867]`. extended_master_secret not offered: `expected Ok [0, 10, 11, 13, 23, 43, 51, 65281] but got Ok [0, 10, 11, 13, 43, 51, 65281]`. renegotiation_info not offered and ALPN never offered: each turns the default-hello rows red (`expected Ok (Bytes "010000c10303...") but got ...`). (Seen before the groups were a list:) a second group listed turned the layout rows of the floor `Tls13` red (`client_hello_test.mdk`: "a DNS identity sends server_name first"). The offer read back from a constant: `expected Ok ([772, 771], [4867, 52393, 52392], [29], [29], []) but got Ok ([772, 771], [4867], [29], [29], [])` (seen before the groups were a list: the read-back lists the groups the offer names, and the line was not seen again). |
| the pin: `minimumVersion = Tls13` and `ciphers = [ChaCha20Poly1305]` | Under the floor `Tls13`, `[ChaCha20Poly1305]` and no ALPN names the ClientHello is, byte for byte, the one the recorded TLS 1.3 session sent, and each recorded TLS 1.3 session replays through the engine under that pin in chunks of 97, of 1 and whole to its client bytes, plaintext and handshake. The tests whose oracle or recording offered TLS 1.3 alone (`s_client -tls1_3`, a recorded session), or whose title claims a verdict only that offer gives, run under the pin (`pinnedConfig`, `pinnedHello` and `startedOf` of `testkit/engine_session.mdk`; the recorded TLS 1.2 sessions run under `recorded12Config`, the default floor with `[ChaCha20Poly1305]`); the others keep the default. | `client_hello_test.mdk`: "the ClientHello of the recorded session is the message for its host and entropy"; `engine_test.mdk`: "replay: in chunks of 97, of 1 and whole", "recorded sessions: each completed live row is a session"; `recorded_test.mdk`: "replay: client bytes, delivered plaintext, whole server stream and key log are the recorded ones" | the pin's floor made `Tls12`: the hello rows go red (`expected Ok (Bytes "010000ac0303...00021303...") but got Ok (Bytes "01...`) and the replay `3 of 3 rows failed: chunks of 97: member 1 of 5: expected Bytes "16030100b0010000ac0303...`. The pin's `ciphers = pinnedCiphers` dropped from `pinnedConfig` (the default list under the floor `Tls13`): the three rows of `engine_test.mdk` under `--filter "replay:"` that complete a handshake go red (the failing lines were not kept). The recorded TLS 1.2 start given `configFor`'s default list: "recorded sessions of TLS 1.2" goes red. |
| `lib/handshake_rules.mdk`: the offer read back | Under the default floor a ServerHello that selects TLS 1.3 is accepted, and one that holds supported_versions 0x0303, a TLS 1.2 suite beside supported_versions 0x0304, or a group no share was sent for is refused, as under the pin; a HelloRetryRequest that selects 0x0303 is illegal_parameter beside the retry that selects 0x0304, which is answered; and the rules judge against the offer read back from the ClientHello, not the constants of the offer. | `handshake_rules_test.mdk`: "under the default floor, which also offers TLS 1.2", "a HelloRetryRequest that selects supported_versions 0x0303 is illegal_parameter", "the rules judge a ServerHello and a HelloRetryRequest against the offer read back from the ClientHello" | 0x0303 taken as a selected version: `1 of 8 rows failed: ... expected Some (IllegalParameter, Offered) but got None`. Any offered suite taken in a TLS 1.3 ServerHello: `2 of 8 rows failed`. The key shares read from a constant: `expected Err (OfferMismatch (GroupNotOffered 29)) but got Ok ()`. The HelloRetryRequest that selects 0x0303 is held by its row and not mutated. |
| `lib/engine.mdk`: the offer, the defaults | The first record the engine sends holds the ClientHello of its configuration's floor and ALPN names; `configFor` and `defaultConnectOptions` default to the floor `Tls12` and no ALPN names, and `checkedOptions` passes a pinned floor and ALPN names. | `handshake_rules_test.mdk`: "domain: the first record the engine sends holds the ClientHello of the floor, the AEADs, the groups and the ALPN names of its configuration"; `drive_test.mdk`: "the options default to the floor and the ALPN names of the engine's configuration" | `start` given a constant floor and no names: `3 of 4 rows failed: the default configuration: expected [Bytes "16030100c5010000c1...` (seen before the AES-128-GCM suites; the default hello is longer now and the line was not seen again). The default floor `Tls13` in `configFor`: `member 1 of 5: expected Tls13 but got Tls12`. The second hello's use of the configuration is held by the HelloRetryRequest row and not mutated. |
| the seam, `helloVersion` | A ServerHello that holds supported_versions goes to the TLS 1.3 rules. One that holds none, under the floor `Tls12`, is a TLS 1.2 ServerHello when its legacy_version is 0x0303 and its random ends in neither downgrade sentinel; any other legacy_version is protocol_version, and a sentinel is illegal_parameter. A TLS 1.2 ServerHello with no extension block is handshake_failure for the extension it lacks; the verdict stays decode_error under the floor `Tls13`, for a block cut short, and for a bare hello after a HelloRetryRequest; and a body that ends at its compression byte with the HelloRetryRequest's random is missing_extension. | `handshake_rules12_test.mdk`: "a ServerHello without supported_versions under the floor TLS 1.2 is read as TLS 1.2", "a TLS 1.2 ServerHello may have no extension block"; `alert_classes_test.mdk`: "the classes a TLS 1.2 ServerHello adds" | `helloVersion` answering `Tls13` where it answered `Tls12`: `2 of 10 rows failed: accepted: legacy_version 0x0303, no sentinel: expected Ok Waits but got Ok (Alerted ProtocolVersion)`. The sentinel check removed: `2 of 10 rows failed: the TLS 1.2 sentinel DOWNGRD 01: ... got []`. A ServerHello's block read as required: `1 of 5 rows failed: no extension block: member 1 of 4: expected HandshakeFailure but got DecodeError`. The branches of legacy_version are held by rows and not mutated. |
| `lib/handshake_rules12.mdk`: the ServerHello | A TLS 1.2 ServerHello is refused for each departure from the offer with its alert, its class and silence after it, beside the hello that is taken: a suite not offered, a compression method, an echoed session id, an extension not offered or outside the subset, no extended_master_secret, no renegotiation_info or a non-empty one, an ec_point_formats without uncompressed, a server_name with data, and an ALPN answer that is not one name offered. | `handshake_rules12_test.mdk`: "a TLS 1.2 ServerHello is refused for each departure from the offer" | extended_master_secret not required: `1 of 21 rows failed: no extended_master_secret: expected one alert and the ending, got []`. renegotiation_info not required: the same for `no renegotiation_info`. The session id echo accepted: the same for `the session id offered echoed`. Any ALPN name taken: the same for `ALPN answering a name not offered`. The rows of the suite, the compression, the point formats and the server_name are held and not mutated. |
| `lib/handshake_rules12.mdk`: the Certificate and the ServerKeyExchange | A TLS 1.2 Certificate is held to the bound and read before its path (no certificate, one over the bound and one x509 cannot read are refused). A ServerKeyExchange is refused for a group the ClientHello did not list or the table does not name, a point its group refuses, and a scheme that was not offered or is not of the suite's key type, each before its signature is checked (a low-order point reaches the zero check of the shared secret after it: "Not claimed"); RSASSA-PKCS1-v1_5 signs a TLS 1.2 ServerKeyExchange of an RSA suite and never a TLS 1.3 CertificateVerify. The engine verifies, over the client random, the server random and the params as sent, the signature OpenSSL makes (a live row for both RSA schemes). | `handshake_rules12_test.mdk`: "a TLS 1.2 Certificate is held to the bound and read before its path", "domain: a ServerKeyExchange is refused for a point X25519 refuses, and a scheme that was not offered or is not of the suite's key type, each before its signature is checked", "domain: a ServerKeyExchange naming a group is admitted when the ClientHello listed it and the group table names it", "RSASSA-PKCS1-v1_5 signs a TLS 1.2 ServerKeyExchange of an RSA suite"; `engine_live_test.mdk`: "a TLS 1.2 server with an RSA-2048 leaf signing the key exchange with RSASSA-PSS", "a TLS 1.2 server with an RSA-2048 leaf signing the key exchange with PKCS #1 v1.5" | an ECDSA suite reading the RSA scheme table: `2 of 7 rows failed: rsa_pss_rsae_sha256 under ECDHE-ECDSA: expected Some (IllegalParameter, OfferMismatch (KeyExchangeScheme 2052 52393)) but got Some (UnsupportedCertificate, ...)`. The server random left out of the signed bytes: `expected one Established, got ["Transmit 202", "Transmit 7", "Closed AlertSent DecryptError (KeyExchangeRefused SignatureInvalid)"]`. The PKCS #1 row with no `-sigalgs`: `Established was not once with Tls12, ChaCha20-Poly1305, X25519, scheme Some 1025, ...`. The Certificate rule shares the path core of TLS 1.3 and is not mutated; an ECDSA signature over a real server's ServerKeyExchange is not held ("Not claimed"). |
| `lib/engine.mdk`: the order of a TLS 1.2 handshake | In each TLS 1.2 state every message RFC 5246 § 7.3 does not allow next, and every record of another type, is unexpected_message and then silence, in the clear before the client's flight and under the server's keys after it; a change_cipher_spec other than 01, application_data, a second change_cipher_spec after the server's, a handshake message under the server's keys before its Finished, and a Finished that does not verify (decrypt_error) are each refused. | `engine12_test.mdk`: "live flight: every state of a TLS 1.2 handshake in the clear refuses each message RFC 5246 § 7.3 does not allow there", "live flight: after the client's flight a change_cipher_spec other than 01"; `handshake_rules12_test.mdk`: "after a TLS 1.2 ServerHello only a Certificate is taken" | every message after the Certificate taken silently (the RFC's "ignore" of a HelloRequest among them): `5 of 35 rows failed: after the Certificate: a Certificate: expected one alert and the ending, got []`. The mutation is in the state after the Certificate; the rows of the other states are held by their rows and not mutated. |
| `lib/engine.mdk`: the client's flight and the keys | Against `openssl s_server -tls1_2` with an RSA-2048 leaf the engine reaches `Established` naming TLS 1.2, the suite, X25519, the scheme and the path, delivers data both ways and OpenSSL accepts our Finished (its `-msg`), so the key block, the verify data and the sequence numbers are the server's; the master secret is the one the key log's `CLIENT_RANDOM` line holds (`masterMatches`). The write keys turn on at our change_cipher_spec and the read keys at the server's, once each, and each sequence number starts at 0 (an alert after the flight opens at client sequence 1). A CertificateRequest (`-verify 1`) is answered with an empty Certificate. | `engine12_test.mdk`: "live: an RSA-2048 leaf over TLS 1.2: Established naming the version", "live: a TLS 1.2 server that asks for a client certificate (-verify 1)", "live: the server's bytes replayed to a fresh engine of the same entropy and clock", "live flight: after the handshake a HelloRequest is answered with one warning no_renegotiation and the session goes on" | the master secret over the hash through the ServerHelloDone only: OpenSSL refuses our Finished (`Closed AlertReceived (Alert { level = Fatal, description = BadRecordMac })`). The read keys not turned on at the server's change_cipher_spec: `Closed AlertSent UnexpectedMessage (CodecRefused (UnexpectedHandshakeType 1496 "msg_type" 244))`. The write keys not turned on at ours: `Closed AlertReceived (... BadRecordMac)`. The read keys turned a second time at the server's Finished: `3 of 3 rows failed: one HelloRequest, then data: ... Err "not a record: Closed AlertSent BadRecordMac (RecordRefused (BadTag12 20))"`. The `-verify 1` row is not mutated. |
| `lib/engine.mdk`: the server's change_cipher_spec | The server's change_cipher_spec is taken once, after our Finished, as the single byte 01, and is not counted with those dropped before the ServerHello: with the bound of dropped ones sent before the flight, the handshake still completes, and one more before the hello is unexpected_message. | `engine12_test.mdk`: "live flight: the server's change_cipher_spec of TLS 1.2 is not counted with those dropped before the ServerHello"; `hostile_peer_test.mdk`: "bounds of TLS 1.2: change_cipher_spec records before the ServerHello are dropped up to the bound" | the server's change_cipher_spec counted as dropped: `member 2 of 2: expected 1 but got 0`. That it ends on a record boundary is held by a row and not mutated. |
| `lib/engine.mdk`: no data before the server's Finished | Data given before the server's Finished verifies, whether before the server's flight or after the client's, is held, and follows `Established` under the client's keys at the next sequence numbers, in order. | `engine12_test.mdk`: "live flight: data given before the server's Finished verifies is held" | the held inputs released at the client's flight: `2 of 4 rows failed: the client's flight: three records, no Established: member 1 of 2: expected 3 but got 4`. The half of the row that gives data after the flight is held by its `[]` alone. |
| `lib/engine.mdk`: HelloRequest | After a TLS 1.2 handshake each HelloRequest is answered by one warning no_renegotiation and the session goes on; `maxPostHandshakeRun` of them in a run are answered one each and one more is unexpected_message under the client's keys. Against `s_server`, `R` on its input gives exactly one no_renegotiation in the server's `-msg`, after which OpenSSL, which treats a refused renegotiation as fatal, ends the connection with handshake_failure: that the session goes on is held by the flight rows and not against `s_server`. | `engine12_test.mdk`: "live flight: after the handshake a HelloRequest is answered with one warning no_renegotiation and the session goes on", "live: a HelloRequest of the server's (R on its input) after the handshake is answered with exactly one warning no_renegotiation"; `hostile_peer_test.mdk`: "bounds of TLS 1.2: HelloRequests after the handshake are answered up to maxPostHandshakeRun" | a HelloRequest not counted: `1 of 3 rows failed: one more HelloRequest: expected one alert and the ending, got ["Transmit 23"]`. The run bound one too wide: `member 2 of 2: expected one alert and the ending, got ["Transmit 23"]`. The server not given `R`: `the engine stopped: Resource temporarily unavailable`; that is a server flag, and no mutation of the engine's answer (twice, or none) was made for the live half. |
| `lib/engine.mdk`: `UpdateKeys` under TLS 1.2 | After a TLS 1.2 handshake `UpdateKeys` gives `UnsupportedInput UpdateKeys` and sends nothing, and data after it is sealed at the next sequence number; a KeyUpdate or a change_cipher_spec of the server's is unexpected_message. | `engine12_test.mdk`: "live flight: after the handshake UpdateKeys gives UnsupportedInput and sends nothing" | `UpdateKeys` dropped silently: `1 of 4 rows failed: UpdateKeys: expected ["UnsupportedInput UpdateKeys"] but got []`. The refusal of a server KeyUpdate and of its change_cipher_spec is held by rows and not mutated. |
| the `12` forms of `Reason` | A refusal made in a TLS 1.2 state cites the TLS 1.2 clause (`CodecRefused12`, `CertificateListEmpty12`, `FinishedRefused12`, `MessageArrived12`, `RecordArrived12`, `HandshakeInterleaved12`, `ShareRefused12`, and the holder of an extension), and the same refusal under TLS 1.3 keeps its text byte for byte; the text of a `12` form holds neither "RFC 8446" nor "TLS 1.3 codec". The text of `HandshakeInterleaved12` states the limit of this client and does not send the reader to the server's operator. Every `Reason` has a text and an alert. | `drive_test.mdk`: "a refusal made under TLS 1.2 cites the TLS 1.2 clause, and the same refusal under TLS 1.3 keeps its text", "a record of another type between the fragments of a TLS 1.2 handshake message is the limit of this client", "the text of every Reason names its value or its clause"; `handshake_rules12_test.mdk`: "after a TLS 1.2 ServerHello only a Certificate is taken" | the engine's `refuse` using `Tls13` for every state: `24 of 24 rows failed`, e.g. `a ServerKeyExchange, in a record after the hello's: member 2 of 4: the reason is OutOfState (MessageArrived ServerKeyExchangeType)`. The interleaved text and the every-constructor rows are not mutated; "no `_` arm" is the compiler's. |
| `HelloUnwritable`, `NotStarted`, `BadOptions` | `checkedOptions` refuses ALPN names the extension's bounds refuse (an empty name, a name over 255 bytes, a list the extension's data cannot hold) as `BadOptions`, and passes names it holds, among them a list too long for one ClientHello record. The engine started with names no ClientHello record can carry ends at `start` with `Closed (HelloUnwritable _)` and nothing transmitted, `endingError` gives `NotStarted`, and each has a text that says what to change. | `drive_test.mdk`: "checkedOptions refuses ALPN names the extension's bounds refuse", "endingError maps every ending", "the text of every Ending names its alert or its clause", "the text of every TlsError names its value and what to do"; `handshake_rules_test.mdk`: "an ALPN name list no ClientHello can carry ends the engine at start with nothing transmitted" | the refusal turned into `Ok options`: `6 of 9 rows failed` (`an empty name: expected the ALPN names refused, got Ok (ConnectOptions {...})`). The extension-data bound removed: `1 of 9 rows failed: a list within protocol_name_list's bound that the extension's data does not hold`. `start` refusing as a peer's fault: `3 of 4 rows failed`, e.g. `an empty name: expected the HelloUnwritable ending alone, got [SeenTransmit, SeenClosed (AlertSent InternalError (CodecRefused (Unencodable 2 "protocol_name" 0 ...)))]`. |
| ALPN | An ALPN name offered through `connectWith` is the protocol a TLS 1.2 and a TLS 1.3 server alike name in `negotiated`, as `Some name`, and `None` when none was offered; a server that names only h2 against an offer of http/1.1 ends the connection with its no_application_protocol, a `PeerAlert`; `configOf` copies the options to the engine. | `client_live_test.mdk`: "http/1.1 offered through connectWith is the protocol both a TLS 1.2 and a TLS 1.3 server name", "a server that names only h2, against an offer of http/1.1"; `handshake_rules12_test.mdk`: "a TLS 1.2 ServerHello is refused for each departure from the offer" | `http/1.1` offered through the options is no offer: `member 1 of 2: expected Named { namedVersion = Tls12, ... namedProtocol = Some "http/1.1" } but got Named { ... namedProtocol = None }`. `configOf` not copying the list: the same line. The server not given `-alpn`: `member 1 of 2: expected Err (PeerAlert ... NoApplicationProtocol) but got Ok ()`. |
| `ConnectOptions.minimumVersion` | `connectWith` with a floor of TLS 1.3 against a server that speaks TLS 1.2 alone ends the connection with the server's protocol_version, and the floor of TLS 1.2 reaches the same server; a TLS 1.3 server is reached under either floor and `negotiated` names the version. | `client_live_test.mdk`: "a floor of TLS 1.3 against a server that speaks TLS 1.2 alone ends the connection", "a TLS 1.3 server names TLS 1.3 beside it", "a TLS 1.2 server with an RSA-2048 leaf: the handshake names TLS 1.2, 0xcca8 and X25519" | `configOf` ignoring the floor: `member 1 of 2: expected Err (PeerAlert (Alert { level = Fatal, description = ProtocolVersion })) but got Ok ()`. The version `negotiated` names is held by values and not mutated. |
| TLS 1.2 live and recorded sessions | Against `openssl s_server -tls1_2` with an RSA-2048 leaf, whose key exchange is signed with RSASSA-PSS and with PKCS #1 v1.5, the engine establishes, exchanges data both ways and ends with the server's close, graded by its ending, the server's `-msg` lines and exit, and the key log's master secret. A server without extended_master_secret (`-no_ems`) is refused with handshake_failure, which the server reads; a server restricted to ECDHE-RSA-AES128-GCM-SHA256, against a client pinned to ChaCha20-Poly1305 alone, is its own handshake_failure (under the default offer that server is completed: see the AES-128-GCM groups); a P-256 leaf is refused by the server with handshake_failure under the pin, since its `supported_groups` lists X25519 alone (that row is the server's refusal, not a handshake; under the default groups the same server completes: "The P-256 groups"). The two recorded sessions replay in chunks of 97, of 1 and whole to their bytes, plaintext and handshake, and each key log's master secret is the one the session's bytes derive. | `engine_live_test.mdk`: "a TLS 1.2 server with an RSA-2048 leaf signing the key exchange with RSASSA-PSS", "a TLS 1.2 server with an RSA-2048 leaf signing the key exchange with PKCS #1 v1.5"; `engine12_test.mdk`: "live: a server that sends no extended_master_secret (-no_ems)", "live: a server restricted to a suite this client does not offer", "live: a P-256 leaf over TLS 1.2 is refused by the server with handshake_failure"; `engine_test.mdk`: "recorded sessions of TLS 1.2" | the hello without extended_master_secret: both live RSA rows go red (`expected [] but got ["the engine ended Some (AlertSent HandshakeFailure (RequirementUnmet NoExtendedMasterSecret))", ...`). No `-sigalgs`: the PKCS #1 row goes red (`scheme Some 1025`). The server not given `-no_ems`, and the server left with its default suites: `the engine stopped: Resource temporarily unavailable` in each. One hex digit of a recorded server stream changed: `member 2 of 2: 3 of 6 rows failed:`. The master secret of the recorder and of the replay is not mutated on its own, and the P-256 row has no control: it records the server's refusal. |
| TLS 1.2 deviations | Each deviation of a TLS 1.2 server's flight is held to the verdict of `openssl s_client` on the same recipe, or to the clause it departs on (the table "The TLS 1.2 deviation rows"), and each the engine refuses is refused with one alert in the clear and silence after it. | `hostile_peer_test.mdk`: "deviations of TLS 1.2: each deviation of the server's flight is held to the verdict of OpenSSL's s_client" | the row of legacy_version 0x0302 given decode_error as `s_client`'s verdict: `1 of 16 rows failed: a ServerHello with legacy_version 0x0302: member 1 of 2: expected Alerted DecodeError but got Alerted ProtocolVersion`. A departure row given handshake_failure as `s_client`'s verdict: `1 of 16 rows failed: a ServerHello without extended_master_secret (follows RFC 7627 § 5.2 ...)`. The other rows are held by equality with their verdict and not mutated one by one. `openssl_client_alerts12.json` was regenerated once by hand on loopback and compared byte for byte; no test regenerates it. |
| TLS 1.2 bounds and cost | A ServerKeyExchange of the largest size the codec reads is read whole and refused with one alert, and one byte more is decode_error at its header; a Certificate over `maxCertificates` entries is refused before any is read; change_cipher_spec records before the ServerHello are dropped up to the bound and the flight then completes, and one more is unexpected_message; HelloRequests are answered up to `maxPostHandshakeRun` and one more is refused; a Certificate and a ServerKeyExchange of the largest sizes, one byte per `Received`, are read in time that grows by less than the bound of `expectLinear`. | `hostile_peer_test.mdk`: "bounds of TLS 1.2: a ServerKeyExchange of the largest size the codec reads", "bounds of TLS 1.2: change_cipher_spec records before the ServerHello", "bounds of TLS 1.2: HelloRequests after the handshake", "cost of TLS 1.2: a Certificate and a ServerKeyExchange of the largest sizes" | the certificate count bound one too wide: `1 of 4 rows failed: a Certificate of one entry over: refused for its count, no entry read: member 1 of 4: expected BadCertificate but got DecodeError`. The HelloRequest run bound one too wide: the line of the HelloRequest row above. The rows of the size of a ServerKeyExchange, of the change_cipher_spec repeats and of the cost are not mutated. |
| `lib/alert.mdk`: no_renegotiation | `no_renegotiation` is 100 and reads back from its code and writes as itself. | `alert_test.mdk`: "every named description reads back from its code" | the code written 101: `1 of 28 rows failed: no_renegotiation: expected NoRenegotiation but got OtherDescription 101`. |

### The AES-128-GCM groups

The same four columns and the same rule about controls. The primitives
(`xcrypto/lib/{aes, ghash, aes_gcm, aead}.mdk`), the AEAD as a parameter of
`derive` and `prf`, and their audit rows are in `xcrypto/README.md`
("AES-128-GCM", "Derivations", "The TLS 1.2 PRF"). Python `cryptography`'s
AES-GCM is OpenSSL's, and OpenSSL is also the peer of the live rows, so a row
that holds records to Python's bytes holds them to a second use of OpenSSL's
AES-GCM and not to an independent one. The independent oracles of this section
are FIPS 197 (its Appendix B and C.1 values written from memory, equal to
`cryptography`'s), the GCM test cases 1 to 4 of McGrew and Viega (written from
memory), the test-local table-driven AES and bit-serial GHASH (all in
`xcrypto/`), the vendored Wycheproof `aes_gcm_test.json` (third-party vectors;
see "Not claimed"), and RFC 8448's records, which are NSS's. A clause of RFC 5288, RFC
5289, RFC 5116, RFC 5246, RFC 8422 or SP 800-38D cited in a comment, a text or
this file is from memory; the suite codes are the ones `openssl ciphers -V`
lists, and the TLS 1.2 record form is the one OpenSSL writes, both measured.
RFC 8446 is vendored.

| Group | Claim | Test | Control |
|---|---|---|---|
| `lib/key_schedule.mdk`: `writeKey` of each AEAD | `writeKey aead secret` is HKDF-Expand-Label "key" of the secret at the AEAD's length, 32 bytes for ChaCha20-Poly1305 and 16 for AES-128-GCM, and the `key expanded` blocks of RFC 8448, which are 16 bytes, are graded through `writeKey Aes128Gcm` as well as through `hkdf.expand`. The 32-byte length is graded by Python through the ChaCha20 record rows, as before. | `key_schedule_test.mdk`: "vendored: the 21 key expanded blocks are hkdf.expand at 16 bytes under the stated info and under hkdfLabel key, and writeKey Aes128Gcm of the PRK", "writeKey, writeIv, finishedKey and nextTrafficSecret: each agrees with hkdf.expand of its hkdfLabel (agreement, not an oracle)" | `keyLength Aes128Gcm = 16` made `32` in `xcrypto/lib/aead.mdk`: the test panics at the first `expandTrafficKey Aes128Gcm` (`derive: aes-128 key holds 16 bytes, not 32`), and the rows of the secrets, the Finished messages and the chain go red with it. |
| `lib/record_protection.mdk` with AES-128-GCM: records | `protect` and `unprotect` agree byte for byte, or by SHA-256 of the record for a long one, with Python `cryptography`'s AESGCM (OpenSSL's, so not independent) at sequence numbers 0, 1, 2^16 and 2^24 - 1, over every content length of the generator, and `unprotect` reads each back to its type and content. `updated` keeps the AEAD, so the record of the next generation is the next traffic secret's under AES-128-GCM and not under ChaCha20-Poly1305 (RFC 8446 § 7.2). A record of one AEAD does not open under the other's key from the same secret. The 2^32 sequence number of the ChaCha20 rows is out of reach of AES-128-GCM here, because the limit below is lower. | `record_protection_test.mdk`: "gcm rows: the file holds the sequence numbers 0, 1, 2^16 and 2^24 - 1, every content length of the generator and a 32-byte secret", "gcm rows: protect makes every generated record, by digest and by the bytes the file writes", "gcm rows: unprotect reads every generated record back to its type and content", "gcm update: the next generation keeps the AEAD of the first", "gcm refuse: a record of one AEAD does not open under the other's key from the same secret" | the digest read from the file with its first nibble flipped: "gcm rows: protect makes every generated record" goes red (`gen 0 seq 0 type 23 len 0 pad 0: the digest of the record differs`). The read-back compared with the content one byte longer: "gcm rows: unprotect reads every generated record back" goes red (`gen 0 seq 0 type 23 len 0 pad 0: read back a different type or content`). `updated` forcing ChaCha20-Poly1305: `--filter gcm` goes red. Not mutated: the half of the first row that compares the bytes the file writes when a row carries them: with `optionalHex` returning `None` the AES rows of this file stay green on the digest alone. Not mutated either: the "gcm refuse" row and the row that the file holds the sequence numbers and lengths it names. |
| `lib/record_protection12.mdk` with AES-128-GCM: records | `protect12` and `unprotect12` agree with Python `cryptography`'s AESGCM (OpenSSL's) at the same sequence numbers and contents, and read each back. The record we send is the 8-byte explicit nonce, which is our sequence number, then the ciphertext and the tag, so the fragment is 8 + plaintext + 16 bytes and the next record takes the next number; the nonce is the 4-byte salt of the key block then the explicit bytes; the additional data is the sequence number, the type, 0x0303 and the plaintext length (RFC 5288 § 3, from memory; the form is the one OpenSSL writes, held by the live row of TLS 1.2 below). A record whose explicit nonce is not its sequence number, as OpenSSL writes them (a counter from a random start), opens, and the same record with one explicit byte changed does not. | `record_protection12_test.mdk`: "gcm rows: the file holds the sequence numbers 0, 1, 2^16 and 2^24 - 1", "gcm rows: protect12 makes every generated record, by digest and by the bytes the file writes", "gcm rows: unprotect12 reads every generated record back to its type and content", "gcm send: the 8 explicit bytes of a record are its sequence number", "gcm foreign: a record sealed under an explicit nonce that is not its sequence number opens at its sequence number", "gcm foreign: the same record with one explicit byte changed does not open" | the plaintext length in the additional data written without the 8 explicit bytes: rows go red, among them the four "gcm refuse (receive)" rows and "gcm limit". The nonce built from our sequence number and not from the explicit bytes of the record: "gcm foreign: a record sealed under an explicit nonce that is not its sequence number opens at its sequence number" goes red, with "gcm foreign: the same record with one explicit byte changed" and "gcm refuse (receive): a tag that does not verify". The explicit bytes sent as the sequence number plus one: `--filter gcm` goes red (`expected Ok (Bytes "0000000000000000", ...) but got Ok (Bytes "0000000000000001", ...)`). The foreign rows selected by a size no row has: "gcm foreign: the same record with one explicit byte changed" goes red (`member 1 of 3: expected values to differ but both were []`). The digest read with its first nibble flipped: the digest rows go red (`seq 0 type 23 len 0: the digest of the record differs`). |
| `lib/record_protection12.mdk` with AES-128-GCM: refusals | On receipt a tag that does not verify, in the explicit bytes, the ciphertext or the tag, is bad_record_mac, and the record unchanged is read; a fragment under 24 bytes is bad_record_mac and one of 24, the empty application_data record, is read; a fragment over 2^14 + 2048 bytes is record_overflow before any decryption and one of exactly that size is judged by its tag; a plaintext over 2^14 bytes, once opened, is record_overflow; a zero-length handshake or alert plaintext and a change_cipher_spec record are unexpected_message. The verdict at each size is held; that the fragment is refused before the AEAD sees it is not, because the AEAD's own refusal of a short input gives the same verdict and size. | `record_protection12_test.mdk`: "gcm refuse (receive): a tag that does not verify is bad_record_mac", "gcm refuse (receive): a fragment under 24 bytes is bad_record_mac", "gcm refuse (receive): a fragment over 2^14 + 2048 bytes is record_overflow", "gcm refuse (receive): a plaintext over 2^14 bytes, opened, is record_overflow", "gcm refuse (receive): a zero-length handshake or alert plaintext and a change_cipher_spec record are unexpected_message" | the additional data's length (above): the four "gcm refuse (receive)" rows go red. The early refusal of a fragment under 24 bytes (`leastFragment aead = explicitLength aead + tagSize` made `leastFragment _ = tagSize`): every row stays green; the early check is a shortcut with the verdict of the AEAD's own refusal, and no row can tell them apart. The other refusal rows are not mutated. |
| the usage limit of AES-128-GCM | A record at sequence number 2^24 is refused in both directions, under TLS 1.3 and under TLS 1.2, as `AeadLimitReached`, whose alert is internal_error; the record at 2^24 - 1 is made and read, and then the limit is reached; ChaCha20-Poly1305 is not limited there. The text under TLS 1.2 is the one under TLS 1.3: it names AES-128-GCM, cites RFC 8446 § 5.5 for TLS 1.3, and says that this client keeps the same limit under TLS 1.2 as its own policy and cites no TLS 1.2 clause for it. | `record_protection_test.mdk` and `record_protection12_test.mdk`: "gcm limit: the sequence number 2^24 is refused in both directions as the AEAD's limit, internal_error"; `drive_test.mdk`: "domain: the AES-GCM usage limit is the AEAD's" | the limit one record too late (`n >= gcmRecordLimit` made `n > gcmRecordLimit`): "gcm limit: the sequence number 2^24 is refused in both directions" goes red in `record_protection12_test.mdk`, with 2^24 - 1 accepted both ways in the same row. The text put back to "a limit it states for every version of the protocol this client speaks": `drive_test.mdk` goes red (`expected text containing "RFC 8446 § 5.5 allows under TLS 1.3"`). The text with "and for every version" added: "domain: the AES-GCM usage limit is the AEAD's" goes red (`member 4 of 4: expected False but got True`). Not mutated: the limit's path through the offer, and a limit reached through the engine, which would take about 16 million records ("Not claimed"). |
| RFC 8448's protected records under AES-128-GCM | Each protected record of RFC 8448's traces, which are NSS's, opens under AES-128-GCM with one traffic secret of its trace, in order for each key, to the trace's payload, and seals again to its bytes. The test asserts that the protected records it found number `protectedRecordCount`, a constant of `testkit/rfc8448.mdk`, so a trace that loads fewer fails. | `rfc8448_records_test.mdk`: "vendored: each of the protected records of RFC 8448 opens under AES-128-GCM with one traffic secret of its trace" | the version of the record header written 0x0301 when sealing (`headerOf legacyRecordVersion` made `headerOf 0x0301`): the test goes red at the re-seal (`expectEqual (Ok pair.record) (resealed ...)`), and every record still opens, so the opening half is not mutated. |
| `lib/client_hello.mdk`: the suite table and the offer by AEAD | The default offer is ChaCha20-Poly1305 then AES-128-GCM in each version: 0x1303, 0x1301, and under TLS 1.2 0xCCA9, 0xCCA8, 0xC02B, 0xC02F (ECDSA before RSA); the default hello offers both versions and those suites, and its read-back offers them with X25519 and secp256r1 listed and X25519 alone shared. `[Aes128Gcm]` alone offers 0x1301, 0xC02B and 0xC02F; the AEADs are offered in the order given, a repeated one once; `[ChaCha20Poly1305]` is the offer of a client that speaks that AEAD alone; a list of no AEAD is refused by the codec as a `cipher_suites` vector of no element, under both floors. Every suite the offer lists is in `suiteTable` for the version that offers it, and each suite is in it once with its AEAD. | `client_hello_test.mdk`: "domain: the default offer is ChaCha20-Poly1305 then AES-128-GCM in each version", "domain: AES-128-GCM alone offers its TLS 1.3 suite", "domain: the AEADs are offered in the order given, TLS 1.3 suites before TLS 1.2 suites, and an AEAD named twice is offered once", "domain: the default hello offers both versions, the six suites and both groups with one x25519 share", "domain: the default hello read back offers TLS 1.3 and 1.2, the six suites", "domain: a hello of no AEAD is refused by the codec under both floors"; `engine_test.mdk`: "domain: the suite table names each suite once with its AEAD" | the engine's default list made `[Aes128Gcm, ChaCha20Poly1305]`: the default offer, the default hello, the hello with ALPN names and the read-back rows of `client_hello_test.mdk` go red, and so does "recorded sessions of AES-128-GCM servers" of `engine_test.mdk`. `nub aeads` made `aeads`: the order and repeat row goes red. The empty list made to carry ChaCha20-Poly1305: the codec-refusal row and the engine's row of "an AEAD list that offers no cipher suite" go red. The row of `engine_test.mdk` that reads `suiteTable` was not run against a mutant. |
| `lib/engine.mdk`: `ciphers` and the default | `Config.ciphers` is the list of AEADs the ClientHello offers, and `configFor` defaults it to `[ChaCha20Poly1305, Aes128Gcm]`. A list that offers no cipher suite ends `start` with `Closed (HelloUnwritable _)`, nothing transmitted and no alert sent, under either floor, beside the default list. `ConnectOptions` has no such field, and `drive.mdk` builds its `Config` on `configFor`, so `connect` and `connectWith` offer the default list: a TLS 1.3 server of AES-128-GCM alone and a TLS 1.2 one are completed through `connect` (the live rows below). | `handshake_rules_test.mdk`: "domain: an AEAD list that offers no cipher suite ends the engine at start with nothing transmitted, under either floor, beside the default list"; `client_live_test.mdk`: "live: a TLS 1.3 server of AES-128-GCM alone is completed by the default offer", "live: a TLS 1.2 server of AES-128-GCM with an RSA-2048 leaf" | the empty list made to carry ChaCha20-Poly1305: the engine's row goes red (above). Not mutated: `configFor`'s default reaching the shell, which the two live rows hold by completing and no row holds by going red. |
| `lib/handshake_rules.mdk`: the TLS 1.3 suite | A TLS 1.3 suite is accepted in a ServerHello iff the offer carried it and the suite table names it for TLS 1.3, and the AEAD comes with it: 0x1301 under the default offer, `SuiteNotOffered` under the pin, each beside 0x1303; a TLS 1.2 suite in a TLS 1.3 ServerHello is refused, and a suite the hello did not carry is refused whatever the table says. | `handshake_rules_test.mdk`: "domain: a TLS 1.3 suite is selected iff the offer carried it and the table names it for TLS 1.3, and the AEAD comes with it" | the offer check made `if True`: "domain: one row per refusal class that stops before a signature", the row of the offer read back and this row go red. The AEAD of the admitted suite made `Aes128Gcm` whatever the suite: the three rows of "replay:" in `engine_test.mdk` that complete a handshake go red. The table's version tag ignored (`tls13SuiteOf` taking a TLS 1.2 code): `handshake_rules_test.mdk` goes red. |
| `lib/handshake_rules12.mdk`: the TLS 1.2 suite and its key type | A TLS 1.2 suite is accepted in a ServerHello iff the hello carried it and the table names it for TLS 1.2; 0xC02B is accepted with ECDSA schemes and refused with RSA ones, 0xC02F the reverse, each beside the other; a suite the hello did not carry (0xC02F or 0xC02B under ChaCha20-Poly1305 alone) is refused, and so is a scheme not of the suite's key type; `keyExchangeAlgorithm` reads the key type from the table and is `None` for a code the table lacks. The engine takes the key block of the admitted suite's AEAD. | `handshake_rules12_test.mdk`: "domain: a TLS 1.2 ServerHello is refused for each departure from the offer, each with its alert and class, beside the hello that is taken", "domain: a ServerKeyExchange is refused for a point X25519 refuses, and a scheme that was not offered or is not of the suite's key type", "domain: a ServerKeyExchange naming a group is admitted when the ClientHello listed it and the group table names it", "domain: RSASSA-PKCS1-v1_5 signs a TLS 1.2 ServerKeyExchange of an RSA suite and never a TLS 1.3 CertificateVerify; each scheme is of one suite's key type" | the ServerHello rule's offer check made `if True`: "departure from the offer" goes red (`2 of 26 rows failed: ... a TLS 1.2 suite the table names and the hello did not carry (0xc02f under ChaCha20-Poly1305 alone): expected one alert and the ending, got []`, and the same for 0xc02b). 0xC02B's key type made RSA: the key exchange rows and the table row go red. The admitted suite's AEAD made `Aes128Gcm`: "recorded sessions of TLS 1.2" of `engine_test.mdk` goes red. The 1.2 table version tag is held by `tls12SuiteOf` mutated to ignore the version, which turned `handshake_rules12_test.mdk` red. |
| the engine's keys and records under AES-128-GCM | Under the default offer the engine completes the recorded AES-128-GCM sessions of `engine_sessions_aes.json` (a TLS 1.3 session with a P-256 leaf, one with an RSA-2048 leaf, a TLS 1.2 session with an RSA-2048 leaf), replayed in chunks of 97 and of 1 to the client bytes, the plaintext and the handshake, naming the suite of the row and AES-128-GCM; the TLS 1.3 key log's traffic secrets are the client's by `prkMatches`, and the TLS 1.2 key log's master secret is the one the bytes derive. The scripted peer's AEAD is the one its ServerHello's suite names in the table, so the scripted AES peer rebuilds the recorded handshake, an unchanged peer is established, and a record it seals is delivered. | `engine_test.mdk`: "recorded sessions of AES-128-GCM servers: each completed row is a session"; `hostile_peer_test.mdk`: "AES-128-GCM peer of TLS 1.3: an unchanged peer rebuilds the recorded handshake byte for byte" | the suite compared with ChaCha20-Poly1305's code in the claimed tuple: "recorded sessions of AES-128-GCM servers" goes red for each of the three sessions (`expected 4867, got 4865` for the TLS 1.3 sessions and `got 49199` for the TLS 1.2 one). The scripted peer's key made with `writeKey ChaCha20Poly1305`: `hostile_peer_test.mdk` `--filter "AES-128-GCM"` goes red (the peer rebuild row, the bad-tag row and the cost row). Its key block made with `keyBlock ChaCha20Poly1305`: "AES-128-GCM records of TLS 1.2" goes red. Not mutated: the TLS 1.2 key log as a grader of the key block (the master secret does not depend on the AEAD; the key block is held by the scripted peer's row above and by the live row). |
| hostile AES-128-GCM records | A record that fails its tag, in the handshake and after it under TLS 1.3, and under TLS 1.2 under the client's keys, ends the connection with exactly one bad_record_mac, beside the record that is read; AES-128-GCM records of one byte, after the handshake, are read in time linear in their count, and one record of the largest size, one byte per `Received`, in time linear in its size, under both versions (`expectLinear` of `x509/testkit/shared.mdk`). | `hostile_peer_test.mdk`: "AES-128-GCM records of TLS 1.3: a tag that does not verify ends the connection with exactly one bad_record_mac", "AES-128-GCM records of TLS 1.2: a tag that does not verify ends the connection with exactly one bad_record_mac", "cost of AES-128-GCM records" | the scripted peer's key (above) turns the bad-tag row and the cost row red. The cost row was not run against a quadratic reader, so that it goes red for a slow reader is not seen; that it goes red for wrong keys is. |
| live: OpenSSL 3.5.7 and AES-128-GCM | On loopback, an AES-128-GCM-only TLS 1.3 server with a P-256 chain completes `TLS_AES_128_GCM_SHA256` with data both ways, a KeyUpdate each way, close_notify and the key log; one with an RSA-2048 leaf completes with CertificateVerify rsa_pss_rsae_sha256; an AES-128-GCM-only TLS 1.2 server with an RSA-2048 leaf completes `ECDHE-RSA-AES128-GCM-SHA256` with data both ways over `-rev`, close_notify and the key log's master secret, so OpenSSL opens our records under the 40-byte key block and we open its explicit nonces. An AES-128-GCM-only TLS 1.2 server with a P-256 leaf ends with the server's handshake_failure under an offer of X25519 alone: that is the server's verdict, and under the default groups the same server completes `ECDHE-ECDSA-AES128-GCM-SHA256` over X25519 ("The P-256 groups"). A server with OpenSSL's own TLS 1.3 list (ChaCha20-Poly1305 before AES-128-GCM) agrees `TLS_CHACHA20_POLY1305_SHA256` from the default offer; the same server under `[Aes128Gcm]` agrees `TLS_AES_128_GCM_SHA256`; `[Aes128Gcm]` against a ChaCha20-Poly1305-only server ends with the server's handshake_failure. The default `connect` completes an AES-128-GCM-only server under both versions and keeps 0x1303 against a server with OpenSSL's own list. | `engine_live_test.mdk`: "live: an AES-128-GCM-only TLS 1.3 server with a P-256 chain", "live: an AES-128-GCM-only TLS 1.3 server with an RSA-2048 leaf", "live: an AES-128-GCM-only TLS 1.2 server with an RSA-2048 leaf", "live: an AES-128-GCM-only TLS 1.2 server with a P-256 leaf ends with the server's handshake_failure", "live: a server with OpenSSL's own TLS 1.3 list takes the client's order", "live: the same server under an offer of AES-128-GCM alone agrees TLS_AES_128_GCM_SHA256", "live: an offer of AES-128-GCM alone against a server of ChaCha20-Poly1305 alone ends with the server's handshake_failure"; `client_live_test.mdk`: "live: a TLS 1.3 server of AES-128-GCM alone is completed by the default offer", "live: a TLS 1.2 server of AES-128-GCM with an RSA-2048 leaf", "live: a TLS 1.2 server of AES-128-GCM with a P-256 leaf completes the default offer, which lists P-256, with the X25519 key exchange the client's order puts first" | the row of `[Aes128Gcm]` against the ChaCha20-Poly1305-only server given the default offer (`offers = AesOnly` made `DefaultOffer`): that row goes red, because the server then completes. The ECDSA row's expectation made "no refusal" (`refusedBy = Some HandshakeFailure` made `None`): that row goes red, beside the RSA-2048 row, which completes. Not mutated: the completing rows, and the live row that the default offer keeps 0x1303 (the order of the list is graded by the offer rows above). |
| `lib/handshake_rules.mdk` and `lib/engine.mdk`: the texts of the new offer | The text of `KeyExchangeScheme` names the key type of the suite (an ECDSA key for 0xC02B, an RSA key for 0xC02F, no key type for a code the table lacks) and the text of `HelloUnwritable` names the AEADs among what to check. | `drive_test.mdk`: "domain: the text of every Reason names its value or its clause, and holds no bytes", "domain: the text of every Ending names its alert or its clause, and holds no bytes" | none: not mutated. |
| the fence of the AEAD | `tls/lib` takes `Aead`, `TrafficKey`, `aeadOf`, `keyLength`, `seal` and `open` from `xcrypto.lib.aead`, `expandTrafficKey` and `explicitNonce` from `xcrypto.lib.derive` and `AeadNonce` from `xcrypto.lib.chacha20_poly1305`, as groups; no `tls/lib` module imports `lib.aes`, `lib.ghash` or `lib.aes_gcm`, or names `trafficKeyFromBytes`, `aesKeyFromBytes`, `gcmKeyFromBytes`, `hashKeyFromBytes`, `tagCheck`, `ghash` or `aeadNonceBytes`. | `boundary_test.mdk`: "real tree: every xcrypto import of tls/lib is a group of listed names, and the fence judged at least one" | none: no name was removed from the `xcrypto.lib.aead` row, and none of the unlisted names was added, to see the arm red. |
| `record_vectors_gcm.json` and `engine_sessions_aes.json` | The generator of `record_vectors_gcm.json`, run twice into a scratch directory, writes the committed file both times; each of the two files is its `RECORDED.toml` row, and each row names its command, its versions, its entropy source and what varies, and says that its AES-GCM oracle is OpenSSL's. No test runs the recorder of `engine_sessions_aes.json`. | `record_protection12_test.mdk`: "gcm generator: run twice into a scratch directory, it writes the committed file both times"; `testkit/recorded_test.mdk`: "real tree: the row of record_vectors_gcm.json names its command", "real tree: the row of engine_sessions_aes.json names its recorder and its environment" | the ledger's own controls, "control (a)" to "control (e)" of `testkit/recorded_test.mdk`, hold the checker red for a changed byte, a file with no row, a row with no file, a wrong size and a row without its entropy field. No change to the generator was made to see its test red. |
| code points of the AES-128-GCM suites | The four TLS 1.2 suite codes of `lib/extensions.mdk` are the codes `openssl ciphers -V` lists for their names, and the next code is not listed for the same name; the TLS 1.3 code 0x1301 is a row of RFC 8446 Appendix B.4. | `codepoints_test.mdk`: "extensions: each cipher suite of TLS 1.2 is the code openssl ciphers -V lists for its name", "messages: each cipher suite is a row of the B.4 table, by its name and its code" | none: not mutated. |

### The P-256 groups

The same four columns and the same rule about controls: a control is a
one-line change made in place, seen red under the named test and restored (the
file compared by `sha256sum` before and after), and a row marked `not mutated`
has not been seen red under a change. The controls were run by hand and no
committed check repeats them ("Not claimed"). The arithmetic, the curve, the
key share and the audit rows are in `xcrypto/README.md` ("P-256", "The key
share", "Derivations", "The TLS 1.2 PRF"); the rows below are the claims that
reach `tls/`. A clause of RFC 8422 (§ 5.1.1, § 5.4, § 5.7), RFC 5246 (§ 7.4.3,
§ 7.4.7), RFC 7301 § 3.1, SEC 1 (§ 2.3.3, § 2.3.4, § 3.2.2), SP 800-56A
(§ 5.6.2.3, § 5.7.1.2), FIPS 186-5, SP 800-186 § 3.2.1.3 or the 2016 paper of
Renes, Costello and Batina cited in a comment, a text or this file is from
memory; only RFC 8446 and RFC 8448 are vendored. The codes and wire layouts
(the ServerKeyExchange `03 00 17 41 04 ...`, the ClientKeyExchange
`10 00 00 42 41 04 ...`, the 88-byte HelloRetryRequest with no cookie) were
measured against OpenSSL 3.5.7 on loopback, not remembered. Where a row says
"the default offer", it means `Config.groups = [X25519, Secp256r1]`, with
`[ChaCha20Poly1305]` or the default AEADs as the row says; where it says "the
pin", it means `groups = [X25519]`, the offer the recordings of 96 bytes of
entropy were made with. The default offer lists X25519 and secp256r1 and
shares X25519; the recordings of the pin's offer were made under X25519 alone.

| Group | Claim | Test | Control |
|---|---|---|---|
| `xcrypto/lib/field_p256.mdk` (read from `tls/`) | The arithmetic modulo the prime of P-256 that every P-256 row below rests on: nine 29-bit limbs in `U64`, Montgomery form, every result canonical (below p). `add`, `sub`, `mul`, `square`, `invert` and `fromBytes` equal `testkit.refnum`'s whole-number reference over the edges (0, 1, p - 1, p - 2, 2^255, 2^224, 2^96 plus and minus 1, (p - 1) / 2), over values in [p, 2^256) and over a grid of patterns, and products, sums, differences, an inverse and a reduction equal pure-Python integers (the command is in the test's header). `select` takes its first element for a mask whose low bit is 1; `isZero` is 1 for every encoding of zero. The module doc derives the bound of every column sum (below 2^62); no test asserts it. | `field_p256_test.mdk`: "every input class is held: the edges, values past p and the grid", "add, sub and mul equal the reference over every pair of edges and patterns", "add, sub and mul equal the reference over values past p", "square and invert equal the reference over the edges, past p and the grid", "toBytes of fromBytes is the value modulo p, below p and in [p, 2^256)", "products, sums, differences, an inverse and a reduction equal pure-Python values", "select takes the first element for a low bit of 1 and the second for 0", "isZero is 1 for every encoding of zero and 0 for the other elements" | a wrong limb of p (`prime8 = 0xffffff` made `0xfffffe`): `field_p256_test: 5/16 passed`, the Python row naming `"x * y", "x + y", "x - y", "1 / x", "2^256 - 1 mod p"`. `isZero` ending in `U64.shiftRight acc 63` in place of `(acc - 1)`: `isZero ... expected [1, 1, 1, 1, 1] but got [0, 0, 0, 0, 0]`. `select` blending by the whole mask: `select ... expected [] but got ["mask 18446744073709551615", "mask 536870911", "mask 2", "mask 18446744073709551614"]`. The bound of the column sums: not mutated. |
| `xcrypto/lib/field_p256.mdk`: no table, no secret branch | The module holds no table: the parse-level rule `tableFree` finds nothing in it and finds the read of a two-entry table at the mask bit in a mutant of `select`; an audit of every export over tainted elements and masks is clean at O0 and O2 (every taint line non-zero, the collector not run, the outputs equal the library's and the verdict lines of `isZero` are the expected `out zero.none 1` and `out zero.low 0`), and three mutants of the real module are red: the conditional subtraction by an `if` on the borrow (O0), `U64.addCarry` in the carry chain of `add` (O0 and O2) and `invert` returning early on zero (O0). `zero` and `one` are constants, not functions, so the audit does not enter them. That the multiplier takes a time independent of its operands is said, not proved ("Not claimed"). | `field_p256_test.mdk`: "the table-free rule finds nothing in lib/field_p256.mdk", "the table-free rule refuses select by a two-entry table read at the mask bit"; `xcrypto/test/constant_time_p256_test.mdk`: "FieldP256: every export over tainted elements and masks is clean at O0 and O2", "FieldP256 mutant: the conditional subtraction by an if on the borrow is red at O0", "FieldP256 mutant: U64.addCarry in the carry chain of add is red at O0 and O2", "FieldP256 mutant: invert returning early on zero is red at O0" | `select` made a branch on the mask bit in the real module: `O0: Conditional jump or move depends on uninitialised value(s) in audited lib.field_p256.select, stack lib.field_p256.select < mdk_program_main`. The mutants' first lines: `O0: ... in audited lib.field_p256.belowP, stack lib.field_p256.belowP < lib.field_p256.toBytes < mdk_program_main`; `O0: ... in audited lib.field_p256.add, stack u64.bit < lib.field_p256.add < mdk_program_main`; `O0: ... in audited lib.field_p256.invert, stack lib.field_p256.invert < mdk_program_main`. The O2 finding of the `addCarry` mutant is asserted by the test's needles `["O2:", "lib.field_p256.add"]` and its text was not printed. |
| `xcrypto/lib/p256.mdk`: the curve | `publicKey`, `scalarMult` and `sharedSecret` equal `vartime/ec.mdk`'s k G and k Q over a grid of scalars (1, 2, 3, n - 1, n - 2, 2^255, n and above, 0, patterns) and points (G, 2G, -G, (0, the root of b), multiples), a scalar of n and above giving (k mod n) times the point and 0 and n giving the point at infinity; two sides of an exchange compute one secret; a public key, a shared secret and the root of b equal pure-Python integers (the command is in the header). The addition is the complete addition of the 2016 paper of Renes, Costello and Batina, Algorithm 4 with a = -3, written from memory and regrouped, and the ladder is a fixed 256 steps over bits 255 to 0 with `select`, no window and no table. The shared secret is the 32 bytes of the x-coordinate (RFC 8446 § 7.4.2); it is refused when the product is at infinity (`SharedPointAtInfinity`). `publicKey` costs under ten times X25519's `publicKey` in the same process: three runs on a loaded box gave 6.8, 7.9 and 8.4 ms against 1.8, 2.1 and 1.8 ms (3.8 to 4.6 times), so 6.8 to 8.4 ms per scalar multiplication there; the test asserts the bound of ten, not the number. | `p256_test.mdk`: "the grid holds scalars from n up, a zero and points", "publicKey equals vartime.ec's k G over the grid's scalars", "scalarMult and sharedSecret equal vartime.ec's k Q over every scalar and point of the grid", "two sides of an exchange compute the same shared secret", "a public key, a shared secret and sqrt b equal pure-Python values", "the shared point at infinity displays as such", "publicKey costs under ten times x25519's publicKey in the same process" | the third product of the addition made `F.add u u` in place of `F.add u (F.add u u)`: `p256_test: 10/16 passed`, the findings naming `2 G`, `3 G`, `n-1 G`, and the exchange row `expected [True, True] but got [False, False]`. The ladder skipping bit 255 (`topBit = 255` made `254`): the grid, the Python row and both Wycheproof rows red, the failing lines not kept. The infinity check made `== 2`: `0 * G: infinity was not refused`, `0 * 2G: ...`, `n * G: ...`. The timing row: not mutated. |
| `xcrypto/lib/p256.mdk`: the point is validated before any product | `publicKeyFromBytes` refuses, in this order, a length other than 65 (`WrongLength`), a first byte other than 04 (`WrongByte`: 00, 02, 03, 06 and 07 included), an X or a Y not below p (`NotBelow`) and a point off y^2 = x^3 - 3x + b (`NotOnCurve`), and every verdict and text equals `vartime.ec.pointFromSec1`'s; a private key is exactly 32 bytes; `scalarCheck` is 1 for 1 and n - 1 and 0 for 0, n, n + 1 and 2^256 - 1. The two Wycheproof ECDH files, graded by class: of `ecdh_secp256r1_ecpoint_test.json` every `valid` case (330) agrees with the file's shared secret, the one `acceptable` case (the compressed public) and every `invalid` case (24) is refused by `publicKeyFromBytes`; of `ecdh_secp256r1_test.json` the 349 cases whose public is the plain named-curve prefix and a 65-byte point are graded the same way (330, 1 and 18), and the other 263, whose public is a DER `SubjectPublicKeyInfo` that a TLS key_share never carries, are counted and not graded. The point is judged by field arithmetic alone, so a refused point costs a handful of field operations and no scalar multiplication (not timed) (RFC 8446 § 4.2.8.2 read from the vendored text; SEC 1 § 2.3.3 and SP 800-56A § 5.6.2.3 from memory). | `p256_test.mdk`: "publicKeyFromBytes refuses each point class in order and accepts its counterparts", "publicKeyFromBytes answers every validation row as vartime.ec's pointFromSec1 does", "publicKeyBytes gives back the 65 bytes of an accepted point", "a private key of 32 bytes is the only one accepted", "scalarCheck is 1 for 1 and n - 1 and 0 for 0, n, n + 1 and 2^256 - 1", "every case of ecdh_secp256r1_ecpoint_test.json is graded: valid agreed, acceptable and invalid refused", "the plain-prefix cases of ecdh_secp256r1_test.json are graded on their point, the rest counted as not graded" | the X range check removed (`else if not (belowPrime x) then` made `else if False then`): the rows `X = p` and `X = p, Y = sqrt b`, the `vartime.ec` agreement row and both Wycheproof rows red. The curve equation removed (`else if not (onCurve x y) then` made `else if False then`): `expected Ok [330, 1, 24] but got Ok [330, 1, 15]`, and the rows `(0, 0)` and a flipped Y red. `scalarCheck` ignoring the zero key (`U32.bitAnd borrow (1 - isZero seen)` made `borrow`): `expected [Ok 1, Ok 1, Ok 1, Ok 0, Ok 0, Ok 0, Ok 0] but got [Ok 1, Ok 1, Ok 1, Ok 1, Ok 0, Ok 0, Ok 0]`. The refusal of the one `acceptable` case, apart from the curve-equation mutant above: not mutated. |
| `xcrypto/lib/p256.mdk`: no table, no secret branch | `tableFree` finds nothing in the module; the audit of `publicKey`, `scalarMult`, `sharedPointX`, `infinityCheck` and `scalarCheck` over tainted keys is clean at O0 and O2 (every taint line non-zero, the collector not run, the outputs and the verdict bits equal the curve's own answers), and three mutants of the real module are red at O0 and O2: the ladder step choosing by an `if` on the scalar bit, the step reading a two-element array at the scalar bit, and the addition returning early when Z is zero. `sharedSecret`, which branches on the infinity bit, is a declassification the audit does not enter; the unheld arms of the exchange are listed in "Not claimed". | `p256_test.mdk`: "the table-free rule finds nothing in lib/p256.mdk"; `constant_time_p256_test.mdk`: "P256: publicKey, scalarMult, sharedPointX, infinityCheck and scalarCheck over tainted keys are clean at O0 and O2", "P256 mutant: the step choosing by an if on the scalar bit is red at O0 and O2", "P256 mutant: the step reading a two-element array at the scalar bit is red at O0 and O2", "P256 mutant: the addition returning early when Z is zero is red at O0 and O2" | a branch on a step of `scalarCheck` in the real module: `O0: Conditional jump or move depends on uninitialised value(s) in audited lambda<lib.p256>.7, stack lambda<lib.p256>.7 < impl List.fold < lib.p256.scalarCheck < ...`. The mutants' first lines: `... in audited lib.p256.ladderStep, stack lib.p256.ladderStep < impl List.fold < lib.p256.publicKey < mdk_program_main`; `... in audited lib.p256.publicKey, stack core.arrayIndexAt < impl List.fold < lib.p256.publicKey < mdk_program_main`; `... in audited lib.p256.pointAdd, stack lib.p256.pointAdd < lib.p256.ladderStep < impl List.fold < lib.p256.publicKey < mdk_program_main`. The O2 text of the three was not printed; the test's needles `["O2:", "lib.p256"]` pass. |
| `xcrypto/lib/key_share.mdk` | One key exchange for both groups. `Group` is `X25519` or `Secp256r1`; a `KeyShare`, a `PeerShare` and a `SharedSecret` are opaque (no `==`, `debug`, interpolation, hash or arithmetic). `agree` of two shares of one group equals the group module's own shared secret, both ways. A share of a P-256 key is made from 64 bytes, two candidates: the first one in [1, n - 1] is kept, a zero or an n skipped, and the second is never read when the first is in range (the method of FIPS 186-5, from memory); both out of range is `candidatesRefused`, an `OutOfRange` whose text counts the nonzero candidates below the group order. `peerShareOf` refuses each class of invalid P-256 point and an X25519 share of a length other than 32, and takes G. `agree` refuses a peer that makes the X25519 secret all zero (`ZeroSharedSecret`) and a key share and a peer share of two groups (`GroupMismatch`), and accepts a usable peer. The table-free rule finds nothing in the module. | `xcrypto/test/key_share_test.mdk`: "agree over X25519 equals lib.x25519's sharedSecret, both ways", "agree over P-256 equals lib.p256's sharedSecret of the first candidate, both ways", "publicShare is the module's own public key: 32 bytes for X25519, 04 and 64 for P-256", "shareGroup names the group a share was made for", "keyShareOf P-256 keeps the first candidate in range, skipping zero and n, and never the second when the first is in range", "keyShareOf P-256 refuses two candidates out of range, with a text that counts the candidates in range, and a length other than 64", "peerShareOf P-256 refuses each class of invalid point and accepts G", "agree refuses an X25519 peer that makes the secret all zero, its sharedCheck is 0, and a usable peer is accepted", "a key share and a peer share of two groups give no secret: agree refuses, shared does not panic and sharedCheck is 0", "the table-free rule finds nothing in lib/key_share.mdk", "must-refuse: ==, debug, interpolation, hash, + and < of a KeyShare, a PeerShare and a SharedSecret fail medaka check" | `sharedCheck NoSecret = 0` made `1`: `expected Ok (Err (GroupMismatch "X25519" "P-256"), ..., 0, 0, ...) but got Ok (Ok (), Ok (), 1, 1, ...)`. `agree` made `if True` in place of `if sharedCheck secret == 1`: `expected Ok (Err ZeroSharedSecret, 0) but got Ok (Ok (), 0)`. The X25519 arm of `sharedCheck` made `1`: the same row, with the verdict bit `1` in place of `0` (`... but got Ok (Ok (), 1)`). The candidate rule reading the second candidate in place of the first: the row `agree over P-256 equals lib.p256's sharedSecret of the first candidate` (`4fbd33...` against `66ff2b...`) and two more red; with the first out of range and the second kept the rows stay green, as the rule wants. `sharedPointX` returning its bytes rotated: `p256_test` `1 * G: sharedPointX differs from sharedSecret's bytes`. The text of `candidatesRefused` changed back: `expected "the count of nonzero P-256 private key candidates below the group order 0 is outside 1 to 2" but got "the number of P-256 private key candidates in range 0 is outside 1 to 2"`. |
| `xcrypto.lib.derive` and `xcrypto.lib.prf` over a `SharedSecret` | `extractShared : Prk -> SharedSecret -> Prk` and `masterSecret : SharedSecret -> Bytes -> MasterSecret` return no `Result` and branch on nothing, so a refused secret is `agree`'s alone (`agree` is the one place the exchange is declassified). `extractShared` equals HMAC-SHA-256 of the salt and the secret, and `masterSecret` is the PRF's master of the X25519 secret, as the two tests below hold them; the audit rows of both run them over the `shared` secret of an X25519 key share made from tainted bytes (the `Derive` probe also under a tainted salt and PRK) and stay clean at O0 and O2, with the mutants of those rows still red; the P-256 arm of `shared` runs in both probes over public bytes (the `Derive` probe's taint there is the salt's, and the `Prf` probe grades a verdict against Python's bytes with no taint line), and the arm under a tainted key is held by the P256 row's `scalarMult` alone. `sharedCheck`, which ends in `bitXor 1 (...)`, is written that way because a subtraction on a tainted verdict branches on its overflow check (measured: red at O0 in `lib.key_share.sharedCheck`). `masterOfShared`, kept for the known-answer rows of the PRF test, is not on the fence. | `derive_test.mdk`: "extractShared is hmacSha256 of the salt and sharedSecret, and agree refuses a zero shared secret"; `prf_test.mdk`: "masterSecret is the master secret of the X25519 shared secret, and agree refuses an all-zero one"; `constant_time_derive_test.mdk`: "Derive: the expanders, recordNonce, mac, the verdicts and extractWith over tainted secrets are clean at O0 and O2"; `constant_time_prf_test.mdk`: "Prf: the master secret, the key block, the verify data and the verdicts over a tainted shared secret are clean at O0 and O2" | a branch on a secret in `shared` (`if (B.toArray r)[0] > 100 then X25519Secret r else X25519Secret r`): `O0: Conditional jump or move depends on uninitialised value(s) in audited lib.key_share.shared, stack lib.key_share.shared < derive_probe.runShared < core.each`. `masterSecret` re-deciding on a byte of the secret: `O0: ... in audited lib.prf.masterSecret, stack lib.prf.masterSecret < prf_probe.runMaster`. |
| the fence, `xcrypto.lib.key_share` | `tls/lib` takes `Group`, `KeyShare`, `PeerShare`, `SharedSecret`, `keyShareOf`, `shareGroup`, `publicShare`, `peerShareOf` and `agree` from `xcrypto.lib.key_share` as one group, and imports neither `xcrypto.lib.x25519` nor `xcrypto.lib.p256` nor `xcrypto.lib.field_p256`; the fence refuses `shared`, `sharedCheck` and `sharedSecretBytes` (the audited, unchecked route) from `tls/lib`, and the real-tree arm counts the imports it judged, so a fence over nothing is red. `candidatesRefused` is exported and is not on the list. | `tls/test/boundary_test.mdk`: "real tree: every xcrypto import of tls/lib is a group of listed names, and the fence judged at least one", "fence: key_share's shared, sharedCheck and sharedSecretBytes and the curve modules are refused; agree and its companions are accepted" | `"shared"` added to the `key_share` row of `fenceAllow`: the scratch module that imports it is no longer found: `expected Ok (1, [...: imports shared from xcrypto.lib.key_share, which the fence does not list]) but got Ok (1, [])`. |
| the three vendored Wycheproof files | `aes_gcm_test.json`, `ecdh_secp256r1_ecpoint_test.json` and `ecdh_secp256r1_test.json` are vendored whole under `xcrypto/test/vectors/wycheproof/` with `VECTORS.toml` rows (sha256, bytes, upstream path at commit `65ca494727a52944c204441c860b039e6786b99b` of `C2SP/wycheproof`). The files were downloaded by hand and their sha256 compared with the values of the brief and with the download directory, which the vendored copies equal; no test and no committed script compares them with upstream, and no one compared them with upstream at that commit. A reader can check each by `sha256sum` against its row and against `testvectors_v1/<name>` of that commit; the provenance test checks the local copy against the ledger and nothing more. A duplicate `tcId` is not refused by the loader: the testkit's test holds that the ids are unique in every vendored suite, these three included. Every case of `aes_gcm_test.json` lands in exactly one class: a 16-byte key and a 12-byte nonce, whose `valid` cases `seal` to the file's ciphertext and tag and `open` back to the message and whose `invalid` ones (all ModifiedTag) `open` refuses (40 valid and 27 invalid); a 16-byte key and another nonce length, refused by `gcmNonceFromBytes` (39 and 2); a 24- or 32-byte key, refused by `gcmKeyFromBytes` (150 and 58), counts read off the file by a script that is not committed; the test counts each cell from the file by the lengths of its cases and requires it non-empty and equal to the grading's. | `xcrypto/test/vector_provenance_test.mdk`: "real tree: every vendored file is its ledger row, no findings", "real tree: the ledger has a .json row for each vendored suite", "control (a): one byte changed in the copy"; `xcrypto/testkit/wycheproof_test.mdk`: "real tree: tcIds are unique within every suite"; `xcrypto/test/aes_gcm_wycheproof_test.mdk`: "every case of aes_gcm_test.json is classed once, and each graded cell holds at least one case, the number the lengths of its cases give" | one byte of the vendored `aes_gcm_test.json` flipped: `sha256 is fe04cf05c15f..., the ledger says 985e5ecc172e...`. One digit of the ciphertext of `tcId 1` changed: `tcId 1: seal differs from ct ++ tag` and `tcId 1: open of ct ++ tag is not msg`. `tcId 68` (a 16-byte key, an 8-byte nonce) moved to a 12-byte nonce: `tcId 68: seal differs from ct ++ tag`. A loader that drops every `invalid` case: `key 24 or 32 bytes, Invalid: member 1 of 2: expected 0 > 0` (a row that compared two counts of one classification would have passed it). The duplicate-`tcId` row: not mutated. |
| `lib/client_hello.mdk`: the group offer and the entropy | `Config.groups` is the list of groups in order of preference; the default is `[X25519, Secp256r1]`, listed as 0x001d then 0x0017, and the first listed is the one shared, so the default hello lists both and shares X25519 alone (32 bytes), read back through `offerOf`; a group named twice is listed once at its first place; an empty list is refused at `named_group_list` and `start` ends `HelloUnwritable` with nothing transmitted. A list of `[Secp256r1]` alone lists it and shares it first (65 bytes starting 04). The group table names X25519 and secp256r1 by their codes, and secp384r1 (0x0018) none. `HandshakeEntropy` is `entropyLength` bytes: the random (32), the session id (32), the X25519 private key (32) and two P-256 candidates (64); one byte fewer is `EntropyShort`, one more `EntropyLong`; two candidates that are both outside [1, n - 1] (0 and n in either order) are `KeyRefused`, and a first candidate of 0 with the second in range is accepted. The P-256 key is the first candidate in range. A recording of 96 bytes of entropy has no candidates: the test kit appends one fixed tail of 64 bytes (the SHA-256 of each of two fixed strings, each in range), so X25519 sessions never read it and their bytes are the recorded ones. | `client_hello_test.mdk`: "domain: the default groups are X25519 then secp256r1, listed as 0x001d then 0x0017; a group named twice is listed once, at its first place; no group lists none", "domain: the group table names each group once by its code, and a code it lacks (secp384r1, 0x0018) names none", "domain: the default hello read back offers TLS 1.3 and 1.2, the six suites, x25519 and secp256r1 listed, x25519 alone shared, and no ALPN name", "domain: a group named twice is listed once and the first is shared; no group is refused by the codec at named_group_list, and the default groups are not", "a list of secp256r1 alone lists it and shares it first: one share of 65 bytes starting 04", "domain: the entropy is the random, the session id and the X25519 private key, in that order, then the P-256 candidates", "domain: one byte under entropyLength is EntropyShort, one over is EntropyLong, and an empty input is EntropyShort", "domain: P-256 candidates that are both out of range, 0 and n in either order, are KeyRefused; a first candidate of 0 with a second in range is accepted", "the P-256 key of the entropy is its first candidate in range", "domain: the recorded tail is the SHA-256 of each of its two labels, 64 bytes, and each of its two candidates is in [1, n - 1]"; `handshake_rules_test.mdk`: "domain: a group list that lists no group ends the engine at start with nothing transmitted, under either floor, beside a list that repeats a group, which lists it once" | the pin made `[X25519, Secp256r1]` (`pinnedGroups`): the replay of `openssl_session.json`, `3 of 3 rows failed`, `expected Bytes "16030100b0..."` (the ClientHello differs). The recorded entropy's X25519 key read from the P-256 candidate (`entropyShare e X25519 = e.p256Share`): the same replay, `3 of 3 rows failed`. The length refusals and the two-candidate rows: not mutated. The retry's share not P-256 (`Some group => Some group` made `Some _ => head groups`): `client_hello_test: expected Ok [ShareSeen { seenGroup = 23, seenLength = 65, seenFirst = Some 4 }] but got Ok [ShareSeen { seenGroup = 29, seenLength = 32, ... }]`. |
| `lib/handshake_rules.mdk`: the HelloRetryRequest and the group of a ServerHello | Under the default offer a HelloRetryRequest may ask for a group the hello listed and did not share, with no cookie (RFC 8446 § 4.1.4, § 4.2.8, read from the vendored text), and is answered by one second ClientHello holding that group's one share and no cookie; one naming the shared group is `GroupAlreadyShared`, one naming a group the offer did not list is `GroupNotOffered`, one asking for neither a group nor a cookie is `RetryChangesNothing`, each illegal_parameter, and each beside the retry that is accepted. A ServerHello after a retry for secp256r1 must select it: one selecting x25519 is refused (illegal_parameter) beside the ServerHello of secp256r1, which is accepted, and without a retry the x25519 hello is accepted. The rule that refuses it is a second line: a ServerHello of x25519 after a retry for secp256r1 is also `GroupNotOffered`, since the second hello shares secp256r1 alone, with the same alert, and only the class row tells the two apart. A second HelloRetryRequest is unexpected_message. The three new texts name their groups and clause: `GroupNotOffered` and `GroupAlreadyShared` the group, `GroupChangedAfterRetry` both groups and RFC 8446 § 4.2.8. | `handshake_rules_test.mdk`: "domain: a HelloRetryRequest may ask for a group the default offer listed and did not share, with no cookie; one naming the shared group, one naming a group no offer lists and one asking for nothing are illegal_parameter, each beside the retry that is accepted", "domain: the ServerHello after a retry for secp256r1 must select secp256r1: one selecting x25519 is GroupChangedAfterRetry (illegal_parameter), beside the ServerHello of secp256r1, which is accepted; without the retry the x25519 hello is accepted under the default offer", "domain: a HelloRetryRequest with a cookie is answered with one record of version 0x0303 holding the second hello, the same but for the cookie; a second HelloRetryRequest is unexpected_message"; `drive_test.mdk`: "domain: the text of every Reason names its value or its clause, and holds no bytes" (its rows for the three: the text is not empty, shows no `Bytes`, and holds the group or the clause as its needle) | a retry for the shared group accepted (`if elem code offer.sentShares` made `if False`): `x25519, whose share the hello holds: expected Some (IllegalParameter, Offered) but got None` and `expected Err (OfferMismatch (GroupAlreadyShared 29)) but got Ok ()`. An unlisted group accepted (`else if elem code offer.sentGroups` made `else if True`): `a retry naming a group the offer did not list (pin): expected Err (OfferMismatch (GroupNotOffered 23)) but got Ok ()`. The group change of the ServerHello not checked: `expected Err (OfferMismatch (GroupChangedAfterRetry 23 29)) but got Err (OfferMismatch (GroupNotOffered 29))`. A second retry accepted in the engine: `member 2 of 2: expected Some (UnexpectedMessage, State) but got Some (InternalError, Codec)`. The text of `GroupChangedAfterRetry` changed (`asked for a share of group` made `asked for a group`): `OfferMismatch GroupChangedAfterRetry: member 3 of 3: expected True but got False`. Three controls were run on the rules after `groupAmong` replaced their three lookups of a group, each red: a retry for the shared group accepted, the TLS 1.2 group check reading `sentShares`, and an unknown code accepted as X25519 (`Some (optionOr X25519 (groupOf code))`); the lists of `sharedGroupOf` and of `retryGroup` were not mutated since. |
| the retry that asks for a group and carries a cookie | A HelloRetryRequest that asks for secp256r1 and sends a cookie is answered by a second hello that holds the cookie extension and one 65-byte share of secp256r1, 04 first; a stateless OpenSSL server of P-256 alone (`-stateless -groups P-256`) sends exactly such a retry to the default offer and the session completes over group 0x0017, retried, and closes. The live row does not itself show that the server's retry carried both: the mutant below shows the cookie is needed, since without it the engine sees a second HelloRetryRequest. | `client_hello_test.mdk`: "the hello after a HelloRetryRequest that asks for secp256r1 and sends a cookie holds the cookie and one share, of secp256r1: 65 bytes starting 04"; `engine_live_test.mdk`: "live: a stateless server of P-256 alone asks the default groups for P-256 and sends a cookie in one HelloRetryRequest; the second hello holds both and the session completes over group 0x0017, retried, and closes" | the cookie dropped whenever a group is asked (`match flatMap (r => r.askedCookie) retry` made `match flatMap (r => if r.askedGroup == None then r.askedCookie else None) retry`): the client_hello row `member 1 of 2: expected Ok True but got Ok False` with the 29 other rows green, and the live row `the engine ended Some (AlertSent UnexpectedMessage (OutOfState SecondRetry))`. |
| the cost of a group retry | Over a retry for secp256r1 and its ServerHello, the ClientHellos the engine transmits hold one X25519 share and one P-256 share and the engine reaches handshake keys; after a second retry, a retry for x25519 or a ServerHello of another group after the retry, no second P-256 share is transmitted and no handshake keys are reached. That is all the row counts: it counts no key and no agreement. The bound of one P-256 key and one P-256 agreement per connection rests on reading the callers: `publicShare` is called in the share entry of `clientHelloMessage` (`lib/client_hello.mdk`) and in `clientFlight12` (`lib/engine.mdk`), and `agree` in `serverHello13` and `clientFlight12`; making the key of the entropy (`keyShareOf Secp256r1`) is two `scalarCheck`s and no scalar multiplication. It holds exactly for the default order of `groups`: `publicShare` is recomputed on each call, so with `Secp256r1` first the base-point product is computed again in the second hello after a cookie-only retry and again at a TLS 1.2 ClientKeyExchange, a constant number of products in all. | `hostile_peer_test.mdk`: "cost of the group retry: over a retry for secp256r1 and its ServerHello the ClientHellos the engine transmits hold one X25519 share and one P-256 share, and it reaches handshake keys; after a second retry, a retry for x25519 or a ServerHello of another group after the retry, no second P-256 share is transmitted and no handshake keys are reached" | not mutated against a repeated key or agreement: a mutant of `helloRetry` that builds the second ClientHello twice, so that it computes the P-256 public key twice, left this row green (the row is not what would catch it). |
| the group retry against `s_client` | A HelloRetryRequest for each group and each ServerHello after one for secp256r1, and a P-256 share of every class RFC 8446 § 4.2.8.2 refuses, are held to the verdict of `openssl s_client -tls1_3 -groups X25519:P-256` on the same recipe, or to an engine of the default groups, and are refused with silence after them: a retry for secp256r1 is answered by a second ClientHello; a retry for x25519 and one for secp384r1 are illegal_parameter; a ServerHello of secp256r1 after the retry waits; a second retry is unexpected_message; a ServerHello of x25519 after the retry is illegal_parameter; a P-256 share that is compressed, off the curve, of 64 bytes, of 66 bytes or with X = p is illegal_parameter. No row departs from `s_client` under TLS 1.3. The file is `openssl_client_alerts_p256.json`, made by `tls/testkit/gen/openssl_client_alerts_p256.py` from the recorded P-256 session, whose P-256 shares come from Python `cryptography`, which is OpenSSL 3.5.7; the generator run twice writes the committed file both times. | `hostile_peer_test.mdk`: "deviations of the group retry: a HelloRetryRequest for each group and each ServerHello after one for secp256r1, a P-256 share of every class RFC 8446 § 4.2.8.2 refuses included, are held to the verdict of OpenSSL's s_client offering X25519 and P-256, to an engine of the default groups, and refused with silence after it"; `tls/testkit/recorded_test.mdk`: "real tree: the row of openssl_client_alerts_p256.json names its generator, the recording its offer comes from, OpenSSL version, entropy source and what does not reach the file" | the second retry accepted in the engine (see the retry row): `handshake_rules_test` red. The rows of this test: not mutated. |
| `engine_sessions_p256.json` | Two sessions of the engine against `openssl s_server -tls1_3 -groups P-256 -ciphersuites TLS_CHACHA20_POLY1305_SHA256` on loopback (a P-256 leaf and an RSA-2048 leaf), made under the default groups and 160 bytes of entropy: the server answers the X25519 share with an 88-byte HelloRetryRequest naming group 0x0017 and no cookie, and agrees P-256 on the second hello. Each replays under the default groups in chunks of 97 and of 1 to the client bytes, the plaintext and the handshake the recording holds, naming P-256 after a retry, and the secrets of the key log OpenSSL wrote are the ones the session's bytes derive. The key log is graded by the code under test (the scripted peer derives with `key_share`); the secrets in it are OpenSSL's own. | `engine_test.mdk`: "recorded sessions of servers of P-256 alone: each completed row is a session, and each replays under the default groups in chunks of 97 and of 1 to its bytes, its plaintext and its handshake naming P-256 after a retry, and its key log's secrets are the ones its bytes derive"; `tls/testkit/recorded_test.mdk`: "real tree: the row of engine_sessions_p256.json names its recorder and its environment, OpenSSL version, the server of P-256 alone, the retry, entropy source, variation, and that its key log is graded by the code under test" | the replacement of the first hello by `message_hash` dropped in the transcript (a mutant in a scratch copy): the recorded P-256 replay red. |
| TLS 1.2: a ServerKeyExchange naming a group | A ServerKeyExchange is admitted iff its group is one the ClientHello listed and the group table names (X25519 or secp256r1): secp256r1 reaches the leaf's key under the default groups and is handshake_failure under the pin, as is a group nobody listed and one the offer lists and the table does not name; its text says the group was not listed and cites no clause of RFC 8446 (RFC 8422 § 5.4, from memory). Its point goes through the group's `peerShareOf` before the scheme and the signature: a P-256 point that is compressed, hybrid, off the curve, of 64 or 66 bytes, with X = p or Y = p, one byte or empty is illegal_parameter, each beside the point on the curve, which is taken to the leaf's key. The client then makes the key of that group at the ClientKeyExchange from the entropy it already holds, sends its 65-byte point (`10 00 00 42 41 04 ...`) and derives the master secret from `agree`. `maxServerKeyExchange` is 1097 bytes (1 + 2 + 1 + 65 + 2 + 2 + 1024: the params of a 65-byte point and a signature of an 8192-bit RSA key), one more is over the bound, and an X25519 ServerKeyExchange of 1065 bytes is read. | `handshake_rules12_test.mdk`: "domain: a ServerKeyExchange naming a group is admitted when the ClientHello listed it and the group table names it, and is handshake_failure otherwise: secp256r1 reaches the leaf's key under the default groups, and is refused under the pin, as is a group nobody listed and one the offer lists and the table does not name", "domain: a P-256 point of a ServerKeyExchange is refused as illegal_parameter before the scheme and the signature when it is compressed, hybrid, off the curve, of 64 or 66 bytes, with X = p or Y = p, one byte or empty; a point on the curve is taken to the leaf's key", "domain: the text of a ServerKeyExchange group refusal says the group was not listed, and cites no clause of RFC 8446"; `handshake_test.mdk`: "domain: hello_request and server_hello_done have no body, client_key_exchange holds a point of at most 255 bytes, and a server_key_exchange the params of a 65-byte point and a signature of an 8192-bit RSA key; one byte over each is refused"; `messages12_test.mdk`: "domain: a ServerKeyExchange of secp256r1 and an 8192-bit RSA signature is read, and one byte more is over the bound of its type, which is the largest point's: a ServerKeyExchange of X25519 with one byte more than that signature is read" | a P-256 SKE accepted when unlisted (`if elem code offer.sentGroups` made `if True`): `secp256r1 under the pin, which lists X25519 alone: expected Some (HandshakeFailure, KeyExchangeGroupRefused 23) but got Some (UnsupportedCertificate, KeyExchangeRefused (KeyRefused (NotOnCurve "P-256")))`. An unknown code accepted (`groupOf code` made `Some (optionOr X25519 (groupOf code))`): `secp384r1 (0x0018), listed and not named by the table: expected Some (HandshakeFailure, KeyExchangeGroupRefused 24) but got Some (IllegalParameter, OfferMismatch (ShareRefused (WrongLength "x25519 public key" 32 97)))`. The group check reading `sentShares` again: `secp256r1 (0x0017), listed, a point on the curve ...: expected Some UnsupportedCertificate but got Some HandshakeFailure`. A compressed point taken as an X25519 share: `a point compressed: 03 and X, 33 bytes: expected Some (IllegalParameter, True) but got Some (UnsupportedCertificate, False)`. The bound back to a 32-byte point (`largestPointSize = 32`): `the bound of server_key_exchange ...65-byte point...: expected 1097 but got 1064`, `expected Ok 1097 but got Err (MessageTooLarge 1 "length" 1097 1064)` and `CodecRefused12 (MessageTooLarge 92 "length" 1098 1064)`. |
| `engine_sessions12_p256.json` | Three sessions of the engine against `openssl s_server -tls1_2 -groups P-256` on loopback, made under the default groups and 160 bytes of entropy, each naming group 0x0017 with no retry: a P-256 leaf with 0xcca9, an RSA-2048 leaf with 0xcca8 (RSASSA-PSS) and a P-256 leaf with 0xc02b. Each replays in chunks of 97 and of 1 to the client bytes and the plaintext, and the master secret the engine derives is the `CLIENT_RANDOM` line of the server's key log (`masterMatches`); the master secret rests on the code under test for the derivation and on OpenSSL's own log for the value. | `engine12_test.mdk`: "replay: the sessions of TLS 1.2 against a server of P-256 alone replay in chunks of 97 and of one to the bytes the engine sent and the data it delivered, each agreeing TLS 1.2, its suite and scheme and group 0x0017 with no retry, and each key log's CLIENT_RANDOM master secret is the one its bytes derive"; `tls/testkit/recorded_test.mdk`: "real tree: the row of engine_sessions12_p256.json names its recorder and its environment, OpenSSL version, the TLS 1.2 server of P-256 alone, entropy source, variation, and that its master secret is graded by the code under test" | the ClientKeyExchange built from the X25519 share for a P-256 exchange: `p256_12_ecdsa_chacha, chunks of 97: member 1 of 4: expected Bytes "16030100c7...": 6 of 9 rows failed`, the X25519 sessions of the same file unchanged. `agree` taken over the X25519 key and the P-256 peer: the same rows. The pin dropped from `recorded12Config` was run against the replay of `engine_sessions12.json`, the X25519 sessions, not this file: `recorded sessions of TLS 1.2: ... member 2 of 2: 6 of 6 rows failed: rsa_pss, chunks of 97: ... expected Bytes "16030100c5..."`. |
| TLS 1.2 against `s_client`, naming P-256 | A ServerKeyExchange of a well-formed flight naming secp256r1, and each with a point of a class this client refuses or a group it did not list, is held to the verdict of `openssl s_client -groups X25519:P-256` or to the clause it departs on (`openssl_client_alerts12_p256.json`, made by `tls/testkit/gen/openssl_client_alerts12_p256.py` from the recorded TLS 1.2 P-256 flight; the generator run twice writes the committed file both times). The baseline and the points off the curve, of 64 bytes, of 66 bytes and with X = p are equal to `s_client`'s verdicts. Four rows are departures, each held to differ from the fixture's verdict (the row fails if OpenSSL's verdict becomes ours), each named in the test's table and not in the JSON: a compressed point (`s_client` continues with its flight; this client illegal_parameter, since RFC 8446 § 4.2.8.2 fixes the one form and RFC 8422 § 5.4, from memory, lets a TLS 1.2 server send it); a hybrid point, 06 or 07 (the same); the single byte 00 (`s_client` internal_error; this client illegal_parameter, as for every point it refuses); and a ServerKeyExchange naming secp384r1, which nobody listed (`s_client` illegal_parameter; this client handshake_failure). None of these is the behaviour of OpenSSL as a server, which accepts a compressed or hybrid client point under TLS 1.2 (measured, and not a rule of this client). | `hostile_peer_test.mdk`: "deviations of TLS 1.2 naming P-256: the ServerKeyExchange of a well-formed flight, and each with a point of a class this client refuses or a group it did not list, are held to the verdict of OpenSSL's s_client offering X25519 and P-256, or to the clause they depart on, and refused with one alert in the clear and silence after it"; `tls/testkit/recorded_test.mdk`: "real tree: the row of openssl_client_alerts12_p256.json names its generator, the recording its offer comes from, OpenSSL version, entropy source and what does not reach the file" | a compressed SKE point accepted: `hostile_peer_test: 1 of 9 rows failed: ... a point compressed: 02 or 03 and X, 33 bytes`, with `handshake_rules12_test` red. The other rows of this test: not mutated. |
| live: OpenSSL 3.5.7 and the P-256 groups | On loopback against `openssl s_server`, each row's suite and group as measured. TLS 1.3, `-groups P-256`, a P-256 leaf: `Established` with 0x1303, group 0x0017, retried, data both ways, a KeyUpdate each way, close_notify, and a key log equal to the derived secrets; an RSA-2048 leaf the same with CertificateVerify rsa_pss_rsae_sha256; a stateless server (the retry row above); the blocking driver against such a server completes TLS 1.3, 0x1303, group 0x0017, retried, with a line sent and its reversal received. A server of OpenSSL's own groups takes the default offer's X25519 share with no retry, in the engine's live rows and through the blocking driver. A server of P-256 alone refuses the pin's offer with its handshake_failure. TLS 1.2, `-groups P-256`: a P-256 leaf with ChaCha20-Poly1305 completes 0xcca9 and with `-cipher ECDHE-ECDSA-AES128-GCM-SHA256` 0xc02b, an RSA-2048 leaf 0xcca8 (RSASSA-PSS), each with group 0x0017 and no retry, data both ways over `-rev`, close_notify both ways and the master secret equal to the key log's; a server of OpenSSL's own groups with a P-256 leaf takes the client's order, so the default offer agrees X25519: 0xcca9, and 0xc02b under `-cipher`; the pin against a P-256 leaf is the server's handshake_failure. | `engine_live_test.mdk`: "live: a server of P-256 alone ends the pinned groups (X25519 alone) with its handshake_failure alert, and completes the default groups after its HelloRetryRequest for P-256: group 0x0017, retried, data both ways, a KeyUpdate each way, close_notify, and the key log", "live: a server of P-256 alone with an RSA-2048 leaf completes the default groups after its HelloRetryRequest for P-256, CertificateVerify rsa_pss_rsae_sha256", "live: a server of OpenSSL's own groups takes the X25519 share of the default groups with no HelloRetryRequest", "live: a TLS 1.2 server of P-256 alone with a P-256 leaf completes the default groups with a P-256 key exchange: group 0x0017 and no retry, ECDHE-ECDSA-CHACHA20-POLY1305 and ECDHE-ECDSA-AES128-GCM-SHA256, data both ways over -rev, close_notify, and the key log's master secret", "live: a TLS 1.2 server of P-256 alone with an RSA-2048 leaf completes the default groups with a P-256 key exchange signed with RSASSA-PSS: group 0x0017, ECDHE-RSA-CHACHA20-POLY1305", "live: a TLS 1.2 server of OpenSSL's own groups with a P-256 leaf takes the client's order, so the default groups agree X25519: ECDHE-ECDSA-CHACHA20-POLY1305, and ECDHE-ECDSA-AES128-GCM-SHA256 under -cipher"; `client_live_test.mdk`: "live: a TLS 1.2 server of AES-128-GCM with a P-256 leaf completes the default offer, which lists P-256, with the X25519 key exchange the client's order puts first: the handshake names TLS 1.2, ECDHE-ECDSA-AES128-GCM-SHA256 and X25519, and a line sent comes back reversed", "live: a server of P-256 alone answers the default offer's X25519 share with a HelloRetryRequest, and the second ClientHello's P-256 share completes: TLS 1.3, TLS_CHACHA20_POLY1305_SHA256 and P-256 after a retry, a line sent and its reversal received; a server of OpenSSL's own groups keeps the X25519 share with no retry", "live: a TLS 1.2 server of P-256 alone is completed by the default offer with a P-256 key made at the ClientKeyExchange, naming group 0x0017 with no retry: 0xcca9 with a P-256 leaf, 0xc02b with AES-128-GCM, 0xcca8 with an RSA-2048 leaf; a TLS 1.2 server of OpenSSL's own groups with a P-256 leaf keeps X25519" | the live rows are not mutated one by one. The cookie mutant of the retry row reds the stateless row; the pin dropped and the X25519 key read from the P-256 candidate (the first row of the offer) red the replays, which the live rows do not run. The pinned twin of the AES-128-GCM row, `aes12_ecdsa`, keeps its handshake_failure. |

The constant-time audit and the type-level claims about `Prk`, `AeadKey`,
`TrafficKey`, `Iv` and `MacKey` are in `xcrypto/README.md`, "Derivations", and
those of `MasterSecret` and the TLS 1.2 PRF in "The TLS 1.2 PRF"; those of the
AES-128-GCM modules are in "AES-128-GCM".

## Not claimed

- **Constant time, for anything in `tls/`.** `tls/lib` holds no secret byte once
  a key is made: every key, IV and traffic secret in it is an opaque `xcrypto` type (a record key is a `TrafficKey` of either AEAD; the explicit nonce of a TLS 1.2 record is public), and what it
  branches on is plaintext and public lengths, the padding scan of
  `record_protection.mdk` included (it reads the inner plaintext after the tag
  verified, and the peer sees the padding length by the protocol's design). The
  `Bytes` in it that come from a key are the client's Finished (in `VerifyData`
  under TLS 1.3, and the 12 bytes `clientVerifyData` gives under TLS 1.2), which
  is public once sent, and the private-key bytes inside the `entropyLength` bytes
  `handshakeEntropy` takes (32 of X25519 and two candidates of 32 for P-256),
  which `lib/client_hello.mdk` slices and gives to `keyShareOf`. For P-256
  `keyShareOf` branches on the range verdict of a candidate, which it takes from
  the audited `scalarCheck` and so declassifies there; the audit does not enter
  `keyShareOf` ("The unheld arms of the key share's audit"). So there is
  nothing else in it to time.
  The constant-time claims are `xcrypto/`'s, for the inputs its probes run.
- **Audit, or proof of security.** No one outside the project has audited it.
  Agreement with RFC 8448, with OpenSSL and with Python `cryptography` shows
  agreement with those, not that the code is safe.
- **That a `Protection` is used once.** A state value used twice seals two
  records under one nonce, and nothing in the type stops it; only the state that
  `protect` or `unprotect` returns may be used again. The obligation is the
  caller's: each direction's `Protection` must live in exactly one mutable cell. The
  same holds for a `Protection12`, and under AES-128-GCM a repeated nonce also
  gives up the hash key, which lets a forger make a tag
  (`xcrypto/lib/aes_gcm.mdk`, "What this module does not protect").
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
  unexpected_message and on send as a local refusal (`internal_error`); under
  TLS 1.3 nothing here sends or reads one, and under TLS 1.2 the engine sends
  and reads one in the clear only.
- **`protectionAt` refuses only a negative number.** `sequenceLimit` is
  2^62 - 1, the largest `Int`, so no larger start can be written; a state at the
  limit is refused by `protect` and `unprotect`. That is ChaCha20-Poly1305's
  limit; a key of AES-128-GCM is refused at 2^24 ("The usage limit of
  AES-128-GCM").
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
  `cryptography` 43.0.0. `engine_sessions12.json`, `engine_sessions_aes.json`
  and `openssl_client_alerts12.json`, and the four files of the P-256 groups,
  are that version's too. The live rows of
  AES-128-GCM are against that one OpenSSL, on loopback, with servers it
  restricts to one suite (`-ciphersuites`, `-cipher`) or leaves with its own list.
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
- **A ServerHello's legacy_version.** With supported_versions present, a value
  other than 0x0300 is ignored (RFC 8446 § 4.2.1); without it, under the floor
  `Tls12`, it must be 0x0303.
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
  `openssl_client_alerts.py`, `openssl_client_alerts12.py`, or the entries of
  `record_loopback.mdk` and `record_engine.mdk` that write
  `openssl_session.json`, `engine_sessions.json`, `engine_sessions12.json` and
  `engine_sessions_aes.json` (`MEDAKA_RECORD=aes`; the live tests call the
  functions the recorders share); the ledger holds the
  files, not how they were made. `record_protection12_test.mdk` runs
  `record_vectors12.py` twice into a scratch directory.
- **The size and the keys of the fixtures.** `tls/test/recorded/record_vectors.json`
  is 4303245 bytes (its `RECORDED.toml` row), each test of
  `record_protection_test.mdk` that uses `withVectors` parses it, and the ledger
  test hashes it. The recorded sessions and that file are test data: the entropy
  of each recorded session is SHA-256 of a public string its ledger row names,
  every key log is in the file, and the authority's keys are not committed.
- **That a test is turned red by a change to the code, beyond the controls
  named.** A row of the first table says its test passes; whether a change to
  the code turns it red is not held by a committed check. A row of the table of
  TLS 1.2 names a control, a one-line change made in place, seen red, then
  restored. Those runs were by hand, one at a
  time, and no committed check repeats them. A row whose control reads `none` or
  `not mutated` has not been seen red.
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
  person runs and three dated records of one run each, from one network, on two
  days: `survey/RESULTS-2026-11-25.md`, whose client offered TLS 1.3 alone,
  `survey/RESULTS-2026-11-25-tls12.md`, whose client offers both versions, and
  `survey/RESULTS-2026-11-26.md`, whose client offers the default of six suites
  and two groups. None has an `s_client` run beside it except the first, and
  the first two clients offered ChaCha20-Poly1305 alone and listed X25519 alone
  (the records say so). A client that offers ChaCha20-Poly1305 alone may be
  refused by a real server: one with no TLS 1.3 and an RSA certificate is
  reached under TLS 1.2 (`www.eff.org`), and one with an ECDSA P-256
  certificate and no TLS 1.3 was refused with handshake_failure (`nginx.org`).
  The third record reached all 28 hosts: 25 with 0x1303 and one with 0x1301
  over TLS 1.3, `www.eff.org` with 0xcca8 and `nginx.org` with 0xcca9 over
  TLS 1.2, all with X25519 and no retry. How many hosts of a larger list the
  AES-128-GCM suites reach is not measured: the one host that took 0x1301 is
  `www.amazon.com`.
- **A server with an ECDSA P-256 certificate that speaks no TLS 1.3.** Under
  the default groups the offer lists secp256r1, and an OpenSSL 3.5.7 `s_server`
  with such a certificate and `-groups P-256` completes under TLS 1.2 (0xcca9
  and 0xc02b) in the live rows; under the pin it answers handshake_failure, as
  it did. The host of the TLS 1.2 survey record whose certificate is ECDSA P-256
  and that was refused (`nginx.org`) is reached by the default offer: the record
  of 2026-11-26 completed it over TLS 1.2 with 0xcca9 and X25519, so the
  server took the client's first group and no P-256 key exchange with a real
  host was seen (the host's certificate was not read again in that run). Nothing here signs an ECDSA ServerKeyExchange but the loopback
  server of the rows.
- **The hash of the curve in a TLS 1.2 ServerKeyExchange.** An ECDSA signature
  keeps x509's rule that its hash is the curve's, so a P-384 key under the
  SHA-256 scheme is refused where RFC 5246's looser rule (from memory) would take
  it. No row holds this, and it was not compared with `s_client`.
- **A second draw of entropy.** The ClientKeyExchange carries the public share
  of one ephemeral key of the ServerKeyExchange's group, made from the entropy
  drawn at `start`: one key per connection and group, and `HandshakeEntropy` is
  `entropyLength` bytes, 160 (the random, the session id, the X25519 key and two
  P-256 candidates). Only the length refusals vary that.
- **A refused entropy, and the key of P-256.** A P-256 key is the first of two
  32-byte candidates in [1, n - 1] (the testing-candidates method of FIPS 186-5,
  from memory). The range verdict of the first candidate is branched on outside
  the audit and so is public; the key kept is another candidate when it fails,
  which uniform bytes do with probability below 2^-32, and that the verdict says
  nothing of the key kept is reasoned, not held by a test. Both candidates out of
  range, which uniform bytes give with probability below 2^-64, is judged when
  the entropy is made: `handshakeEntropy` gives `KeyRefused`, a value, and
  nothing in `tls/lib` panics. The blocking driver's `freshEntropy`
  (`tls/shell/client.mdk`, not changed) stops the program on any refused
  entropy, and what it prints is the constructor line, not the `Display`
  sentence: a probe that formats the refusal as `client.mdk` does printed
  `KeyRefused (OutOfRange "the count of nonzero P-256 private key candidates below the group order" 1 2 0)`
  (the shell itself was not run). So a connection stops the program with a
  probability below 2^-64 even when it would never share P-256, and the shell's
  own comment that a refused draw would be a broken host is true only up to that
  probability. A random source stuck at all zero bytes or at all 0xff bytes is
  refused when the entropy is made, so it stops the program: 160 bytes of each
  were run once, in scratch probes, and no committed test draws them. A source
  stuck at any other constant gives candidates in range and is not refused. The
  non-blocking driver takes its entropy from the same function.
- **The unheld arms of the key share's audit.** (a) `keyShareOf Secp256r1`
  with a tainted input: it branches on the range verdict, and the probes call it
  with public bytes. (b) `agree`: no probe calls it, because it is the
  declassification; `key_share_test` holds it. (c) The P-256 arm of `shared`
  under a tainted key: held by the P256 row's `scalarMult` over tainted keys and
  by the arm's one call over public values in the derive and PRF probes, not by
  an audit of `shared` itself. (d) The arms of `sharedCheck` that give 0 for a
  P-256 secret at infinity and for `NoSecret`: no probe reaches them; the 1 for
  infinity is held by the P256 row and the mismatch by `key_share_test`. A
  product at infinity is not reachable through `agree` by this reasoning, which
  no test checks (a key share holds a scalar in [1, n - 1] and a peer share a
  point of order n, the cofactor of SP 800-186 being 1, from memory), so
  `SharedPointAtInfinity` out of `agree` has no row, and `p256_test` grades that
  verdict on `lib.p256` alone. `sharedSecretBytes` of `NoSecret` is 32 zero
  bytes; `agree` returns `Err` for it and never reaches that arm. A review read
  each arm and found constructor dispatch, `bitXor` or the intended
  declassification branch; that reading is not a test.
- **The independence of the P-256 oracles.** `vartime/ec.mdk`, `testkit.refnum`,
  pure-Python integers, Wycheproof (C2SP) and `openssl ecparam` (for p, n, b and
  G, compared once by hand, not by a test) are the independent oracles. Python `cryptography`
  43.0.0 is OpenSSL 3.5.7's: where it makes a P-256 point (the generators, through
  `p256_points.py`) it is not independent of the peer. The scripted peer's P-256
  shares, and the key it derives with, are made by the code under test
  (`key_share`), so the OpenSSL recordings and the live rows carry the
  correctness claim of the exchange and the scripted rows carry verdicts only.
  The constants G, 2G, n and p typed in `tls/test` are typed from memory, and
  were compared with Python once by hand, not by a test; a wrong n would make the rows at 0 and n
  disagree with `key_share`, and the base point is checked to lie on the curve.
- **The clauses of the P-256 documents.** RFC 8422 § 5.1.1, § 5.4 and § 5.7,
  RFC 5246 § 7.4.3 and § 7.4.7, RFC 7301 § 3.1, SEC 1 § 2.3.3, § 2.3.4 and
  § 3.2.2, SP 800-56A § 5.6.2.3 and § 5.7.1.2, FIPS 186-5, SP 800-186 § 3.2.1.3
  and the formulas of Renes, Costello and Batina (2016) are from memory wherever
  a comment, a text or this file cites them. Measured, not remembered: the codes
  and wire layouts (against OpenSSL 3.5.7). RFC 8446 is read from the vendored
  text.
- **The 263 cases of `ecdh_secp256r1_test.json` that are not graded.** Their
  public is a DER `SubjectPublicKeyInfo`, which a TLS key_share never carries;
  they are counted, and no `SubjectPublicKeyInfo` is read on this path. Which
  they are is read off the file's prefix, and no test grades them.
- **P-384 and P-521.** Neither is listed or built: a ServerKeyExchange that names
  secp384r1 is handshake_failure and a retry that names it is `GroupNotOffered`.
- **The cost of P-256 on another machine.** 6.8 to 8.4 ms per scalar
  multiplication, 3.8 to 4.6 times X25519's, is three runs on one loaded box;
  another machine is not measured, and the test holds only the bound of ten.
  That one retry costs one P-256 key and one agreement, and that a bad point
  costs a field check and no multiplication, rest on reading the code ("the cost
  of a group retry"), not on a count.
- **What this subset of TLS 1.2 does not do.** No resumption (an echoed session id
  and a session ticket are refused), no renegotiation, no RSA key exchange, no
  DHE, no CBC, no compression, no session tickets, no False Start. A HelloRequest
  after the handshake is answered by one warning no_renegotiation each, and
  OpenSSL's `s_server` then ends the connection, so that the session goes on is
  held by the flight rows and not against `s_server`.
- **Departures from `s_client`.** The tables "The TLS 1.2 deviation rows" and
  "The P-256 deviation rows" name them: a non-empty renegotiation_info
  (handshake_failure here, illegal_parameter there), no extended_master_secret
  and an echoed session id (refused here, continued there), a HelloRequest
  during the handshake (refused here), under the pin a ServerKeyExchange group
  of P-256 (handshake_failure here, illegal_parameter there), and under the
  default groups a compressed or a hybrid P-256 point of a TLS 1.2
  ServerKeyExchange (illegal_parameter here, accepted there, though RFC 8422
  lets a TLS 1.2 server send either, from memory), the single byte 00
  (illegal_parameter here, internal_error there) and a ServerKeyExchange naming
  secp384r1 (handshake_failure here, illegal_parameter there). Each is stricter
  here, or the same refusal under another alert. Under TLS 1.3 the P-256 rows
  have no departure.
- **Records interleaved between the fragments of a handshake message.** RFC 5246
  § 6.2.1 (from memory) allows them, as the text of `HandshakeInterleaved12`
  says; the engine refuses them, and no row of the deviation table holds that
  against `s_client`.
- **A text under TLS 1.2 that cites RFC 8446.** A refusal made before the
  ServerHello settles the version says "the TLS 1.3 codec" and cites RFC 8446
  § 4, § 5, under every floor (a malformed hello, a block cut to one byte).
  `SequenceExhausted` and the `Ending` texts (`Shutdown`, `Canceled`,
  `AlertReceived`) cite RFC 8446 on a TLS 1.2 connection too. The text of
  `AeadLimitReached` cites RFC 8446 § 5.5 under TLS 1.2 as well and says why: it
  is the limit RFC 8446 states for TLS 1.3, which this client keeps under TLS
  1.2 as its own policy. The text of `BadTag12` cites RFC 5246 § 6.2.3.3 and
  RFC 7905 § 2 for a record of either AEAD, and RFC 7905 is ChaCha20-Poly1305's:
  under AES-128-GCM it names a clause that is not the record's.
- **An ALPN list that fits the extension but not one ClientHello record.** It
  passes `checkedOptions`, opens the socket and ends `NotStarted` with nothing
  sent; refusing it before the dial would need a trial ClientHello.
- **An unwritable `ServerIdentity`.** It ends `HelloUnwritable`, and `NotStarted`
  through a driver, with nothing sent: an engine that sent an alert before its
  hello would have transmitted a plaintext fatal alert as the connection's first
  bytes. No row names an identity case, and `serverIdentity` validates names, so
  no path to it from a driver was found.
- **The clauses of the TLS 1.2 RFCs.** RFC 5246, RFC 5746, RFC 7301, RFC 7627,
  RFC 7905 and RFC 8422 are not on the machine that wrote this: each clause cited
  in a comment, a text or this file is from memory, except where a control holds
  the behaviour against OpenSSL 3.5.7 (the key log's master secret, the `-msg`
  lines, the verdicts of `s_client`). Only RFC 8446 is vendored.
- **The clauses of the AES-128-GCM documents.** RFC 5288 § 3 (the explicit
  nonce and the key block's cut), RFC 5289 § 3.2, RFC 5116 § 5.1, SP 800-38D
  § 5.2.1.1, § 6.2, § 6.4, § 6.5 and § 7, and FIPS 197 § 5.1 and § 5.2 are from
  memory, wherever a comment, a text or this file cites them; so are the GCM test
  cases 1 to 4 of McGrew and Viega, which were written from memory and equal
  Python `cryptography`'s output. What was measured and not remembered: the suite
  codes (`openssl ciphers -V`), the form of the TLS 1.2 record and its 40-byte
  key block (a run against OpenSSL, and the P_SHA256 of a Python script and
  `openssl kdf`), and the values of the vectors (FIPS 197 and the test cases
  against `cryptography`).
- **Independence of the AES-128-GCM oracles.** Python `cryptography` 43.0.0 runs
  AES-GCM in OpenSSL 3.5.7, which is also the peer of every live row, so its rows
  (`record_vectors_gcm.json`, the Python rows of `xcrypto/test/aes_gcm_test.mdk`)
  are not an independent check of OpenSSL's AES-GCM; the ledger says so. The
  independent ones are FIPS 197, the GCM test cases 1 to 4, the test-local
  table-driven AES and bit-serial GHASH, and RFC 8448's records, which are NSS's.
  Wycheproof's `aes_gcm_test.json` is vendored and graded; it is third-party
  data, not made with this code or with the peer, and whether any of its cases
  was derived from OpenSSL was not checked: its cases with AES-128 keys and 12-byte nonces are encryptions graded
  against `seal` and `open`; its cases with another nonce length or with AES-192
  or AES-256 keys are graded as refusals of the constructor, not as encryptions.
  No CAVP file is vendored.
- **The timing of the multiplier.** GHASH, Poly1305, X25519 and the field of
  P-256 multiply `U64` words (`field_p256` uses `U64 *`; `mulWide` is not
  used), and every `U64 *` of `xcrypto` is a machine multiplication whose
  latency this project assumes independent of its operands. That is said, not
  proved: the audit finds no branch or address that depends on a secret, and
  does not see `u64`'s boxed cell (`xcrypto/README.md`, "What is not claimed").
- **AES-256, the `*_SHA384` suites, CCM.** None is built, and no row refuses
  them beyond the offer not naming them: a server that insists on one ends the
  handshake with its own handshake_failure.
- **The throughput of AES-128-GCM.** One measurement, three runs of a native
  bench of 64 records of 16 KiB on a box at a load of 5 to 9, gave sealing at
  0.188, 0.189 and 0.214 seconds per MiB for AES-128-GCM against 0.132, 0.142
  and 0.197 for ChaCha20-Poly1305 in the same binary (`xcrypto/README.md`,
  "AES-128-GCM"). It is not a promise, and no test holds it.
- **A received explicit nonce is read, not checked.** The 8 explicit bytes of a
  TLS 1.2 AES-128-GCM record are taken as the nonce whatever they hold: the tag
  and the additional data, which carries this side's sequence number, judge the
  record. So a record that repeats the previous explicit nonce, all zeros
  included, opens, and a server that reuses an explicit nonce under one key gives
  up its direction to forgery, which this client cannot see. It is bounded, not
  open: the same bytes at the next sequence number do not open. The module doc
  of `record_protection12.mdk` states the rule (the explicit bytes are read, not
  compared, because OpenSSL sends a counter from a random start). OpenSSL's
  counter never repeats, so no live row meets the case.
- **The usage limit is this client's own policy, in both directions.** AES-128-GCM
  is refused at sequence number 2^24 under TLS 1.3 and under TLS 1.2, on sending
  and on receipt (RFC 8446 § 5.5 says up to 2^24.5 full-size records of AES-GCM
  may be encrypted on a connection, and that implementations SHOULD do a key
  update before the limit: it speaks to the sender). So a conforming TLS 1.2 server, which
  has no key update, or a TLS 1.3 server that never sends one, can have its
  connection ended with internal_error after 2^24 records, about 256 GiB of full
  records. No row reaches the limit through the engine, which would take about
  16 million records; the record layer is held at the limit by its rows.
- **No automatic KeyUpdate at the limit.** The limit ends the connection loudly;
  TLS 1.2 has no key update to send. The sender's side of a KeyUpdate that
  would avoid the limit is not built.
- **The seal limit of 2^36 - 32 bytes.** `xcrypto/lib/aes_gcm.mdk` refuses a
  plaintext over it (SP 800-38D § 5.2.1.1, from memory). It is held by reading
  only: no row seals that much, and no constant is exported to name it.
- **The fragment under 24 bytes of a TLS 1.2 AES-128-GCM record.** The engine
  refuses it as bad_record_mac before the AEAD sees it. The AEAD refuses the
  same bytes with the same verdict and size, so no row can tell the shortcut from
  its absence, and the rows hold the verdict at 0, 8, 16 and 23 bytes beside 24.
- **The type axis of the foreign-nonce row.** The foreign rows of
  `record_vectors_gcm.json` are all application_data, so the assertion in
  "gcm foreign: the same record with one explicit byte changed does not open"
  that the selection keeps every content type cannot fail on today's file. It is
  a guard for a file that gains a second type.
- **The bytes the TLS 1.3 file's AES rows carry.** The AES rows of
  `record_protection_test.mdk` keep their digest check when a row's `record`
  field is absent, so the half of "gcm rows: protect makes every generated
  record" that compares the bytes the file writes is not mutated: a file without
  those bytes stays green.
- **The key block of the scripted peer as a grader of the TLS 1.2 key log.** The
  key log of a TLS 1.2 session holds the master secret, which does not depend on
  the AEAD, so `masterMatches` cannot tell a key block cut for the wrong AEAD.
  The cut is held by the scripted peer's row and by the live row of TLS 1.2.
- **The path of the limit through the offer.** The offer decides only which AEAD
  a key is made for; the limit is read from the key. No row mutates a path from
  the offer to the limit, and the recorded AES sessions are too short to reach it.
- **The wall-clock rows.** The scaling row of `handshake_test.mdk` and of
  `messages_test.mdk`, and the alert-timing row of `client_async_live_test.mdk`,
  each failed once under load and passed alone: they read the clock.
- **That anything here is run.** None of the tests above is an enrolled gate:
  `medaka gate explain` of `xcrypto/lib/aes.mdk`, `xcrypto/lib/p256.mdk` or
  `tls/lib/client_hello.mdk` says UNMAPPED, which fails open to the whole suite, and nothing in CI runs
  them. They were run natively by hand, alone, on one box.
- **The controls of the offer rows of TLS 1.2.** The rows "the offer by floor",
  "the offer read back" and "the offer, the defaults" of the second table keep
  the controls they were written with. Their tests were rewritten to read their
  lists through `offeredSuites` and the pin, and the control lines were not seen
  again, so a quoted line of those rows may differ from today's failing line.
- **Which suite a server other than OpenSSL 3.5.7 takes from the default
  offer.** The live row holds that a server with OpenSSL's own TLS 1.3 list, in
  which ChaCha20-Poly1305 comes before AES-128-GCM, agrees
  `TLS_CHACHA20_POLY1305_SHA256` from the default offer. That list gives the
  same answer whether the server follows the client's order or its own, so no
  row holds that a server takes the client's order; a server that prefers
  AES-128-GCM, a TLS 1.2 server of either order (measured once by hand, held by
  no row) and every server of another implementation are not held. The default
  offer lists ChaCha20-Poly1305 first so that a server that follows the
  client's order picks it; a server that does not may pick AES-128-GCM.
- **The wording of OpenSSL's `-msg` lines.** The live rows match OpenSSL 3.5.7's
  text; another minor may spell it differently.
- **Rows of TLS 1.2 with no control.** Held by a row and not seen red under a
  change: the rules for the suite, the compression method, the point formats and
  the server_name of a ServerHello; the bounds of a CertificateRequest and of a
  Certificate's list, and the bounds of 0 and 256 bytes of the four types of
  RFC 5246 that TLS 1.3 dropped; the alignment of the server's change_cipher_spec;
  the values `negotiated` gives; the record limits of a TLS 1.2 record (a
  handshake or alert record over 2^14 - 16 bytes of plaintext is
  record_overflow, held by `engine12_test.mdk` "live flight: a TLS 1.2 record is
  held to lib.record's limits", which is no row of the claims table); a
  HelloRetryRequest that selects 0x0303; a server KeyUpdate or change_cipher_spec
  in a connected TLS 1.2 session; the rows of the TLS 1.2 states other than the
  one after the Certificate; `masterMatches` and the P-256 live row (the server's
  refusal); a signed ServerKeyExchange with a low-order point, which reaches
  `agree`'s zero check after the signature and whose alert (illegal_parameter)
  no row drives; the `-verify 1` row; the fence's row of `xcrypto.lib.prf`; `Protection12` having no
  `impl`; and the text of `HandshakeInterleaved12`. The signature_algorithms
  bound of a CertificateRequest was not probed against `s_client`.
- **That the TLS 1.3 identity holds beyond its rows.** The three recorded
  TLS 1.3 files equal their earlier form, and the earlier forms of the hostile,
  alert-class, engine and handshake-rule tests of TLS 1.3, copied and changed
  only to take the pin, passed against the library at one earlier commit. Both
  were done by hand, once, with a diff and a copy: no test holds either. The
  tests above hold the pin's ClientHello and the replays. The same holds for the
  AES-128-GCM suites: the recorded files of ChaCha20-Poly1305 (and the TLS 1.2
  sessions) are byte for byte what they were before the AES suites, which a
  `git diff` over `tls/test/recorded/` shows as added files only, and no test
  holds that beyond the replays under the pins.
- **Other machines and the bundle's licence.** `systemRoots` reads the paths of
  a Linux system; macOS and a bundle other than the Debian one the tests vendor
  are not tried. Whether the vendored bundle may be vendored whole under its
  licence (MPL-2.0) is the project's open question, and nothing here claims it.
