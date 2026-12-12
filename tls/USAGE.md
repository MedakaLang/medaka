# Using the TLS client

How to open a TLS session from a Medaka program, what its errors mean and what
to do about each. It says nothing beyond [tls/README.md](README.md), which holds
each claim with the test that checks it, and what is not claimed. By default the
client offers TLS 1.3 and TLS 1.2 and two groups, X25519 and then secp256r1
(P-256), with a key share of X25519 alone in the first hello. It offers two AEADs,
ChaCha20-Poly1305 first and AES-128-GCM second: under TLS 1.3 the suites
`TLS_CHACHA20_POLY1305_SHA256` and `TLS_AES_128_GCM_SHA256`; under TLS 1.2 a
subset, ECDHE over X25519 or secp256r1 with the two ChaCha20-Poly1305 suites and then the two
AES-128-GCM suites, which requires extended_master_secret. A server that takes the
client's order is meant to choose ChaCha20-Poly1305, and one that takes its own may
choose AES-128-GCM. It has been tried against real hosts only by a manual survey
([tls/survey/](survey/README.md)), made with an offer of ChaCha20-Poly1305 and
X25519 alone, and a real server may refuse that offer: an OpenSSL server whose
certificate is ECDSA P-256 and that speaks no TLS 1.3 does, because an offer of
X25519 alone leaves it no group (OpenSSL 3.5.7 on loopback, under an offer of
either AEAD list; `nginx.org` in the survey, under an offer of ChaCha20-Poly1305
alone). The default offer lists secp256r1 too, and that server completes it on
loopback: TLS 1.2 over X25519 by the client's order, 0xcca9 or, with
AES-128-GCM only, 0xc02b, or over P-256 when the server lists P-256 alone. The
survey run with the default offer (`tls/survey/RESULTS-2026-11-26.md`) reached
`nginx.org` over TLS 1.2 with 0xcca9 and X25519, so no P-256 key exchange with a
real host was seen. `ConnectOptions` has no field for the groups, so
a program that uses `connect` or `connectWith` offers both and cannot offer
X25519 alone.

The whole of a small program is `tls/examples/get.mdk`, which GETs
`https://example.com/` and prints the status line. Its parts are quoted below.

## A session

A session is made by `connect` and used with `send`, `recv` and `close`. The
blocking driver is `shell/client.mdk`:

```
connect : (host : String) -> Int -> TrustStore -> <Net host, Rand, Clock> Result TlsError (Session host)
send    : Session h -> Bytes -> <Net h> Result TlsError Unit
recv    : Session h -> <Net h> Result TlsError (Option Bytes)
close   : Session h -> <Net h> Result TlsError Unit
```

`host` is the name dialled and the name the server's certificate must carry,
and it is the host in the session's type, so a program bounded to one host
cannot open a session to another. `recv` gives the data of the next record or
records, and `None` once the peer sent its close_notify. `close` sends our
close_notify and closes the socket without waiting for the peer's.

`withSession` opens a session, runs a body and closes the session whatever the
body returns; the body's error comes before the close's. The request and
the answer of `tls/examples/get.mdk` are these:

```
fetch : Session "example.com" ->
  <Net "example.com"> Result TlsError (Option String)
fetch session = do
  () <- send session (B.encodeUtf8 request)
  statusLine session maxReads empty
```

The example offers `http/1.1`, so it takes the session from `connectWith` and
closes it itself (`overSession` runs `fetch`, then `close`):

```
options = { defaultConnectOptions | alpnProtocols = ["http/1.1"] }

main = match systemRoots ()
  Err why => giveUp "no trust store: \{why}"
  Ok store => match connectWith options "example.com" 443 store
    Err why => giveUp "the request failed: \{why}"
    Ok session => match overSession session
      Err why => giveUp "the request failed: \{why}"
      Ok None => giveUp "the answer held no status line"
      Ok (Some line) => println line
```

`connectWith` takes a `ConnectOptions` first; `connect` takes
`defaultConnectOptions`. Change a field of the default with a record update:
`{ defaultConnectOptions | operationTimeout = seconds 5 }`.

## The version and ALPN

Two fields of `ConnectOptions` shape the offer. `minimumVersion` is `Tls12` by
default, which offers TLS 1.3 and TLS 1.2 and lets the server choose; `Tls13`
offers TLS 1.3 alone, and a server that speaks TLS 1.2 alone then ends the
connection with a `PeerAlert` of protocol_version. `alpnProtocols` is the list of
ALPN names to offer, none by default: with names, `negotiated` gives the one the
server chose, and a server that insists on ALPN and speaks none of them (OpenSSL's
`s_server -alpn` does) ends the connection with its no_application_protocol
alert; a server that ignores ALPN chooses none, and `negotiated` gives `None`. `negotiated session` also names the version,
the suite and the group.

## The AEADs

The AEADs the client offers are the `ciphers` field of the engine's `Config`
(`tls/lib/engine.mdk`), in order of preference, `[ChaCha20Poly1305, Aes128Gcm]`
by default. They are not a field of `ConnectOptions`: `connect` and
`connectWith` build their `Config` on the engine's default, so a program that
uses the shell offers both AEADs, ChaCha20-Poly1305 first, and cannot change
that list through `ConnectOptions`. `negotiated session` names the suite the
server chose. A connection under AES-128-GCM ends after 2^24 records in either
direction, sealed or opened, with a `LocalRefusal` whose reason is
`RecordRefused (AeadLimitReached n)` and whose text says to open a new
connection: it is this client's own limit, under TLS 1.2 as under TLS 1.3, and
the client does not send a KeyUpdate to avoid it (`tls/README.md`, "Not
claimed").

## A session shared by tasks

The non-blocking driver, `shell/client_async.mdk`, has the same operations as
`Async` values for a program under `runAsync`. Import it qualified, as
`net_async` is, and write its blocks with `defer`, not `do`. Their rows name
`Clock` beside `Net`, which a parked task needs to wait with a timeout. There is
no `withSession`: close the session yourself.

Several tasks may share one `AsyncSession`: two may send at once, a sender and a
receiver may share it, and two may receive. Records reach the wire in the order
they were sealed. A `send` waits until its own records are written, and a `recv`
queued behind another waits its turn. The limits of this are under "What to know
about time" and, for a task that fails the session while another waits, a
cancelled task and a closed descriptor, in the "Not claimed" of
[tls/README.md](README.md).

## The stores

A `TrustStore` is the anchors a server's chain must lead to. It is x509's, and
`connect` takes one:

- `systemRoots ()` reads the machine's CA bundle from the first of six paths
  that reads, and performs `Trust "system"`;
- `rootsFromFile path` reads a PEM file you name, and performs `Trust "custom"`;
- `rootsFromPem text` reads PEM text you hold, and performs `Trust "custom"`.

A CERTIFICATE block this library cannot read is skipped, and `skippedRoots
store` lists it. A store is refused when the text is not PEM, holds a block of
another label, or has no block it can read. `systemRoots` stops at the first path
that reads: if that bundle is refused, that is its error and the later paths are
not tried. `systemRoots ()` and `rootsFromFile` give a `RootsError`,
`rootsFromPem` a `TrustRefusal`; both have a `Display`. A program's manifest says which of the two it relied
on, so a program bounded to `Trust "system"` cannot make a store from a file.

## What an error means

Every ending is a `TlsError`, but one: `connect` stops the program if the
operating system's entropy source fails. `display` of a `TlsError` names the value
at fault and, but for `TransportFailed`, which gives the host's message alone,
what to do. What to do about each:

| Error | Do |
|---|---|
| `TransportFailed message` | read the host's message; it is the host's text for the dial, a send or a receive that failed |
| `DeadlinePassed duration` | the server is unreachable or slow: raise `handshakeDeadline` if it is only slow, and keep `operationTimeout` at least as long, since a handshake wait that expires at `operationTimeout` first is a `TransportFailed` |
| `OperationTimedOut duration` | (non-blocking) call `recv` again to keep waiting, as nothing it read was lost; raise `operationTimeout` if the peer is only slow |
| `WriteTimedOut duration` | (non-blocking) the session is closed, since part of a record may have been written: open a new one, and raise `operationTimeout` if the peer is only slow |
| `OverBudget bytes` | the peer sent that many bytes without completing a record: raise `readBudget` if the peer is honest |
| `PeerVanished` | the peer ended the connection without close_notify, so what it sent may be cut short |
| `PeerAlert alert` | the server ended the connection with an alert: read it, and its level (protocol_version when `minimumVersion` is `Tls13` and the server speaks TLS 1.2 alone, no_application_protocol when it speaks none of the ALPN names offered, handshake_failure when it has no suite, group or certificate curve in common) |
| `LocalRefusal alert reason fate` | this client refused the server for `reason`; the text says whether the alert was sent |
| `CertificateRefused alert refusal` | the text names what to check: the host name, the trust store, the certificate's dates or this machine's clock, or (for the rest) the chain the server presents, which is the server operator's to fix |
| `SessionClosed` | the session is closed: open a new one with `connect` |
| `NotAnIdentity refusal` | the host is not a name a certificate can be checked against: give a DNS name or an IP address |
| `BadOptions refusal` | a field of `ConnectOptions` that no connection can use: a `readChunk`, `readBudget` or `operationTimeout` out of range, or ALPN names the extension cannot carry (an empty name, one over 255 bytes, a list too long); the text names it |
| `NotStarted error` | the client could not write a ClientHello from the options, and sent nothing: the ALPN names fit the extension but not one ClientHello record. Drop or shorten the names |

An error ends the session: a later operation returns it again, except
`OperationTimedOut`. Data the engine delivered before an error in the same read
is given first, and the error on the next call.

## What to know about time

- The handshake has a deadline, `handshakeDeadline`, and each receive and send of
  it is bounded by `operationTimeout`, which ends the handshake as a
  `TransportFailed` when it is the shorter. After the handshake each call is bounded per operation, not
  in total: a non-blocking `send` waits for the records ahead of its own, each
  under its own `operationTimeout`, and a `recv` queued behind another waits for
  the receives ahead of it.
- The blocking driver's deadline starts when the TCP connection is open, and DNS
  and the connect itself have no timeout. The non-blocking driver's deadline
  covers the connect but not the DNS lookup.
- After the handshake the blocking driver's timeout is fatal and anonymous: an
  expired wait is a `TransportFailed` with the host's text, and the session ends.
  Use the non-blocking driver for a receive that can be retried, or a long
  `operationTimeout`.
- The non-blocking driver dials only the first address a name resolves to, so a
  name whose first address refuses fails there where the blocking driver would
  try the next. Dial an address, or a name that has one.

## The example and its manifest

`medaka manifest tls/examples/get.mdk` prints `tls/examples/get.manifest.toml`: the
capabilities `Clock`, `FileRead` (the six paths of `systemRoots`), `Net =
"example.com"`, `Rand`, `Stderr`, `Stdout` and `Trust = ["system"]`. A manifest
lists what a program may do, not what it does. The example ends with status 1
and its reason on standard error when its trust store is refused or its
connection fails, and, by its source, when the answer holds no status line.

The interpreter has no sockets: build the example with `medaka build` and run
the program. A project outside `tls/` declares `tls`, `x509` and `xcrypto` as
dependencies and spells the imports `tls.shell.client` and `x509.shell.roots`;
the scratch projects of `tls/test/manifest_test.mdk` show the manifest and the
imports.
