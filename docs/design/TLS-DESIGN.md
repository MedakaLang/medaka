# A TLS 1.3 client in pure Medaka

Status: DESIGN, 2026-11-16. The primitives, the `x509` reader with signature
verification and path validation, and the `tls` codec, key schedule, record
protection and client engine, the trust store and the two drivers are built
(§ 8), and so is a narrow subset of TLS 1.2 on the same engine (§ 5.1); the
interoperation survey of real hosts is a manual script and two dated records
(`tls/survey/`), not a gate. No tracking issue yet:
the GitHub organisation is flagged, so issues are drafted as files and filed when it is
restored.

## 1. What this is

A TLS 1.3 client, written in Medaka, shipped as packages beside `pds/`,
`sqlite/`, `gzip/` and `parsec/`. It closes the largest hole in the ecosystem:
today nothing in the tree can make an outbound HTTPS request.

Four decisions were made with Val on 2026-11-16 and are not reopened here.

- **Outside the stdlib.** The stdlib is for things other people can safely
  reach for. An unaudited TLS there would read as a recommendation, the reason
  PBKDF2 was moved out to `pds/lib/pbkdf2.mdk`. Package to stdlib is a file
  move; the reverse is a breaking change.
- **Pure Medaka.** No `<FFI>`, no new extern, no change to the compiler or the
  stdlib. The v1 crossable set in `compiler/FFI-ABI.md` has no `Bytes`, no
  opaque handle and no callback, so a binding to OpenSSL is compiler work, and
  it would put a system dependency under every binary.
- **TLS 1.3, client only, and one narrow subset of TLS 1.2.** Without client
  certificates, the secrets a client holds are its ephemeral keys (an X25519 key
  and a P-256 key, made from one draw of entropy, of which a connection uses one
  exchange) and the keys derived from them, under TLS 1.2 as under TLS 1.3: the
  key exchange is ECDH over X25519 or over P-256. Everything about the
  certificate is public data.
  TLS 1.2 is offered by default, and `minimumVersion = Tls13` pins a
  connection to TLS 1.3 alone (D3, amended).
- **The effect system carries every guarantee it can.** § 2 lists each
  guarantee and what holds it up. Where the effect system cannot express a
  property, the document says so and names what is used in its place.

The stdlib keeps an empty slot for TLS. It is filled when the stdlib can offer
a binding to a vetted implementation, or when this one has earned it. § 4
fixes a session interface that either could satisfy.

### Out of scope

A server. TLS 1.1 and below, and all of TLS 1.2 but the subset of § 5.1.
Session resumption of either version, pre-shared keys and 0-RTT.
Client certificates. Revocation fetched over the network, and fetching missing
intermediates (§ 2.4 gives the reason, which is an effects reason). Key
logging. Post-quantum hybrid key exchange. QUIC and DTLS.

This document does not unpark `#3132 (native Medaka TypeSafe client)`. That
issue waited on TLS being built for its own reasons, which is what this is.

## 2. Guarantees, and what carries each one

The effect system tracks capabilities: what a function may reach. It does not
track where data flows, how long a computation takes, or how long a value
stays in memory. So it can prove that the handshake dials one host and reads
no file, and it cannot prove that a key is handled in constant time. Each row
below names its carrier.

| # | Guarantee | Carried by | Checked by |
|---|---|---|---|
| G1 | The protocol engine, the cryptography and certificate validation perform no host effect: no socket, file, clock, entropy, environment, process or output | no binding of the pure layer has a checked type that names a host label | the typechecker, read back by a boundary test (§ 2.1) |
| G2 | A session reaches only the host it was opened for | `Net host` on `connect`, and `Session` indexed by that authority | the typechecker |
| G3 | The name checked against the certificate is the name that was dialled | one `host` argument feeds both; `Session` has no other constructor | the typechecker and type abstraction |
| G4 | A program pinned to a host stays pinned when it uses TLS | the library dials nothing but `host` (§ 2.4) | `medaka manifest` compared with a checked-in file |
| G5 | The trust anchors a program accepts are visible in its manifest | the `Trust` label (§ 2.3), and `FileRead` with literal paths | `medaka manifest` |
| G6 | After the handshake, a session draws no entropy and reads no clock | the rows of the blocking driver's `send`, `recv` and `close` name `Net h` only; the non-blocking driver's name `Clock` beside `Net h`, because a parked task waits with a timeout (§ 4.2) | the typechecker |
| G7 | The library writes no file, runs no process, prints nothing, and crosses no FFI boundary | no row in either layer names `FileWrite`, `Exec`, `Stdout`, `Stderr` or `FFI` | the boundary test |
| G8 | Key material comes from the operating system's entropy source | type abstraction and a source scan; `Rand` cannot tell `osEntropyBytes` from the seeded generator | the boundary test (§ 2.5) |
| G9 | Secret-dependent code runs in constant time, on the native engine | a fixed-schedule contract (§ 6) | an IR audit and a memcheck taint run |
| G10 | Secrets are wiped after use | not provided | nothing |

G1 to G7 are effect guarantees. G8 leans on type abstraction because the label
is too coarse. G9 is outside what a capability system can say. G10 is a
limitation: the collector decides when a value's memory is reused.

### 2.1 The pure layer

Each package keeps the `pds/` split: `lib/` is pure and `shell/` holds the few
functions that touch the host. A signature with no row is checked as pure, so a
pure-layer function that reads the clock is a type error at the read:

```text
error: impure_core.mdk:6:24: performs <Clock> where only <> is allowed
```

A binding with no signature has an inferred row that no scan of written
signatures can see. So each package carries a boundary test. It has the aims
of `pds/test/lib_boundary_test.mdk` and reads the rows from the checker, not
from the source: `medaka check` prints the checked type of every top-level
binding of a module, exported or private, signed or inferred, with aliases
expanded. The checker reads each pure module through the compiler's own views
of it (that type listing, the parse, and the files the loader opened for the
module), and applies these rules to every module of a pure directory, a test
sibling (`*_test.mdk`) excepted. They are numbered as in the module doc of
`xcrypto/testkit/boundary.mdk`, which has no R4.

- R0. A module whose parse or loaded files the compiler cannot show is a
  finding, and so is a loaded-files list that does not name the module itself.
- R1. No row written anywhere in the parse (a signature, a data or newtype
  field, an alias, an extern, an interface method, an impl head, an annotation
  inside a body) names a label its directory does not allow. A row inside a
  data field does not show in the type of a function that returns the data, so
  this one reads the parse.
- R2. An impl is of a vetted interface, or of one a pure directory declares. An
  impl method is not a top-level binding, so `medaka check` does not print its
  type, and its row is written in the interface's module, not the impl's. A
  pure module could otherwise implement an imported interface whose method
  performs a host effect and show nothing to any other rule. Making impl
  methods visible to `medaka check` would remove the list; that is a compiler
  change and is drafted as a follow-up.
- R3. No `test` or `prop` declaration outside a test sibling. `medaka check`
  prints nothing for either, and `medaka test` runs their bodies with host
  authority.
- R5. Every file the loader opened for the module, with `..` and links
  resolved, is in the stdlib, in the module's own directory or one its
  `imports` row names, and in no directory its fences name (for `xcrypto`,
  `lib/` is fenced off from `vartime/` and from `testkit/`). Every import names a stdlib module
  or is spelled from the project root under an allowed directory, its file
  there exists and is among the loaded files, and no project file has the path
  of a stdlib module.
- R6. A module that fails `medaka check` is a finding.
- R7. No top-level binding, private ones and inferred ones included, has a
  checked type that names a label its directory does not allow: for a pure
  directory a host label, `IO` or `FFI`. A row variable is allowed, since a
  function generic in its row performs only what its caller hands it. A
  project may list a shell directory with the labels it allows: `x509`'s
  allows `FileRead` and `Trust`, `tls`'s `Net`, `Rand` and `Clock`, and
  `xcrypto` has none.

A project that depends on another adds the dependency rule. A pure directory
`d` may load a dependency's pure directory only when its deps row names the
pair, and for every pure module `M` in `d`: every import of `M` is a stdlib
module, a spelling from an allowed directory, or `n.e.x...` for a pair `(n, e)`
of the row, whose file exists, lies under the spelled directory and is among the
files the loader opened for `M`; every file the loader opened is in the stdlib
or in a directory `d` may load, directly or through the dependency's own deps
row, and in no fenced directory; every file of a dependency the loader opened is
one the dependency's own check viewed, with the files it loaded for it; each
dependency is declared once in the manifest, at its own path, under its own
package name, and is not named like a stdlib module; each dependency has a
registered instance of the checker, which runs over it in the same call, and its
findings are the consumer's; and an interface a dependency's pure directory
declares is vetted. Last, no `medaka.toml` but the project's own exists below the
project root, because the loader reads the nearest one to an entry and a nested
manifest would rebind a dependency's imports for every entry below it. The
checker refuses one by its name (ASCII letter case, or U+212A for the `k`) and
refuses any directory in which the loader's own file-exists test finds
`medaka.toml`, so it follows whatever spelling the filesystem resolves.

The checker is one module in the `xcrypto` test kit, used by all three
packages, and a refusal names the rule that produced it.

Purity buys more than auditability. The handshake is a function of its inputs,
so a recorded handshake replays byte for byte in a test, on any engine, with no
network.

### 2.2 The host is in the type

This sketch is checked. The pure core is stood in for by one function.

```medaka
import net as N
import net.{Connection}
import time.{DateTime, nowDateTime}

effect Trust Set

data TrustStore = TrustStore (Array Int)

data Entropy = Entropy (Array Int)

data Session (h : Authority Net) = Session (Connection h)

systemRoots : Unit ->
  <FileRead "/etc/ssl/certs/ca-certificates.crt", FileRead "/etc/ssl/cert.pem", Trust "system"> Result String TrustStore
systemRoots u = match readFileBytes "/etc/ssl/certs/ca-certificates.crt"
  Ok pem => Ok (TrustStore pem)
  Err _ => map TrustStore (readFileBytes "/etc/ssl/cert.pem")

-- Stands in for the whole pure core. No row is written, so the checker
-- proves the body performs nothing.
handshake : String -> DateTime -> TrustStore -> Entropy -> Bool
handshake host now roots entropy = host /= ""

connect : (host : String) ->
  Int ->
  TrustStore ->
  <Net host, Rand, Clock> Result String (Session host)
connect host port roots =
  let entropy = Entropy (osEntropyBytes 160)
  let now = nowDateTime ()
  match N.connect host port
    Err e => Err e
    Ok conn =>
      if handshake host now roots entropy then
        Ok (Session conn)
      else
        Err "certificate rejected"

fetch : Unit ->
  <Net "example.com", Rand, Clock, Trust "system", FileRead "/etc/ssl/certs/ca-certificates.crt", FileRead "/etc/ssl/cert.pem"> Bool
fetch u = match systemRoots ()
  Err _ => False
  Ok roots => isOk (connect "example.com" 443 roots)

main = println (fetch ())
```

`medaka manifest --fn fetch` prints what a host or a reviewer reads:

```text
[package.capabilities]
Clock = true
FileRead = ["/etc/ssl/cert.pem", "/etc/ssl/certs/ca-certificates.crt"]
Net = "example.com"
Rand = true
Trust = ["system"]
```

A caller bounded to one host cannot open a session to another, whether the
other name is a literal or computed at run time:

```text
error: wrong_host.mdk:13:43: performs <Net "evil.example.net"> where only <Net "example.com"> is allowed
error: wrong_host.mdk:19:35: performs <Net> where only <Net "example.com"> is allowed
```

There is deliberately no way to dial one name and verify another, and no
switch that turns verification off. A test that needs a local server issues a
certificate for `localhost` from its own test authority and loads that
authority as a trust store. If an unverified mode is ever added, it is a
separate function that performs `Trust "none"`, so it shows in every manifest
that can reach it.

The sketch is the design's. The shipped `systemRoots`
(`x509/shell/roots.mdk`) tries six literal paths and gives a `RootsError`; the
manifest of the shipped example is `tls/examples/get.manifest.toml`, and the
refused programs of this section are held by `tls/test/manifest_test.mdk`
(`tls/README.md`).

Two limits, both already stated for the PDS in `pds/README.md`. A manifest is
an upper bound, not a trace. And `Net` knows names, not ports, and does not
normalise them: the certificate check lowercases and strips a trailing dot, the
authority does not.

### 2.3 The `Trust` label

`Trust` is a `Set` label declared by the certificate package. It follows
`Sign` in `pds/lib/sign.mdk`: a label a pure module declares for spending
something only it can construct. `TrustStore` is opaque, and each function
that makes one names where the anchors came from:

- `systemRoots` performs `Trust "system"` and reads a fixed list of paths.
- `rootsFromFile` takes a named path and performs `FileRead path` and
  `Trust "custom"`.
- `rootsFromPem` takes PEM text and performs `Trust "custom"`.

So `Trust = ["system"]` in a manifest means the program accepts only the
machine's roots. The cost is that a caller who writes a bound must name the
label. A caller who writes no bound pays nothing, since rows are inferred. As
the PDS notes, a label a package declares is only as good as that package: it
holds because the constructor is private. The constructor that performs
`Trust "system"` is exported, because `x509/shell` is another directory, and a
scan of the parse holds every other module of `x509` to `rootsFromPem`; a module
of another project can import it and make the claim about its own text, so
outside `x509` the label is self-declared.

`systemRoots` does not honour `SSL_CERT_FILE`. A path chosen by the
environment is a runtime value, so the row would widen to every file. A caller
who wants the variable reads it and calls `rootsFromFile`, and the wide row
lands in the caller's code, where it belongs.

### 2.4 Nothing else is dialled

Revocation lists, OCSP responders and missing intermediates are all named by
URLs inside the certificate. Fetching any of them needs `Net` at the top of
its domain, because the address is runtime data. That would turn every pinned
manifest into "may reach any host". So the client validates only what the
server sends in band. A stapled OCSP response can be verified later with no
new effect.

### 2.5 Entropy

`connect` draws 160 bytes once: the hello random, the legacy session id, the
X25519 scalar and two 32-byte candidates for the P-256 scalar, of which the
first in [1, n - 1] is the key (the second is read when the first is out of
range, so that no draw is repeated). Nothing later needs more, which is what lets
G6 hold: a TLS 1.2 ClientKeyExchange and a HelloRetryRequest's second hello make
their key from this draw. Both candidates out of range, which uniform bytes give
with probability below 2^-64, is a refusal of the entropy when it is made, and
the blocking driver stops the program on it.

`Rand` covers both `osEntropyBytes` and the seeded generator, so the row
cannot prove which one was used. The engine instead takes an opaque
`HandshakeEntropy`. Its raw constructor has to be exported for the shell to
call, so the boundary test refuses an import of it in every module of `tls/lib`
but `lib/client_hello.mdk`, and in every module of `tls/shell` but
`shell/client.mdk`, and no module of `tls/shell` may name a seeded generator (the test kit
is not scanned). That is a source scan, not a type
guarantee, the same arrangement `pds/lib/sign.mdk` documents for key bytes.

### 2.6 What was considered and not done

A `Vartime` label on the variable-time arithmetic (§ 5) would let the checker
prove that constant-time code never calls it. It was rejected because the
label would climb through certificate validation into `connect` and from there
into every caller's signature, which makes an internal detail everyone's
problem. An import scan gives the same separation at no cost to callers.

## 3. Packages

Three sibling projects, each with its own manifest and a path dependency on the
one below.

| Project | Holds | Depends on |
|---|---|---|
| `xcrypto/` | primitives the stdlib does not carry | stdlib |
| `x509/` | DER, certificate parsing, name matching, path validation, trust stores | `xcrypto` |
| `tls/` | record layer, handshake, key schedule, the engine and its drivers | `xcrypto`, `x509` |

Haskell (`tls`, `crypton`, `crypton-x509`), OCaml (`tls`, `mirage-crypto`,
`x509`) and Rust (`rustls`, `ring` or `aws-lc-rs`, `webpki`) all split along
these lines, and the lower two are useful alone: JWT verification with RSA or
P-256 needs only the first.

The primitives package is not called `crypto`. `findModuleFile`
(`compiler/driver/loader.mdk`) consults declared dependency names first, so a
dependency of that name would capture the stdlib's `crypto.sha256`. The name
follows Go's `x/crypto`.

`xcrypto/` has two source directories, and the directory is the contract.
Modules in `lib/` fall under § 6. Modules in `vartime/` may only ever be given
public data. Both are pure. The boundary test refuses an import of the second
from the first. A third directory, `testkit/`, holds what the tests of all
three packages share: the boundary checker and the Wycheproof loader.

A pure directory loads a dependency's directory only when its deps row names the
pair. `x509/lib` may load `xcrypto/lib` and `xcrypto/vartime`. `tls/lib` may load
`xcrypto/lib` and `x509/lib`, and reaches `xcrypto/vartime` only through
`x509/lib`: it may not spell an import of it. No `testkit/` directory of a
dependency is in any row.

Code that holds a secret byte lives in `xcrypto/lib`, behind opaque types.
`tls/lib` holds labels and public bytes: it may import from `xcrypto` only the
names of an allow-list, as group imports, and a real-tree test in
`tls/test/boundary_test.mdk` holds that (`tls/README.md`, "The import rule").

An HTTPS client is the first consumer and is a separate, later project. The
request codec exists as `pds/lib/httpclient.mdk` and imports only stdlib
modules, so it can move out of the PDS manifest when that project starts.

## 4. Interface

### 4.1 The engine

The engine is a pure state machine. It owns no socket. It is given bytes that
arrived and bytes the application wants to send, and it returns bytes to
transmit and plaintext to deliver. This is the shape of `rustls`.

```medaka-nocheck: a signature sketch of the engine module; the types it names are not defined in this document
start : Config -> HandshakeEntropy -> DateTime -> ServerIdentity -> (Engine, List Output)

step : Engine -> Input -> (Engine, List Output)

data Input = Received Bytes | Send Bytes | UpdateKeys | Close

data Output = Transmit Bytes | Deliver Bytes | Established Negotiated | PeerClosed | Unsent Input | UnsupportedInput Input | Closed Ending
```

A refusal is an output, not an error value: the engine transmits the alert RFC
8446 § 6.2 prescribes, under the keys of the moment, unless it cannot be sealed,
and then gives `Closed`,
and every later input gives `Closed` alone.

The states are one sum type, one constructor per point in the RFC 8446 or the
TLS 1.2 handshake where the client waits. A message that arrives in the wrong state
has no arm to land in except the one that sends `unexpected_message`. Keys and
secrets are opaque types with no `Debug` or `Display` impl, so they cannot be
interpolated into a diagnostic. `Prk`, `AeadKey`, `TrafficKey`, `AesKey`,
`HashKey`, `GcmKey`, `Iv`, `MacKey` and `PrivateKey` are such types in
`xcrypto/lib` (a record key is a `TrafficKey` of either AEAD), and `Protection` and `Protection12`
are such types in `tls/lib`: no module of the tree gives them an impl (held for `Protection` only over a scratch copy of its module), and an `impl` written
elsewhere type-checks but cannot reach the bytes. The key schedule compares a
secret with known bytes only through an equality verdict, never by reading it
out (`xcrypto/README.md`, "Derivations").

### 4.2 The drivers

Two thin drivers feed the engine: one over `stdlib/net.mdk`, one over
`stdlib/net_async.mdk`. They share every line of protocol logic.

| Function | Row |
|---|---|
| `connect` | `Net host`, `Rand`, `Clock` |
| `send`, `recv`, `close` | `Net h` |
| async `connect` | `Async` over `Clock`, `Net host`, `Rand` and the caller's tail |
| async `send`, `recv`, `close` | `Async` over `Clock`, `Net h` and the caller's tail |
| `systemRoots` | `FileRead` on a literal path list, `Trust "system"` |
| `rootsFromFile` | `FileRead path`, `Trust "custom"` |
| `rootsFromPem` | `Trust "custom"` |

`Session h` is what a later stdlib binding would also provide, so an HTTP
client written against it does not care which is underneath. The two drivers
are two types, `Session` of `tls/shell/client.mdk` and `AsyncSession` of
`tls/shell/client_async.mdk`, since a blocking call must not run on a
non-blocking socket. Errors are one public sum type, `TlsError` of
`tls/lib/drive.mdk`, that separates a transport failure, an alert received, an
alert sent and a certificate rejection, each with the reason; each constructor
has a `Display` that names the value at fault and, but for `TransportFailed`, which
gives the host's message alone, what to do.

## 5. Protocol and cryptography

### 5.1 Handshake coverage

- Two cipher suites under TLS 1.3, `TLS_CHACHA20_POLY1305_SHA256` first and
  `TLS_AES_128_GCM_SHA256` second, as the AEAD list of the engine's `Config`
  names them (`[ChaCha20Poly1305, Aes128Gcm]` by default; `[ChaCha20Poly1305]`
  alone is the offer of a client that speaks that AEAD alone, byte for byte).
  `ConnectOptions` has no such field, so a program that uses the drivers offers
  the default list. Two groups, X25519 and then secp256r1, in the default
  offer, as the `groups` list of the `Config` names them; the first is the one
  the first ClientHello shares, and `[X25519]` alone is the offer of a client
  that lists and shares X25519 alone, byte for byte. `ConnectOptions` has no
  groups field either.
- `supported_versions` offers 1.3 and 1.2 by default (the floor `Tls12`). The
  floor `Tls13` offers 1.3 alone, and its ClientHello is byte for byte that of a
  client that speaks 1.3 alone; a server that answers it with 1.2 gets
  `protocol_version`. The engine settles the version at the ServerHello: a
  hello with supported_versions must select 0x0304; one without it is a TLS 1.2
  ServerHello when its legacy_version is 0x0303 and its random ends in neither
  downgrade sentinel of RFC 8446 § 4.1.3, and is refused otherwise.
- The subset of TLS 1.2 is ECDHE over X25519 or secp256r1 with
  `TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256` and
  `TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256` (RFC 7905), then
  `TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256` and
  `TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256` (RFC 5289, cited from memory; the
  codes are `openssl ciphers -V`'s), with extended_master_secret (RFC 7627) and
  renegotiation_info (RFC 5746) offered and required. The offer is ordered
  ChaCha20-Poly1305 first in both versions, and the ECDSA suite before the RSA
  one of an AEAD. The master secret, the key block and the verify data come from
  the PRF of RFC 5246 § 5 in `xcrypto/lib/prf.mdk`, as opaque values like
  the key schedule's; the key block is cut for the AEAD of the suite agreed
  (88 bytes for ChaCha20-Poly1305, 40 for AES-128-GCM, whose record carries an
  8-byte explicit nonce: RFC 5288 § 3, from memory, and the form OpenSSL
  writes). No resumption, renegotiation, RSA key exchange, DHE, CBC,
  compression, session ticket or False Start; a HelloRequest after the handshake
  gets one no_renegotiation warning, and one during it is refused.
- The groups are listed in order of preference, X25519 first, and one
  ClientHello serves both versions. Only the first group is shared in the first
  hello (a second share in the first hello was not built), so a server that
  takes X25519 costs no round trip (OpenSSL 3.5.7 on loopback: an `s_client`
  that shared X25519 alone was answered without a retry under three orders of
  the server's groups; this client's live rows cover the server's default
  groups), and a server of P-256 alone answers the hello with a
  HelloRetryRequest that the client follows. Under TLS 1.2 the key of the group
  the ServerKeyExchange names is made at the ClientKeyExchange. Listing
  secp256r1 is what RFC 8446 § 9.1's last MUST asks for, and it reaches the
  server (3.5.7 measured on loopback; `nginx.org` is the host the first two survey
  records could not reach, and the third record completed it) whose certificate is ECDSA P-256 and that speaks no TLS 1.3, which
  refused a client whose groups excluded P-256. The suites
  `TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256` and
  `TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256` are agreed against a loopback
  server; the survey of 2026-11-26 dialled 28 real hosts with the default offer
  and none agreed secp256r1 or retried, so a P-256 exchange with a real host is
  not measured. The groups of an exchange other than
  these two (P-384, P-521) are not built.
- HelloRetryRequest is handled for a cookie and for a group the hello listed and
  did not share, with one retry: a second is unexpected_message, a group already
  shared or not listed is illegal_parameter, and the ServerHello after a retry
  for a group must select that group.
- Middlebox compatibility: a session id is sent, and an incoming
  ChangeCipherSpec is dropped as the RFC requires.
- A CertificateRequest is answered with an empty certificate.
- After the handshake: KeyUpdate is honoured, NewSessionTicket is ignored,
  `close_notify` is sent and expected.
- Bounds, in the manner of `pds/lib/resource_limits.mdk`: the codec bounds a
  record (2^14 bytes of plaintext, 2^14 + 256 of ciphertext) and a handshake
  message (2^16 bytes of body, 2^18 for a Certificate); `EngineLimits` bounds
  the certificates of a server's list (`maxCertificates`), the
  change_cipher_spec records dropped (`maxDroppedCcs`) and the tickets,
  KeyUpdates and user_canceled alerts a peer may send between two application
  records that hold data (`maxPostHandshakeRun`); x509's `Limits` bound the path search.

ChaCha20-Poly1305 comes first in every offer because it is constant-time by
construction: additions, rotations and exclusive-ors, with no table.
AES-128-GCM is the suite RFC 8446 § 9.1 says a TLS-compliant application MUST
implement, and a table-driven AES leaks through the cache, so it is a bitsliced
implementation (`xcrypto/lib/aes.mdk`, four blocks at a time over eight `U64`
words, in the construction of BearSSL's `aes_ct64`, with the Boyar-Peralta
S-box circuit) and GHASH is a multiplication with holes (`xcrypto/lib/ghash.mdk`,
BearSSL's `ghash_ctmul64`). Neither indexes a table by a secret or branches on
one: a parse rule over their declarations refuses what a table needs (necessary
and not sufficient: it does not see a read at a secret offset through a slice),
and the audit finds no secret branch or address for the inputs its probes run. That the
`U64` multiplications of GHASH take a time independent of their operands is
assumed and not proved (`xcrypto/README.md`).

### 5.2 Primitives

| Primitive | Spec | Sees secrets | Home |
|---|---|---|---|
| SHA-256, HMAC | FIPS 180-4, RFC 2104 | yes | `stdlib/crypto/` |
| HKDF | RFC 5869 | yes | `xcrypto`, constant-time |
| X25519 | RFC 7748 | yes | `xcrypto`, constant-time |
| ECDH over P-256 | SEC 1, SP 800-56A, the complete formulas of Renes, Costello and Batina (2016), from memory | yes | `xcrypto`, constant-time but for the timing of `U64 *`, which is assumed |
| the exchange of both groups | RFC 8446 § 4.2.8, § 7.4.2 | yes | `xcrypto/lib/key_share.mdk`: `agree` is the one place the exchange is declassified |
| ChaCha20, Poly1305, the AEAD | RFC 8439 | yes | `xcrypto`, constant-time |
| AES-128, bitsliced | FIPS 197 | yes | `xcrypto`, constant-time |
| GHASH and AES-128-GCM | SP 800-38D, RFC 5116 | yes | `xcrypto`, constant-time but for the timing of `U64 *`, which is assumed |
| SHA-384, SHA-512 | FIPS 180-4 | no | `xcrypto` |
| natural-number arithmetic | | no | `xcrypto`, variable-time |
| RSA verify, PKCS #1 v1.5 and PSS | RFC 8017 | no | `xcrypto`, variable-time |
| ECDSA verify, P-256 and P-384 | FIPS 186-5 | no | `xcrypto`, variable-time |

The secret-dependent set is small: one scalar multiplication, the key
schedule, and the record cipher. Signature verification handles only the
server's public key, the signature and the transcript hash, so it can use
plain variable-time arithmetic.

The variable-time set is `xcrypto/vartime/`: `nat.mdk` (natural numbers),
`sha512.mdk` (SHA-384 and SHA-512), `digest.mdk` (the hash a signature names),
`rsa.mdk` (RSA verification, PKCS #1 v1.5 and PSS), `ec.mdk` (the curves P-256
and P-384 and their group law on public points), `ecdsa_der.mdk` (the strict
DER reader of an `ECDSA-Sig-Value`) and `ecdsa.mdk` (ECDSA verification). The
directory is the
contract (§ 3). It reaches `lib/` only through `lib/refusal.mdk`, which a
real-tree test holds by reading the files `medaka check --json` lists for each
module, so no export of `vartime/` can name a secret type of `lib/`. The other
half of "only ever given public data" is not held: a `Bytes` that came from
`lib/` (an HKDF output, the X25519 shared secret) can still be passed to
`sha512` or to a verify function, because `Bytes` is one type. Nothing in
`vartime/` is audited for constant time. ECDSA verification takes a SEC 1
uncompressed public key, the message and a strict-DER signature, and verifies
with the curve's own hash only (P-256 with SHA-256, P-384 with SHA-384, the two
schemes RFC 8446 § 4.2.3 defines); a certificate that pairs a curve with
another hash is refused by `x509/lib/signature.mdk`, so it needs no export.

Field arithmetic modulo 2^255 - 19 is `xcrypto/lib/field25519.mdk`: ten limbs of
alternately 26 and 25 bits, held in `U64`, so that every limb product is one
`U64` multiplication; the bounds table in its module doc argues that no sum or
product wraps (the widest row is below 2^62). No secret passes through `Int`
arithmetic, because `Int` arithmetic checks for overflow and that check is a
branch on its operands. It is not the layout of `pds/lib/field.mdk`, five
limbs of 52 bits (the last of 48) whose products come from `U64.mulWide` as register pairs and
are added with an explicit carry: the same shape for this prime, five limbs of
51 bits, needs that 128-bit accumulation, and the stdlib's `U64.addCarry` and
`subBorrow` build their carry as a `Bool` with `||` and failed the audit in a
scratch probe, so the carry would be hand-written and branch-free, more code to
review. The ten-limb schedule is the one `xcrypto/lib/poly1305.mdk` already
has, with five limbs of 26 bits in `U64`; an emulation of that module's bounds
table over 3036 tags found no wrap.

### 5.3 Certificate validation

This is where the real risk is. Most historical TLS failures that were not
memory-safety bugs were validation logic.

- Build a path from the leaf through the presented intermediates to a trust
  anchor.
- Check validity dates against the clock value the driver passed in.
- Check `basicConstraints`, path length, `keyUsage` and, where present,
  `extendedKeyUsage` for server authentication.
- Match the name against `subjectAltName` only, DNS names and IP addresses,
  with the RFC 9525 wildcard rules. The common name is never consulted. A
  wildcard is the whole leftmost label, stands for one label and needs two
  labels after it, and no public-suffix list is consulted (`x509/lib/names.mdk`).
- Apply name constraints. dNSName and iPAddress constraints are processed, and
  a constraint of any other form refuses a certificate that holds a name of that
  form (`x509/lib/names.mdk`).
- Refuse SHA-1 and MD5 signatures, except an anchor's own, which is never read,
  and RSA keys under 2048 bits.
- Reject any critical extension the code does not understand.

As built, in `x509/lib/chain.mdk`, whose module doc states each rule: an issuer
is an anchor or a presented certificate whose subject equals, byte for byte, the
certificate's issuer, and the search is depth first with backtracking, bounded
by default by six intermediates that are not self-issued, one self-issued, a
hundred signature verifications and two hundred thousand search steps. Every
certificate of the path is valid at the given time, both bounds included, has a
key that passes the key policy of `x509/lib/signature.mdk` (an RSA modulus of
2048 to 8192 bits and a whole number of bytes, a P-256 or P-384 point) and has
no critical extension that is not one of the five decoded. An extendedKeyUsage
lists serverAuth where one is present. A CA has a basicConstraints with cA, a
keyUsage that asserts keyCertSign when it has one and a subject that is not
empty, and its pathLenConstraint counts the intermediates below it that are not
self-issued. Each CA's name constraints apply to every certificate below it, a
self-issued intermediate excepted; the leaf is always judged.

The anchor is judged as a CA by the same rules, except that its own signature
and signature algorithm are never read: an anchor signed with SHA-1 is usable,
and an intermediate or a leaf signed with it is refused. A certificate signed
with RSASSA-PSS or with a curve's other hash, or whose key is P-521 or Ed25519,
is refused. Certificate policies are not processed, so a critical one refuses
the path, and revocation is not read. When no path is found the refusal
returned is the one met furthest from the leaf, and it may name another branch
than the caller expected; `x509/README.md`, "Not claimed", lists the limits.

A wrong host clock gives a wrong validity answer. `Clock` in the row is the
visible sign of that dependency.

## 6. Constant time

The contract is the PDS's, from
[`ATPROTO-PDS-CONSTANT-TIME.md`](ATPROTO-PDS-CONSTANT-TIME.md): for every
admitted input the secret-bearing paths have an input-independent number of
steps, and no branch, early exit or array index chosen by a secret. It is
verified by a memcheck taint run, `xcrypto/testkit/ct_audit.mdk`, not by the
PDS's IR audit: the probe is built natively at `-O2`, where every memcheck
error is a finding, and at `-O0`, where each error's stack is read from the
innermost frame outward, only the slot and call helpers the compiler files
under `program` are passed over, a lifted local function and a dictionary
worker are owned by the module their name gives, and the error is a finding
unless the first frame not passed over is the probe's `main` or a function of
the probe's own module (any other frame, including a lambda or an initialiser
filed under `program`, an unknown frame, or a stack of passed-over frames
alone, is a finding), because `-O2` turns a short branch into a `cmov` that
memcheck does not report. That rule is checked against a generated matrix of
function kinds, call positions and inline depths
(`xcrypto/test/ct_matrix_test.mdk`), not against cases chosen after each
finding. A third check reads the kept IR of the `-O0` build for a
division whose divisor is not a literal, in the direct-call closure of the
audited modules. The run also gives a finding when the taint does not reach a
probe's outputs. `xcrypto/README.md` states what each check holds, the toolchain it was
seen on and what it does not prove.

The same limits apply and are stated in each package's README, with a claims
ledger like `docs/ops/PDS-CRYPTO-CLAIMS.md`:

- The claim covers the native engine only. The interpreter and WebAssembly
  builds give the same values and make no timing promise.
- The collector scans memory, so a secret-derived word could in principle
  influence it. That gap is unmeasured.
- Record lengths and handshake shape are public.
- Nothing here has been audited by anyone else.

## 7. Testing

Vectors are vendored as files with a provenance row (source, tag, commit,
SHA-256), as `pds/test/VECTOR-PROVENANCE.txt` does. None is an inline literal,
except the expected values of four GeneralName forms the vendored roots do not
hold (`x509/README.md`, "Not claimed").

| What | Oracle |
|---|---|
| each primitive | the RFC's own vectors, then Wycheproof (`C2SP/wycheproof`, `testvectors_v1`), which is mostly negative cases. AES-128 has no Wycheproof file here, and AES-128-GCM has one (`aes_gcm_test.json`: the cases with a 12-byte nonce and an AES-128 key are graded as encryptions, the others as refusals of the constructor), as does P-256 ECDH (`ecdh_secp256r1_ecpoint_test.json` and the plain-prefix cases of `ecdh_secp256r1_test.json`); beside them AES-128 and GCM are held by FIPS 197 Appendices B and C.1 (values written from memory, equal to `cryptography`'s), the GCM test cases 1 to 4 of McGrew and Viega (from memory), a test-local table-driven AES and a bit-serial GHASH, and Python `cryptography`, whose AES-GCM is OpenSSL's and so not independent of the interop peer (`xcrypto/README.md`) |
| path validation | `C2SP/x509-limbo`, a corpus of chains with expected verdicts, vendored whole and gzipped: a committed test puts every case in scope or in a skipped class with its reason, and holds the validator to limbo's verdict on every in-scope case (`x509/README.md`) |
| signature verification and the key policy | the vendored Wycheproof RSA PKCS #1 v1.5, RSASSA-PSS and ECDSA suites, graded case by case through `x509/lib/signature.mdk`; the certificates of limbo's online cases; and chains a committed script generates, with the verdicts of Python `cryptography`'s server verifier and OpenSSL, each row where our verdict parts from either settled by a cited rule |
| host names and name constraints | Python `cryptography`'s server verifier and OpenSSL over signed certificates that committed scripts generate, each row where our verdict parts from either settled by a cited rule (an RFC clause, or the CA/Browser Forum, webpki or limbo case it follows); basicConstraints, keyUsage and subjectAltName are also checked against what Python decodes from the roots of a system bundle, vendored whole (`x509/README.md`); no root holds an extendedKeyUsage or a nameConstraints |
| key schedule | the secrets, IVs, Finished messages and transcript hashes in the RFC 8448 traces: sections 3, 6 and 7 from the private keys (secrets, three of the four write IVs, Finished messages), every labelled block, including the rest, one by one |
| engine, hostile peer | a scripted peer (`tls/testkit/scripted_peer.mdk`) over recorded sessions, feeding records straight to `step`: truncated and oversized records, messages out of order, a bad Finished, a downgrade sentinel and a version below the floor, KeyUpdate and ticket floods; and each ServerHello and HelloRetryRequest deviation held to the verdict of `openssl s_client`, or to the RFC 8446 clause the engine follows where that verdict differs (`tls/README.md`) |
| interoperation | `openssl s_server` on loopback, serving a test authority (a root, an intermediate and a leaf, P-256 or RSA-2048): live handshakes of the test client and of the engine, driven through `stdlib/process.mdk`'s synchronous handle and graded by the server's key log, its replies and its `-msg` lines, the recorded sessions replayed offline, and ChaCha20-Poly1305 and AES-128-GCM records graded against Python `cryptography`'s, which for AES-GCM is OpenSSL's own (`tls/README.md`). The live rows include servers restricted to AES-128-GCM and a server of OpenSSL's own list, and the engine's offer is pinned to ChaCha20-Poly1305 alone in the tests whose recording or oracle offered that alone. Each class of bad certificate a test authority can make is served by `s_server` and refused through `connect`, beside the verdict of `openssl s_client` on the same server, each difference a named row (`tls/README.md`); the name-constraint fixtures of `x509` judge such certificates in-process |
| TLS 1.2 | the PRF against Python `hmac` and `openssl kdf` (`xcrypto/README.md`); records against Python `cryptography`; live handshakes with `openssl s_server -tls1_2`, graded by its `-msg` lines and by the master secret of its key log; and each deviation of a TLS 1.2 server's flight held to the verdict of `openssl s_client` on the same recipe, or to a named clause (`tls/README.md`) |
| effect guarantees | the boundary test, a checked-in manifest for a pinned example, and fixtures that must be refused with the diagnostics in § 2.2 |

Both Wycheproof and x509-limbo were reachable on 2026-11-16. Wycheproof is
pinned once, at one commit, for every phase, and its suites carry the RFCs'
known-answer vectors, so no vector is ever typed in by hand. The x509-limbo
corpus is one 41.8 MB file; it is vendored whole, gzipped, at one commit, and
inflated by a test-kit module. The validator is not held to every case. A case
is skipped, under a class with its reason, when it asks for something the
validator does not do (a client certificate, revocation, an ML-DSA signature, a
name constraint of a form not processed, a public-suffix list, the common name,
certificate policies, a serial number, a key identifier, a rule that only the
CA/Browser Forum makes, a root whose basicConstraints is not critical, a CA in
the leaf position) or takes the side of one of limbo's conflicting pairs that
the validator does not. The DER half of phase 3 is graded against the 238
`publicKeyDer` keys of the vendored Wycheproof suites, against certificates
the tests build from parts, against the 145 roots of a system bundle, and
against generated certificates for names and constraints (`x509/README.md`). The RFC 8448
traces use AES-128-GCM. The record layer opens each of their protected records
under AES-128-GCM with the keys of its trace and seals it again to its bytes
(`tls/README.md`); the engine itself is not replayed over them, because the
ClientHello of a trace is NSS's and not the one this client writes. The phase-4
codec vendors RFC 8446 and RFC 8448 whole under `tls/test/vectors/`, and reads
and rewrites every vendored plaintext record and every vendored handshake
message byte for byte (`tls/README.md`); the key schedule and the transcript
reproduce the traces' secrets, IVs, Finished messages and hashes.

SHA-384 and SHA-512 are graded by Wycheproof's `hmac_sha384_test.json` and
`hmac_sha512_test.json`, vendored from the same commit with a ledger row each
and graded through an HMAC (RFC 2104) written in the test over the module,
because the stdlib's HMAC is SHA-256 only and no known-answer vector is typed.
The longest message in those suites is 255 bytes, so they reach the one-, two-
and three-block tails of each hash, and no case has a key longer than the
128-byte block. The RSA suites (the nine PKCS #1 v1.5 and the six PSS files)
then grade both hashes end to end over the Wycheproof cases, with messages of
at most 32 bytes. Their `acceptable` cases, the `DigestInfo` without NULL
parameters, are refused.

ECDSA is graded by Wycheproof's `ecdsa_secp256r1_sha256_test.json` and
`ecdsa_secp384r1_sha384_test.json`, the two DER-signature suites for the curve
and hash pairs of RFC 8446 § 4.2.3, vendored from the same commit with a ledger
row each. A `valid` case must verify and an `invalid` one must not; the suites
hold no `acceptable` case at this commit, and a test asserts it. The curve
arithmetic is checked against an affine reference written in the test over
`testkit.refnum`, for single operations and short scalars, by group identities
for full-size scalars, and at full size through the suites' `valid` signatures;
the curve constants are derived in the test, never typed. The strict DER reader
is held to a count per class of its refusals over the same suites (typed as a
census of the vendored data, with every refused signature `invalid`), four of
whose classes equal the figures of an independent strict reader. The upstream
suites for other pairings of curve and hash, and the P1363 forms, are not
vendored.

The pure layers are tested natively; the vector suites read files, which the
interpreter refuses, so they are native only. A live handshake against real
sites is a manual probe and never a gate.

## 8. Phases

| Phase | Work | Needs |
|---|---|---|
| 0 | the `xcrypto` project: the boundary checker, the pinned Wycheproof vectors and their loader, a README with the claims ledger | |
| 1 | constant-time set: HKDF, ChaCha20, Poly1305, the AEAD, X25519, and the TLS 1.2 PRF, with the audit harness | 0 |
| 2 | variable-time set: natural numbers, SHA-384 and SHA-512, RSA verify (PKCS #1 v1.5 and PSS), and ECDSA verify over P-256 with SHA-256 and P-384 with SHA-384 are built | 0 |
| 3 | the `x509` project. Built: strict DER, algorithm identifiers and public keys, the certificate envelope, the extension decoders, GeneralName, PEM, host-name matching and name constraints, signature verification through one entry over `xcrypto/vartime`, and path validation (`x509/README.md`). The trust stores moved to phase 5 and are built there | 2 |
| 4 | the `tls` project and its engine. Built: the codec, which is record framing, handshake framing and reassembly, and the extension and message readers and writers, against vendored RFC 8446 and RFC 8448; the transcript hash; the key schedule; ChaCha20-Poly1305 and AES-128-GCM record protection (phase 7); the ClientHello, the rules a server's messages are judged by, and the client engine, which handles a HelloRetryRequest for a cookie and gives alerts as outputs; and, in `tls/testkit`, a test client, a scripted peer, and live and recorded sessions against `openssl s_server` (`tls/README.md`); and the subset of TLS 1.2 of § 5.1 in the same engine: its messages, record protection, rules and states | 1, 3 |
| 5 | drivers, `connect`, the trust store, OpenSSL interoperation of the drivers (the engine's own, over a socket pair `s_server` serves, is built in phase 4), manifests. Built: the blocking and the non-blocking driver (`tls/shell`), the trust store (`x509/lib/trust.mdk`, `x509/shell/roots.mdk`), the interoperation rows and the pinned example with its manifest (`tls/README.md`, `x509/README.md`) | 3, 4 |
| 6 | an HTTPS GET and an interoperation survey. Built: the manual survey `tls/survey/` and its two dated records (the first, offering TLS 1.3 alone: 28 of 30 hosts established, and the two refused have no TLS 1.3; the second, offering TLS 1.2 too: 27 of 28, and the one refused has an ECDSA P-256 certificate and no TLS 1.3; both clients listed X25519 alone, and no survey was run with the P-256 groups); no test sends the GET program `tls/examples/get.mdk` to a real host | 5 |
| 7 | AES-128-GCM in constant time, then RFC 8448's protected records. Built: `xcrypto/lib/{aes, ghash, aes_gcm, aead}.mdk` with their audit rows; the AEAD as a parameter of `derive` and `prf` and of the two record layers; the suite table, the offer by AEAD and `Config.ciphers`; the TLS 1.2 record with an explicit nonce; RFC 8448's protected records opened and sealed again; live rows against OpenSSL 3.5.7. Not built: AES-256 and the `*_SHA384` suites, CCM, an automatic KeyUpdate at the usage limit, and a survey of real hosts with the default offer | 6 |

A project is created with its first module, and its boundary test with it, so
no project ever holds a gate that scans nothing.

Phases 1, 2 and the DER half of 3 are independent and can run in parallel. Phase
3 is built, in `x509/lib`, with the extension decoders, PEM, name matching and
name constraints, signature verification and path validation, and so are the
codec, the transcript, the key schedule, the record protection and the engine
of 4, in `tls/lib`, and the trust store and the drivers of 5; the survey of 6 is a manual script, not a gate. The
decision-bearing parts are the constant-time contract, path validation and the
state machine. The vector-driven primitives are mechanical once their contract
is written.

Four things are measurements, to be taken when their phase is reached:

- Whether `stdlib/crypto/hmac.mdk` and `stdlib/crypto/sha256.mdk` pass the
  constant-time audit as they stand. Measured: they do. The harness over
  `xcrypto/lib/hkdf.mdk`, with the salt, the input keying material and the PRK
  tainted, found nothing at `-O0` or `-O2` for outputs of 20, 32, 42 and 96
  bytes and salts of 16, 64 and 65 bytes, and for the rows that reach SHA-256's
  two-block padding (a message tail of 56 to 63 bytes): `extract` with an
  input keying material of 56 and of 63 bytes, `expand` block 1 with an `info`
  of 55 and of 62 bytes and blocks 2 and after with an `info` of 23 and of 30,
  and a hashed-down salt and PRK of 120 and of 127 bytes, with every `taint`
  line non-zero (`xcrypto/test/constant_time_test.mdk`, the `HKDF` row, on
  valgrind-3.24.0 and Debian clang 21.1.8, x86_64 Linux). The outer hash always
  has a 32-byte tail, so the probe does not reach the class there. So `lib/`
  needs no fixed-shape copy of either, for those inputs.
- How many real servers refuse a client that offers only ChaCha20-Poly1305.
  The survey records measured it for one list of hosts, on one day (`tls/survey/`),
  and phase 7 is built; how many of those hosts the AES-128-GCM suites reach is
  measured for the default offer in the record of 2026-11-26 for the one list of
  28 hosts: all reached.
- How long a handshake takes under the interpreter.
- Whether `/etc/ssl/cert.pem` on macOS is a faithful enough view of the
  system's trust settings.

### Landing while CI is down

None of this touches `compiler/` or `stdlib/`. Each project is developed on its
own branch with native tests. A directory with a manifest is a project and
needs a floor gate and a `test/gates.toml` row, whose shard is derived and
cannot be validated without CI, so nothing merges to `main` until the flag is
lifted. Enrolment is then one small PR per project. Compiler defects found
along the way are drafted as issue files.

## 9. Decisions

Adopted under decision-triage on 2026-11-16 unless marked. Each can be
overturned in one line.

| # | Decision | Settled by |
|---|---|---|
| D1 | outside the stdlib | Val |
| D2 | pure Medaka, no FFI | Val |
| D3 | TLS 1.3, client only, with one narrow subset of TLS 1.2 (§ 5.1) on by default; `minimumVersion = Tls13` pins TLS 1.3 alone | Val; amended from TLS 1.3 alone (Zig's standard library began with that cut). Why: a host with no TLS 1.3 is otherwise unreachable, which the first survey record shows for two. Cost: the engine holds the states of two versions; TLS 1.3 alone is the property of a pinned connection and no longer of the library; and an offer of X25519 alone leaves an ECDSA-P-256-only server with no TLS 1.3 unreached (§ 5.1). The default offer lists secp256r1 after X25519 and follows a HelloRetryRequest to it: an OpenSSL 3.5.7 server with an ECDSA P-256 certificate and no TLS 1.3 completes only when P-256 is listed (loopback; RFC 8446 § 9.1 requires support for secp256r1 key exchange). The survey of 2026-11-26 completed `nginx.org`, the host with such a certificate, over TLS 1.2 with X25519, so the case is closed on loopback and no P-256 exchange with a real host was seen |
| D4 | effects carry the guarantees | Val |
| D5 | three sibling projects | precedent: Haskell, OCaml and Rust all split this way |
| D6 | the name `xcrypto` | `crypto` would capture stdlib imports; reversible |
| D7 | a pure engine with thin drivers | the `pds/lib` and `pds/shell` law; `rustls` |
| D8 | no verification switch, no separate verify name | long-term: a divergence must be loud |
| D9 | no network revocation or intermediate fetching | it needs `Net` at top and breaks pinning |
| D10 | `systemRoots` ignores `SSL_CERT_FILE` | an environment-chosen path is `FileRead` at top |
| D11 | the `Trust` label | the `Sign` precedent and D4; the cost is one label in a caller's written bound |
| D12 | variable-time code fenced by import scan, not a label | a label would reach every caller's signature |
| D13 | ChaCha20-Poly1305 first in every offer; AES-128-GCM second and on by default (the engine's `Config.ciphers`, `[ChaCha20Poly1305, Aes128Gcm]`) | Val; amended from AES-GCM in phase 7, off until then. Why: RFC 8446 § 9.1 names `TLS_AES_128_GCM_SHA256` as the suite a TLS-compliant application MUST implement, and a server that offers AES-128-GCM and not ChaCha20-Poly1305 cannot be reached without it. ChaCha20-Poly1305 stays first, constant time by construction, and a server that takes the client's order keeps it. Cost: a bitsliced AES and a GHASH by multiplication to maintain, whose `U64 *` timing is assumed and not proved; a measured sealing cost of the same order as ChaCha20-Poly1305's, on one loaded box (`xcrypto/README.md`); a longer ClientHello; a usage limit of 2^24 records per key, this client's own policy, which ends a long connection with internal_error and sends no KeyUpdate; and every test whose recording or oracle offered ChaCha20-Poly1305 alone now runs under a pin (`tls/README.md`) |
| D14 | entropy drawn once, opaque, raw constructor fenced by scan | `Rand` cannot distinguish the sources |
