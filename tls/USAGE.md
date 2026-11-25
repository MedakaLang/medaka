# Using the TLS client

How to open a TLS 1.3 session from a Medaka program, what its errors mean and
what to do about each. It says nothing beyond [tls/README.md](README.md), which
holds each claim with the test that checks it, and what is not claimed. The
client offers TLS 1.3 alone, one cipher suite (ChaCha20-Poly1305) and one group
(X25519), and has not been tried against a real host: a real server may refuse
that offer.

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
body returns; the body's error comes before the close's. This is how
`tls/examples/get.mdk` sends a request and reads the answer:

```
fetch : Session "example.com" ->
  <Net "example.com"> Result TlsError (Option String)
fetch session = do
  () <- send session (B.encodeUtf8 request)
  statusLine session maxReads empty
```

```
main = match systemRoots ()
  Err why => giveUp "no trust store: \{why}"
  Ok store => match withSession "example.com" 443 store fetch
    Err why => giveUp "the request failed: \{why}"
    Ok None => giveUp "the answer held no status line"
    Ok (Some line) => println line
```

`connectWith` takes a `ConnectOptions` first; `connect` takes
`defaultConnectOptions`. Change a field of the default with a record update:
`{ defaultConnectOptions | operationTimeout = seconds 5 }`.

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
| `PeerAlert alert` | the server ended the connection with an alert: read it, and its level |
| `LocalRefusal alert reason fate` | this client refused the server for `reason`; the text says whether the alert was sent |
| `CertificateRefused alert refusal` | the text names what to check: the host name, the trust store, the certificate's dates or this machine's clock, or (for the rest) the chain the server presents, which is the server operator's to fix |
| `SessionClosed` | the session is closed: open a new one with `connect` |
| `NotAnIdentity refusal` | the host is not a name a certificate can be checked against: give a DNS name or an IP address |
| `BadOptions refusal` | a field of `ConnectOptions` that no connection can use: the text names it |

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
