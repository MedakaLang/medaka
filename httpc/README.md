# httpc/

An HTTP/1.1 client for Medaka over plain TCP. It builds a request through
checked constructors, sends it with a call that blocks or runs under `Async`,
reads the response, and follows redirects, all under three time budgets and a
ceiling on the bytes it will hold. A call may be pinned to one host. The host
is then in the call's effect row, and the compiler refuses a program that
dials another. `https` is refused until phase 4 of
[docs/design/HTTP-CLIENT-DESIGN.md](../docs/design/HTTP-CLIENT-DESIGN.md), the
design the package follows. The package depends on `url/` by path and on
nothing else outside the stdlib.

It has three layers. `httpc/lib` is pure: no top-level binding has an effect
in its checked type (the blind spots of that check are under Known holes).
`httpc/shell` holds every binding that touches the host, and the rows of its
bindings name `Clock` and `Net` and nothing else. `httpc/testkit` and
`httpc/test` hold what the tests share and the tests that need more than one
module.

| Path | Holds |
|---|---|
| `httpc/medaka.toml` | the package manifest |
| `httpc/lib/error.mdk` | `HttpError`, the one sum for every way a call fails to produce a response, with `Budget`, `Ceiling` and `RedirectRefusal` |
| `httpc/lib/request.mdk` | `Request`, `Method`, the checked constructors, `Destination`, `destination`, `encode`, `refuseUnless`, `defaultPortOf`; it holds the request serializer, a copy (see "The copy") |
| `httpc/lib/response.mdk` | `Response`, a wrapper over the stdlib parser's result, and its accessors |
| `httpc/lib/engine.mdk` | `Engine`, `Step`, `start`, `feed`, `peerClosed`, `maxWireBytes`, `maxInterimResponses` |
| `httpc/lib/redirect.mdk` | `Pinning`, `Decision`, `decide`, `sameOrigin`, `maxHops` |
| `httpc/lib/origin.mdk` | `Origin`, `http`, `httpAt`, `originHost`, `originPort`, `originOf`, `hopUrl` |
| `httpc/lib/client.mdk` | `Client`, `defaultClient`, the setters `withConnectBudget`, `withSilenceBudget`, `withDeadline`, `withWireCeiling` and the accessors beside them |
| `httpc/shell/exchange.mdk` | `exchange`: one request and its response on one new connection, under the budgets; `readSize` |
| `httpc/shell/client_async.mdk` | `send`, `get`, `sendUrl` and `getUrl` over `Async`, and the redirect loop |
| `httpc/shell/client.mdk` | the same four names, blocking |
| `httpc/lib/error_test.mdk`, `httpc/lib/request_test.mdk`, `httpc/lib/response_test.mdk`, `httpc/lib/engine_test.mdk`, `httpc/lib/redirect_test.mdk`, `httpc/lib/origin_test.mdk`, `httpc/lib/client_test.mdk` | the tests of the modules beside them |
| `httpc/shell/exchange_test.mdk`, `httpc/shell/client_async_test.mdk`, `httpc/shell/client_test.mdk` | the tests of the three shell modules, each against the loopback peer |
| `httpc/testkit/script.mdk` | feeds byte scripts to the engine in tests, names a `Step` without its diagnostic text, and holds the helpers the tests share: the expected steps, the common scripts, the allocation measurement and the builders of requests and responses |
| `httpc/testkit/peer.mdk` | the loopback peer: one scripted server connection at a time, built from the stdlib's server half, with the budgets and helpers the driver tests share |
| `httpc/testkit/peer_main.mdk` | the peer as a program, started as a child process by the loopback test |
| `httpc/testkit/scratch.mdk` | what the two tests that write a scratch project and run the compiler on it share: the longest one run may take, and a module written into a directory |
| `httpc/testkit/script_test.mdk`, `httpc/testkit/peer_test.mdk` | the tests of the two kits |
| `httpc/test/hostile_peer_test.mdk` | what a hostile or broken peer can send, and the framing cases of the PDS client, held against the engine |
| `httpc/test/engine_cost_test.mdk` | the engine's allocation against the bytes it is fed |
| `httpc/test/loopback_test.mdk` | the calls against the loopback peer, and the blocking call against a peer in another process |
| `httpc/test/refused_test.mdk` | the programs the compiler refuses, each with its twin, and the two checked-in manifests |
| `httpc/test/boundary_test.mdk` | the purity test of `httpc/lib` and the fence of `httpc/shell` |
| `httpc/examples/pinned.mdk`, `httpc/examples/fetch.mdk` | a program with one pinned call, and the command-line client for trying the package by hand |
| `httpc/capabilities/pinned.toml`, `httpc/capabilities/fetch.toml` | what `medaka manifest` prints for the two examples |

## Making a call

There are four calls, each in two modules. `httpc/shell/client.mdk` blocks and
`httpc/shell/client_async.mdk` runs under `Async`. The blocking call is
`runAsync` of the async one, so the two share every line of the redirect loop
and of the exchange. As `medaka check` prints the blocking ones:

```text
send    : Client -> Origin h -> String -> Request -> <Clock, Net h> Result HttpError Response
get     : Client -> Origin h -> String -> <Clock, Net h> Result HttpError Response
sendUrl : Client -> Url -> Request -> <Clock, Net> Result HttpError Response
getUrl  : Client -> Url -> <Clock, Net> Result HttpError Response
```

The async ones return the same results in `Async <Clock, Net h | e>` and
`Async <Clock, Net | e>`, so they run inside a larger async program.

A **pinned** call is `send` or `get`. It takes an `Origin h`, made by `http
host` (port 80) or `httpAt host port`, and a target: the path and query on
that origin, such as `/a?b`. Its row carries `Net h`, the origin's own host.
Every hop of the call dials that host, and a redirect that leaves the origin,
by host or by port, is delivered to the caller and not followed.

An **unpinned** call is `sendUrl` or `getUrl`. It takes a `Url` from
`url.lib.url.parse` and its row names `Net` for the whole domain. Each hop
dials the host the redirect names, and a hop to another origin drops
`authorization`, `cookie` and `proxy-authorization` from the request that
travels.

Both kinds take a `Client` as their first argument. `defaultClient` is the
one way to begin, and the setters change one budget at a time. A response is
`Ok` whatever its status, and a call that gives no response is an `HttpError`
whose constructor a caller matches and whose text it never reads.

The pinned example, copied from `httpc/examples/pinned.mdk`, which `medaka
check` accepts and which is never run:

```medaka-nocheck: copied from httpc/examples/pinned.mdk, which medaka check accepts
pinnedGet : Unit -> <Clock, Net "example.com"> Result HttpError Response
pinnedGet () = get defaultClient (http "example.com") "/"
```

A blocking call runs a scheduler of its own. Made from inside async code it
holds the caller's scheduler until it returns, and it cannot serve a peer in
its own process (L9; by construction, `runAsync` of the async call: not
measured). Async code calls the async module.

## Trying it by hand

`httpc/examples/fetch.mdk` is a command-line client over the blocking calls.
`fetch <url>` calls `getUrl`. `fetch --pinned <port> <target>` calls `get` on
`127.0.0.1` at that port. It prints `status <n>` and the body, or `error
<constructor>`, and exits 0 whichever happened. A blocking call cannot serve
its own peer, so the example is run against a server started by hand. From the
repository root, with a built `./medaka` and `python3`:

```sh
mkdir www
printf 'hello from loopback\n' > www/hello.txt
python3 -m http.server 8765 --bind 127.0.0.1 --directory www &
server=$!
MEDAKA_ROOT="$PWD" ./medaka build httpc/examples/fetch.mdk -o fetch
./fetch http://127.0.0.1:8765/hello.txt
./fetch --pinned 8765 /hello.txt
./fetch --pinned 8765 hello.txt
./fetch http://127.0.0.1:1/
kill "$server"
```

The output is what that run printed, apart from the server's own log lines:

```text
status 200
hello from loopback
status 200
hello from loopback
error RequestRefused
error ConnectFailed
```

The second pinned target, `hello.txt`, does not start with `/`, so the call is
refused before it dials. Nothing listens on port 1, so the dial is refused and
the call fails at once.

## What each budget does

A `Client` holds three time budgets and a ceiling on bytes. `defaultClient` in
`httpc/lib/client.mdk` holds the value of each, and a caller replaces one with
`withConnectBudget`, `withSilenceBudget`, `withDeadline` or `withWireCeiling`,
which change that value alone. A tighter budget fails loudly, as `BudgetSpent`.

- **Connect** bounds the dial. It restarts on each hop, since each hop is a new
  connection.
- **Silence** bounds each wait for the peer's next bytes. Any byte restarts
  it, and it restarts on each hop. It does not bound the write.
- **Deadline** bounds the whole call, from before the first hop to the last
  byte of the last one: every redirect hop and the write of each request,
  except name resolution (L5). One deadline spans every hop, so a chain of
  redirects each answered in time can still spend it.
- **Each wait is the smaller of its own budget and what remains of the
  deadline.** No wait runs past the deadline, except name resolution (L5), and
  a call with nothing left of it fails before it waits again. The write has no budget of its own, only the
  deadline's remainder.
- **The wire ceiling** is the most a response may hold on the wire. A `Client`
  can lower it and never raise it: `withWireCeiling` clamps to the range from
  0 to `maxWireBytes`. The memory a call holds is bounded, and it scales with
  the ceiling, a constant factor above it plus a base: not the ceiling plus
  one read (the read size is `readSize` in `httpc/shell/exchange.mdk`). Known
  holes says what was measured.

A failed wait is classified by the clock and never by the stdlib's text. A
wait that fails after at least its own length is a spent budget, and the
error is `BudgetSpent` of the bound that set the wait: the budget's own
constructor when it was not longer than what remained of the deadline, and
`Deadline` otherwise. A wait that fails sooner is `ConnectFailed` for the dial
and `TransportFailed` for a read or a write.

A budget fires at the scheduler's next wake (L10), never before its length.

## What the type guarantees, and what it does not

A pinned call performs `<Clock, Net h>`, where `h` is the host of its
`Origin h`. A function whose row allows `Net "api.example.com"` cannot call it
with an origin of another host, and the compiler refuses the program. `medaka manifest` of
such a function prints the host: `httpc/capabilities/pinned.toml` is what it
prints for the pinned example, `Clock = true` and `Net = "example.com"`, and
`httpc/capabilities/fetch.toml` is what it prints for `fetch`, which calls
`getUrl` and so names `Net` whole. `httpc/test/refused_test.mdk` compares each
file with the command's output.

`Origin` has no constructor outside `httpc/lib/origin.mdk`. `http` and
`httpAt` are the only ways to make one for a host, and they check nothing:
every pinned call builds its URL from the origin and the target with
`url.parse`, and refuses unless the parse gives back the origin's host and
port. An origin written `evil.com/x` or `a@b` is therefore refused when it is
used, and not when it is made. An IPv6 origin is written without brackets, in
the canonical spelling the parser gives (`httpAt "::1" 8080`); another
spelling of the same address is refused. An origin for a host known only at
run time is an `Origin *` (made by `originOf`, or by an unpinned call), and a
call on it names `Net` whole.

Each program below is refused with a twin that differs by one line and is
accepted, so a refusal is not an unrelated error. The compiler refuses:

- a function with a pinned row that calls the blocking `get` with another
  host literal (`performs <Net "evil.example.net"> where only <Clock, Net
  "api.example.com"> is allowed`), with a host computed at run time, or calls
  `getUrl` (each is `performs <Net> where only <Clock, Net "api.example.com">
  is allowed`);
- the same two mistakes in the async calls: another host literal
  (`authority index mismatch: "evil.example.net" is not covered by
  "api.example.com"`) and `getUrl` (the whole domain is not covered by it);
- an `Origin` built from outside its module (`unbound variable` for the
  constructor), and an import of its constructor (the type is exported
  abstractly);
- an `Origin *` returned as the origin of one host, and the origin of one host
  returned as the origin of another (`authority index mismatch`: an authority
  in a type argument is invariant).

What the type does not guarantee:

- **The port.** `Net` knows names, so the type pins the host and not the port.
  A pinned call dials the origin's own host and port on every hop, and a
  redirect to another port is delivered and not followed (L6). The URL check's
  port comparison and the loop's re-check are defences that no test turns red.
- **Anything about an unpinned call.** Its row is the whole domain.
- **Time and resolution.** A row says nothing about how long a call waits or
  whether a name resolves (L5).

## What it refuses

A refusal is an `Err` or a `Failed` that names the constructor. A test
matches the constructor, except `httpc/lib/origin_test.mdk`, which also
matches the reason text of `hopUrl`'s three checks. The reasons are of two
kinds: a rule that makes a request unable to carry what a peer would read as
framing, and a rule that stops a peer from making the client hold unbounded
memory or go where its caller did not mean.

A request, before a byte is sent (`RequestRefused`):

- **A field the caller may not set.** `withHeader` refuses these names, in any
  case: `host`, `content-length`, `transfer-encoding`, `connection`,
  `keep-alive`, `te`, `trailer`, `upgrade`, `expect` and `proxy-connection`.
  They are the framing and connection-management names of the Fetch
  Standard's list of forbidden request headers. `encode` writes `host`,
  `connection` and `content-length` itself, so a caller cannot send two. A
  field that asks for an upgrade or for `100-continue` would change what the
  engine has to read. The list is `reservedNames` in `httpc/lib/request.mdk`.
  A name that is empty or not an HTTP token, and a value with any byte
  outside printable ASCII, are refused too, so a line break cannot enter a
  header.
- **A body on a `Get`.** `withBody` on a `Get` is refused (RFC 9110 section
  9.3.1). A `Delete` or `Options` may carry one.
- **A destination it will not dial.** `destination` accepts only the schemes
  `http` and `https`, and refuses a URL that carries userinfo. A URL with a
  password in it is a way to put a credential in a log or a `Referer`, and
  design section 4.2 says `httpc` refuses one.

A response (`ResponseMalformed`, `CeilingExceeded`, `NoResponse`):

- **A `101`.** The request cannot ask for an upgrade, since `upgrade` is
  reserved, so a server that switches protocols anyway is wrong.
- **More than `maxInterimResponses` interim responses**, `1xx` other than
  `101`, which the engine reads and drops. The sixth is
  `CeilingExceeded InterimCeiling`.
- **A response that does not fit the wire ceiling.** `start n` takes the
  ceiling for one exchange, clamped to `maxWireBytes` in
  `httpc/lib/engine.mdk`: every head the stdlib admits, one for each interim
  response and the final one, the largest body and the chunk framing. The
  first feed that carries the exchange past the ceiling fails as
  `CeilingExceeded WireCeiling`, unless a response ended before it.
- **A head or body over the stdlib's ceilings** (`CeilingExceeded
  ParserCeiling`), found before the body arrives when the head alone declares
  it, such as a `content-length` over `maxHttpBodyBytes` in
  `stdlib/http.mdk`. A head with no blank line within the longest head the
  stdlib admits is the same refusal, decided by its size alone.
- **A chunked body of more than `maxHttpChunks` chunks** (65536 today;
  `CeilingExceeded ParserCeiling`; `stdlib/http.mdk`), whatever its size, once
  the stream's end has arrived: an unfinished endless stream is cut by the wire
  ceiling first. A legitimate response of 200 000 one-byte chunks is refused,
  where curl and Node deliver it. No test holds the count: Known holes.
- **A framing form the stdlib refuses beyond its numbered rules.** Each is
  `NeedMore` until the close and `ResponseMalformed` there (L1): a status
  line with no space after the code (`HTTP/1.1 200`; RFC 9112 section 4
  requires the space even when the reason is empty), and a list in
  `transfer-encoding` such as `chunked, chunked` or `gzip, chunked` (RFC 9112
  section 6.1).
- **A `1xx`, `204` or `304` head with a `content-length` or
  `transfer-encoding` field that the stdlib does not frame as an empty body**
  is `ResponseMalformed` at once (L4). `content-length: 0` is delivered.
- **Anything the stdlib parser calls malformed**, at the close or when a
  ceiling is reached. See "Where it differs from the stdlib's parser, and its
  limits".
- **No bytes at all** before the close is `NoResponse`.

A pinned call, before it dials (`RequestRefused`). Its URL is the origin's
`http` host and port with the target after it, read by `url.parse`, and the
call is refused unless the parse gives back the origin's host and port. So a
refusal is:

- **A target that is not origin-form.** One that does not start with `/`, has
  a fragment, or is refused by the URL parser (a space, a bad escape, a
  backslash). A target that starts with two slashes is a path, since it cannot
  move the host.
- **An origin whose host `url.parse` does not give back.** A host with a `/`,
  an `@` or a second `:`, an empty host, an IPv6 host not in the parser's
  canonical spelling, or a port outside the range of a port. Host names are
  compared without case.

A call of either kind, before it dials: an `https` URL given to `sendUrl` or
`getUrl` is `RequestRefused`, and a request is refused before it dials, by the
URL parser or the serializer (the serializer's own refusal arm is held by no
test: Known holes). Nothing is sent in plain text to an `https` URL.

A call once it is under way:

- **A dial that fails** is `ConnectFailed`, and a budget that runs out is
  `BudgetSpent` of the bound that set the wait (see "What each budget does").
- **A request whose write fails** is `TransportFailed`, even when the server
  had answered (L8).
- **A read that fails** is `TransportFailed`. Only end of stream is the
  close: a read error is not the end of a response with no length, so the
  bytes held are not delivered as one.
- **A redirect to `https`** that an unpinned call meets is
  `RedirectRefused (UnsupportedScheme "https")`, and nothing is dialled. For a
  pinned call `decide` delivers it, as it delivers any redirect that leaves its
  origin; that the pinned loop then returns it is not held by a test (Known
  holes).

A redirect (`decide`). Under `Pinned` a response that is not followed is
delivered, whatever is wrong with it. Under `Unpinned` it is refused, and the
first of these that applies is the one named:

- a `location` that is not exactly one field, not UTF-8 or refused by
  `url.lib.url.join` against the hop's URL (`BadLocation`);
- a target whose scheme is not `http` or `https` (`UnsupportedScheme`);
- a target that carries userinfo (`UserinfoInLocation`);
- a hop from `https` to `http` (`Downgrade`);
- a hop past `maxHops` (`TooManyHops`), which binds a `Pinned` call too, so
  a redirect loop within one origin ends.

The reasons for the redirect rules are in design section 2.2. In short, a
peer chooses the target, so the client treats it as untrusted data and
refuses what a browser would repair.

## What it does not do yet

- **No HTTPS.** An `https` URL, and an unpinned redirect to one, is refused
  until phase 4. There is no `https` origin and no TLS.
- **No connection reuse.** Each hop is a new connection and sends
  `connection: close`.
- **No gzip.** The client sends no `accept-encoding` field of its own and
  decodes no content coding.
- **No proxy**, no cookie jar, no retry, no cache, no redirect policy switch.
- **No user agent.** The client sends no `user-agent` field of its own. A
  caller may set one with `withHeader`.
- **No streaming.** A response is held whole until it ends, and a request body
  is sent whole. A body over `maxHttpBodyBytes` needs an incremental parser,
  which is stdlib work.
- **No `HEAD` or `CONNECT`.** The stdlib parser has no way to be told that a
  response to a `HEAD` declares a length and sends no body, so `Method` has
  no `Head`.

## What a caller can see

- `encode` writes the request line, `host`, the caller's fields in the order
  they are held, `connection: close`, then `content-length` when it applies,
  the blank line and the body. `connection: close` is always sent, since
  nothing reuses a connection yet.
- `content-length` is written when the body is not empty or the method is
  `Post`, `Put` or `Patch`, and left out otherwise (RFC 9110 section 8.6).
  A `Get` without a body has none.
- The `host` field is the URL's host text, in brackets for an IPv6 literal,
  and followed by the port only when it is not the scheme's default. The host
  that is dialed is the host text with no brackets.
- The target is the path, `/` when the path is empty, then `?` and the query
  as written. The fragment is never sent.
- `withHeader` lowercases the name, removes every field already held under
  that name and appends the new one at the end of the fields. A field set
  twice is therefore replaced, and it moves to the end. There is no append.
  `withBody` sets `content-type` the same way. `withoutHeader` takes a name
  in any case.
- A response is `Ok` whatever its status. A `404` is a `Done` with status 404.
- `Done response n`: `n` is the number of bytes the engine held past the end
  of the response. The engine reports the count and does not call it an
  error, and the calls discard the bytes (L7).
- An empty `feed` changes nothing. Only `peerClosed` means the peer closed.
- A response that declares no length ends at the close: `peerClosed` gives
  `Done` for it, with no excess.
- A pinned call returns what it will not follow: a cross-origin,
  downgrading, userinfo-bearing or unparseable `Location` is a `Deliver`, and
  only the hop limit refuses.
- The statuses `decide` follows are 301, 302, 303, 307 and 308. Another
  status, and one of these with no `location`, is delivered.
- A `303` answering anything but `Get`, and a `301` or `302` answering `Post`,
  follow as a `Get` with no body, and the rewrite also drops `content-type`,
  `content-encoding`, `content-language` and `content-location`. Any other
  method under a `301` or `302`, and every `307` and `308`, repeat the
  request as it was.
- An unpinned hop to another origin drops `authorization`, `cookie` and
  `proxy-authorization` from the request that travels, and a later hop back
  to the first origin does not restore them. Origin is scheme, host text and
  effective port, so an `http` host written with no port and with port 80 is one origin.
- A target with no fragment takes the hop URL's fragment (RFC 9110 section
  10.2.2).
- Each hop is a new connection, closed before its result is returned, whatever
  the result is (held by a test for four failure kinds; the other results were
  observed by hand). Reading stops at the first complete response and never
  waits for the close. Known holes lists three more claims about a hop that no
  test holds.
- The call's clock starts once, before the first hop. A hop's connect and
  silence budgets start again with the hop, and its deadline is what remains
  of the call's.

## Where it differs from the stdlib's parser, and its limits

The engine does not parse a response. It finds where a response ends through
`http.responseBoundaryWithin` and reads it with `http.parseResponseClassified`
over exactly those bytes, so `stdlib/http.mdk` remains the one owner of
framing. Four limits of the engine follow, named L1 to L4 as the tests and
`httpc/lib/engine.mdk` cite them. The calls add L5 to L12, under "Limits of
the calls".

- **L1: a malformed head is found at the close or at a ceiling, not when it
  arrives.** The parser gives an incomplete message and a malformed one the
  same class, and `responseBoundary` answers `None` for both. The engine reads
  only the class that means a ceiling was hit. A peer that sends a bare line
  feed, an obs-fold, both `content-length` and `transfer-encoding`, two
  differing `content-length` fields, `transfer-encoding: gzip` or one of the
  framing forms listed under "What it refuses", and then holds the
  connection open, gets `NeedMore` until the close. The calls read on, and
  the silence budget cuts it as `BudgetSpent SilenceBudget`, not as
  `ResponseMalformed`.
- **L2: after the head, each feed costs the head plus the chunk heads.** The
  boundary call rereads from the start of the response, and the engine
  cannot skip a call, because only the stdlib knows whether the new bytes end
  the response. Its cost is linear in the bytes fed for a declared body, and
  for a head fed in pieces, and quadratic in the number of chunks when they
  arrive over many feeds, and in the size of the head times the number of
  feeds. `httpc/test/engine_cost_test.mdk` holds the linear shapes at three
  times the linear ratio, in "a declared body fed in 1 KiB pieces: 64x the
  bytes allocate at most 192x" and "a head fed in 64-byte pieces: 10x the
  bytes allocate at most 30x", and the quadratic one at the bound in
  "one-byte chunks fed in 1 KiB pieces: 10x the chunks allocate at most
  150x". Nothing here bounds it except the call's deadline. The cost of a
  one-byte chunk drip is CPU, more than one core while it lasts, and the
  deadline still fires on time: measured at deadlines of 3 s and 6 s, not at
  the default deadline (Known holes).
- **L3: the serializer is a copy.** See "The copy".
- **L4: a `1xx`, `204` or `304` response is framed by the stdlib through its
  `content-length` or `transfer-encoding` field**, where RFC 9112 section
  6.3 rule 1 ends it at its head. The stdlib would read the peer's next
  bytes as the body, and the engine cannot correct that without rewriting
  the peer's head, so it refuses a head of those statuses that carries a
  field of either name, unless the stdlib, given exactly the head, frames the
  response as the head alone: that is `content-length: 0`, which is
  delivered, as is the response the stdlib's own `serializeResponse` writes
  for an empty `204`. It reads the status code and the field names for this
  and never a value or a chunk size; where a response ends stays the
  stdlib's alone. A legitimate `304` with a nonzero `content-length`
  (RFC 9110 section 8.6) is refused too, as it already failed at the close.
  The refusal also fires on a head the stdlib rejects for another reason (no
  space after the code, `http/1.1`, a version other than `HTTP/1.0` and
  `HTTP/1.1`, a code of four digits, both framing fields), which the close
  would refuse anyway. The refusal is deleted when the stdlib frames these
  statuses by the status alone.

A follow-up for the stdlib, a response scan with the request side's verdicts,
would remove L1 and L2.

## Limits of the calls

These continue the numbering above. Each is a limit of what the calls do,
stated as one.

- **L5: name resolution is not bounded.** A host name blocks its thread in the
  resolver, outside every budget, and in the async calls it holds every other
  task until it returns. An IP literal does not resolve. The stdlib's blocking
  `net.connect` has no bound either, so the blocking calls are the async ones
  run to completion, and not a second loop over `net`. Both are gaps in the
  stdlib. The tests dial IP literals, except one row that resolves
  `localhost` (L12).
- **L6: the type pins the host and not the port.** `Net` knows names. The port
  of a pinned call is the origin's own on every hop (the dial uses it, whatever
  a hop's URL says), and a redirect to another port is delivered and not
  followed, which a test holds. The URL check's port comparison and the loop's
  re-check are defences that no test turns red (Known holes).
- **L7: bytes past a complete response are discarded**, and the connection is
  closed. The PDS client refuses them today, so moving it onto this package
  makes it quieter unless its contract keeps the refusal. A driver that reuses
  a connection must refuse them or close.
- **L8: a request whose write fails is `TransportFailed`**, even when the
  server had answered before the write failed. An early response, such as a
  `413` sent to a large upload, is not delivered.
- **L9: a blocking call blocks the scheduler of the code that calls it** when
  that code is async, and it cannot serve a peer in its own process.
- **L10: a budget fires at the scheduler's next wake.** It never fires early.
  The timed tests allow `budgetSlack` in `httpc/testkit/peer.mdk` past a
  budget's length, and a box slower than that fails them.
- **L11: no `https`** until phase 4.
- **L12: a host name dials the first address whose connect starts.** The call
  dials in `exchange` of `httpc/shell/exchange.mdk`, through
  `net_async.connectWithin`, whose runtime start (`mdk_net_connect_start` in
  `runtime/medaka_rt.c`) dials "the first address whose connect either succeeds
  or starts". A connect that starts and then fails is not followed by a try of
  the next address. Where the resolver gives `::1` first, `localhost` on a
  server that listens on IPv4 only fails with `ConnectFailed`, where `curl`
  reaches it (measured on 2026-11-29: `fetch http://localhost:8765/` printed
  `error ConnectFailed` against `python3 -m http.server --bind 127.0.0.1`,
  where `curl` printed the file). What a black-holed first address of a
  dual-stack public name does has not been measured.
  Both drivers do this: `httpc/shell/client_async.mdk` calls `exchange`, and
  `httpc/shell/client.mdk` runs those calls to completion. The blocking
  `net.connect` does walk the list, and has no bound (L5). The by-hand
  examples in this file use IP literals.

## The copy

The request serializer in `httpc/lib/request.mdk` is a copy of
`pds/lib/httpclient.mdk` at `ad9fcfa5e`, lines 22 to 83 and 112 to 195.
Design section 5.1 says the codec is moved here. The package may change
nothing outside `httpc/`, so it is copied, and the PDS drops its file in phase 5. Only
the request half was copied. The PDS's response vocabulary, its `findHeader`
and its response diagnostics have no twin here, since this package has one
`Response` and one error sum.

What the copy costs:

1. The serializer exists twice, and a defect fixed in one must be fixed in
   the other until phase 5. Nothing catches drift. The cross-file duplicate
   rule of the pre-commit hook scans `compiler`, `stdlib` and `sqlite` only,
   and no test of either project reads the other.
2. The copies differ on purpose in the `content-length` rule, in writing
   `connection: close` and in the reserved names, so phase 5 changes the PDS's
   wire bytes, not only its imports. They differ in form too, with the same
   results: renamed parameters, `emitHeaders` and `hasReservedRequestField`
   written with `each` and `any`, and no doctest. The error texts keep the
   PDS's `httpclient:` prefix.
3. Phase 5 is a caller migration, not an import swap: the files of the PDS
   that import `lib.httpclient` take its response vocabulary from there, and
   this package has none of it.
4. The PDS refuses a response followed by excess bytes today, and this engine
   delivers one with the count, and the calls discard the bytes (L7). That is
   a quieter behaviour for the PDS after phase 5, unless its contract keeps
   the refusal.

The module header of `httpc/lib/request.mdk` carries the same provenance and
the differences.

## How it is held

Run a test file by hand from the repository root, with `MEDAKA_ROOT` set to
it and a built `./medaka`:

```sh
MEDAKA_ROOT="$PWD" ./medaka test httpc/lib/request_test.mdk
```

The same form runs each file in the ledger. The files in `httpc/lib` and
`httpc/testkit/script_test.mdk` run under `--engines eval,native`. The rest run
natively. `httpc/test/hostile_peer_test.mdk` has two tests deeper than the
interpreter's call stack allows, `httpc/test/engine_cost_test.mdk` measures
allocation, and the shell tests, `httpc/testkit/peer_test.mdk` and
`httpc/test/loopback_test.mdk` use sockets, which the interpreter does not
provide to `medaka test`. `httpc/test/boundary_test.mdk` and
`httpc/test/refused_test.mdk` spawn `medaka check` and `medaka manifest`, and
`httpc/test/loopback_test.mdk` builds `httpc/testkit/peer_main.mdk` with
`medaka build` once, so it needs `clang`. It starts that program as a child
process, waits for it, kills it when it does not end, and disposes of it once
it has ended; a child that survives the kill is left, and the row fails. Each
of those needs the built `./medaka`.

### Claims ledger

One row per claim that holds now. The test is where it is checked, by file
and name. The control is a change made to a copy of the code or to the test
and reverted, that turned the named test red, and the cell says what the
change was. Where no control was run the cell says "none run", and such a row
is unproven by a control. A claim with no row below is made only where Known
holes says that no test holds it.

| Claim | Test (file, name) | Control seen red |
|---|---|---|
| Each reserved name, in any case, is refused with `RequestRefused`. | `httpc/lib/request_test.mdk`, "withHeader refuses every reserved name, in any case" | `upgrade` dropped from `reservedNames`; the test went red with "upgrade: accepted". The other names: none run. |
| A name that is empty or not a token, and a value with a control or non-ASCII byte, is refused, by `withHeader` and by the serializer under it. | `httpc/lib/request_test.mdk`, "withHeader refuses a name that is empty or not a token", "withHeader refuses a value with a control or non-ASCII byte", "the serializer refuses a method that is not a token, a target that is not origin-form and a bad host" | A line feed let through the serializer's own value check; only the serializer test went red ("a host with a bare LF: accepted"). The `withHeader` rows alone stayed green, because the stdlib's `makeHeader` refuses the line feed a second time. |
| `withBody` is refused on a `Get`, and a media type with a control byte is refused. | `httpc/lib/request_test.mdk`, "withBody on a GET is refused", "withBody refuses a media type with a control byte", "withBody sets the body and its content-type on a method that takes one" | none run |
| `withHeader` replaces, `withoutHeader` removes in any case, and `rewriteToGet` drops the body and the four body fields. | `httpc/lib/request_test.mdk`, "withHeader sets a lowercased field, and a second set replaces it", "withoutHeader removes a field in any case and leaves the rest", "rewriteToGet makes a GET with no body and none of the body's fields" | none run |
| The serializer's bytes for the PDS doctest's request are the PDS's, with `connection: close` added and `content-length: 0` dropped; the fields keep their order. The rest of the copy is not compared by any test. | `httpc/lib/request_test.mdk`, "encode: the PDS doctest request, with connection: close and no content-length", "encode: host, the caller's fields in order, connection, then content-length" | `content-length: 0` written on a `Get`; the first test went red with the extra field in the bytes. |
| `content-length` is written for a body, or for `Post`, `Put` and `Patch`, and for no other request. | `httpc/lib/request_test.mdk`, "encode: content-length is written for a body, or for POST, PUT and PATCH" | `content-length: 0` written on a `Get`; the row for a `Get` without a body went red. |
| The destination of a `Url`: scheme, host and port to dial; target as path then query, never the fragment; `host` field without the default port and with an IPv6 host in brackets. | `httpc/lib/request_test.mdk`, "destination: the scheme, the host and the port to dial", "destination: the target is the path then the query, never the fragment", "destination: the host field drops the scheme's default port and brackets IPv6" | none run |
| `destination` refuses a scheme that is not `http` or `https`, and any userinfo. | `httpc/lib/request_test.mdk`, "destination refuses a scheme that is not http or https", "destination refuses any userinfo" | none run |
| `methodToken` gives each method's token for the request line, and `validTargetByte` accepts `?` and `/` in a query and refuses `[` in a path and in a query. | `httpc/lib/request_test.mdk`, "methodToken is the token of the request line", "validTargetByte reads the path and then the query" | none run |
| Every request the property generates, once encoded, is read back by the stdlib's request parser with the same method, target, fields, body and `connection: close`. | `httpc/lib/request_test.mdk`, prop "encode then the stdlib's parseRequestClassified gives the request back", "the round trip oracle accepts a request with fields and a body, and refuses a wrong one" | `content-length: 0` written on a `Get`; the property failed and the oracle test went red. |
| Every `http` or `https` URL without userinfo that `url.parse` accepts has a destination whose `encode` is `Ok`, and the sweep that checks it reaches the claim and rejects a share of its inputs. | `httpc/lib/request_test.mdk`, prop "every URL url.parse accepts without userinfo and with a network scheme encodes", "the sweep reaches the claim, rejects a share of its inputs and every claimed input encodes" | none run |
| A response's `status`, `reason`, `headers` (order, duplicates, lowercase names), `header`, `headerValues`, `trailers` and `body` are what the stdlib built and parsed, for every body size to 40 bytes. | `httpc/lib/response_test.mdk`, "status, reason and body are what was built", "headers keeps the order and the duplicates, with the names lowercased", "header finds the first field of a name in any case", "headerValues gives every field of a name in received order", "an empty body and a status with no body", "the reason may be empty", "a chunked body has its coding removed and its trailers kept apart", "a body of every size from 0 to 40 bytes reads back whole" | none run |
| The error sum's constructors are distinct, compare by payload and print as written, and the test's list covers every constructor. | `httpc/lib/error_test.mdk`, "every error is equal to itself", "no two errors in the list are equal", "the same constructor with a different payload differs", "the constructors print as written", "the list covers every constructor of the sum" | none run |
| Every response in the engine tests ends in the same `Step` fed whole, in 1-byte pieces and in 7-byte pieces. | `httpc/lib/engine_test.mdk`, "split invariance: a declared, a chunked and a bodiless response end the same in every split" | none run |
| An engine is a value: one `NeedMore` fed two different continuations gives each its own answer, and an empty feed changes nothing. | `httpc/lib/engine_test.mdk`, "persistence: one NeedMore engine fed two different continuations gives each its own answer", "empty feed: an empty chunk changes nothing and is not a close" | A shared buffer with no copy on divergence; both tests went red (`hewor` where `world` was expected). |
| The engine's allocation is linear in the bytes fed for a declared body and for the size of a head alone, and each bound is three times the linear ratio. | `httpc/test/engine_cost_test.mdk`, "a declared body fed in 1 KiB pieces: 64x the bytes allocate at most 192x", "a head fed in 64-byte pieces: 10x the bytes allocate at most 30x"; `httpc/test/hostile_peer_test.mdk`, "PDS: chunked-body parse cost grows linearly with the body, at a fixed chunk count" | A scratch engine rebuilt the buffer on every feed (`if written == engine.held then` made `if False then`); the declared-body and head cost tests and the PDS cost row went red. |
| The engine's allocation in the number of chunks is quadratic (L2), and no worse than the bound. | `httpc/test/engine_cost_test.mdk`, "one-byte chunks fed in 1 KiB pieces: 10x the chunks allocate at most 150x" | none run |
| A head alone that declares a body over the stdlib's ceiling is `CeilingExceeded ParserCeiling`, before a body byte. | `httpc/lib/engine_test.mdk`, "early ceiling: content-length 5242881 fails with only the head fed"; `httpc/test/hostile_peer_test.mdk`, "content-length 5242881 fails with the head alone, before any body byte" | The head-only class check removed; the `engine_test` row went red (`NeedMore`). The `hostile_peer_test` row: none run. |
| A head up to the stdlib's longest is read, and a head with no blank line past it is `CeilingExceeded ParserCeiling`. | `httpc/test/hostile_peer_test.mdk`, "head limit: a head of 73,730 bytes is read, and one byte more is ParserCeiling", "101 fields, and a header section past 65,536 bytes, are ParserCeiling" | The limit's `+ 2 +` changed to `+ 0 +` and to `+ 4098 +`; the head-limit test went red both times. The old `headTooLong`, which asks the stdlib about the prefix, turned it red too. |
| Five interim responses then a final one is `Done`, a sixth is `InterimCeiling`, a `199` is dropped and a `101` is `ResponseMalformed`. | `httpc/lib/engine_test.mdk`, "interim: at most five interim responses", "interim: five interim responses then a final one is Done", "interim: a sixth interim response is CeilingExceeded InterimCeiling", "interim: a 199 is dropped, and the 200 after it is the final response", "interim: a 101 is ResponseMalformed"; `httpc/test/hostile_peer_test.mdk`, "five 100 Continue then a 200 is Done 200 with its body", "six 100 Continue then a 200 is InterimCeiling", "a 103 with a link field, then a 200, is Done 200", "a 101 Switching Protocols is ResponseMalformed" | `maxInterimResponses` made 4 turned the five-interim rows red; the final-response bound `code < 200` made `code < 199` turned the `199` row red. The other rows: none run. |
| The wire ceiling fails at the first feed past it unless a response ended within it, an interim response's bytes count against it, the diagnostic names the exchange's ceiling, `start` clamps a larger ceiling, and a close-delimited body ends at the close. | `httpc/lib/engine_test.mdk`, "wire ceiling: a close-delimited body fails at the first feed past start's ceiling", "wire ceiling: a response that ends within the ceiling is Done, whatever follows", "wire ceiling: start clamps a larger ceiling to maxWireBytes", "wire ceiling: maxWireBytes is 6,733,824", "wire ceiling: a response that ends past the ceiling within one feed is WireCeiling", "wire ceiling: an interim response's bytes count against it", "wire ceiling: past an interim response, the diagnostic names the exchange's ceiling", "close: a close-delimited response ends at peerClosed"; `httpc/test/hostile_peer_test.mdk`, "a close-delimited body past start 4096's ceiling is WireCeiling", "a response with no length is NeedMore, and Done at the close" | `H.maxHttpChunks * 16` made `* 8` turned the `maxWireBytes` row red; an interim response's bytes not subtracted (`room = engine.room - end,` made `room = engine.room,`) turned the interim-bytes and diagnostic rows red; `min engine.held engine.room` made `engine.held` turned the past-the-ceiling and interim rows red; the diagnostic printing `engine.room` turned its row red. The rows of `hostile_peer_test`: none run. |
| Zero bytes then the close is `NoResponse`; a declared body cut short, a head cut mid-field, a message with `transfer-encoding` and `content-length`, a bare line feed, an obs-fold, differing lengths, `gzip`, and a chunked body missing its last chunk are `NeedMore` and then `ResponseMalformed` at the close. | `httpc/lib/engine_test.mdk`, "close: zero bytes then the close is NoResponse", "close: a declared body cut short at the close is ResponseMalformed"; `httpc/test/hostile_peer_test.mdk`, "a declared body cut short is NeedMore, and malformed at the close", "a head cut mid-field is NeedMore, and malformed at the close", "no bytes, then the close, is NoResponse", "transfer-encoding and content-length together are NeedMore, and malformed at the close", "duplicate differing lengths, a bare LF and an obs-fold are malformed at the close", "a chunked response missing its zero chunk is NeedMore, and malformed at the close" | `peerClosed` treated as `NeedMore` for a failure; the `hostile_peer_test` rows other than the `NoResponse` row went red. The `NoResponse` row and the two `engine_test` rows: none run. |
| A status line with no space after its code, and a list in `transfer-encoding`, are `NeedMore` and then `ResponseMalformed` at the close (L1). | `httpc/test/hostile_peer_test.mdk`, "a status line with no space after its code is NeedMore, and malformed at the close", "a list in transfer-encoding is NeedMore, and malformed at the close" | none run (the rows hold the stdlib's behaviour) |
| A `1xx`, `204` or `304` head with a `content-length` or `transfer-encoding` field name, in any case, is `ResponseMalformed` at once, on the first head and after an interim response, unless the stdlib frames the response as its head alone (`content-length: 0`, which is delivered, as is an empty `204`, `304` or `100` that `makeResponse` and `serializeResponse` write); a field that only contains the name is not refused; a head the stdlib rejects for another reason is also `ResponseMalformed` (L4). | `httpc/test/hostile_peer_test.mdk`, "framing guard: a 100 with a framing field is ResponseMalformed", "framing guard: a 103 with a framing field is ResponseMalformed", "framing guard: a 199 with a framing field is ResponseMalformed", "framing guard: a 204 with a framing field is ResponseMalformed", "framing guard: a 304 with a framing field is ResponseMalformed", "framing guard: a field name is matched in any case", "framing guard: a field that only contains the name does not trigger it", "framing guard: a 100 with content-length, a good 200, then an evil 200 is refused, not Done 200 EVIL", "framing guard: content-length 0 on a 100 or a 103 is dropped, and the final response is delivered", "framing guard: content-length 0 on a 204 or a 304 is delivered", "framing guard: content-length 0 is matched in any case", "framing guard: a head the stdlib rejects for another reason is ResponseMalformed", "round trip: an empty 204 or 304 from makeResponse comes back in every split", "round trip: an empty 100 from makeResponse, then a 200, delivers the 200"; `httpc/lib/engine_test.mdk`, "framing guard: an interim response's head with content-length is refused before the next response", "framing guard: a head the guard refuses is refused with only its head fed, and after an interim response", "framing guard: a 200 with content-length, and a 204 with a field that only contains the name, are not refused", "framing guard: content-length 0 on a 204 is delivered, and on a 100 the final response is", "framing guard: a head the stdlib rejects for another reason is refused" | The guard removed (`if framedBodiless block headEnd && not (endsAtHead block headEnd) then` made `if False then`): the refusal rows of both files went red. The `endsAtHead` condition removed: the `content-length: 0` and empty-response rows of both files went red. The condition inverted: the `content-length: 4` and `transfer-encoding` refusal rows went red. The status test widened to every status: rows of both files that have nothing to do with the guard went red. The name matched as a substring: the two "only contains the name" rows went red. |
| A response followed by excess bytes is `Done` with their count. | `httpc/lib/engine_test.mdk`, "excess: a declared body plus 5 bytes is Done with 5"; `httpc/test/hostile_peer_test.mdk`, "a declared body of 2 and 5 more bytes is Done 200 hi with excess 5", "a complete chunked response then the start of another is Done with the start as excess", "a 204 with no framing then 3 more bytes is Done 204 with excess 3" | The count forced to 0; the three `hostile_peer_test` rows went red, in the whole-feed split only (see "Known holes"). The `engine_test` row: none run. |
| The cases of the PDS client's own test file hold against the engine, each in every split except the cost case, which runs once per size. | `httpc/test/hostile_peer_test.mdk`, the tests whose names begin with `PDS:` (the cost case is "PDS: chunked-body parse cost grows linearly with the body, at a fixed chunk count") | `peerClosed` treated as `NeedMore` for a failure turned five of them red ("PDS: unsupported transfer coding remains rejected", "PDS: a truncated status line is ResponseMalformed at the close, and no byte at all is NoResponse", "PDS: a chunk size of 100001 hex is ParserCeiling at the close", "PDS: a declared body one byte short of its length has not ended", "PDS: a chunked response still short of its terminator has not ended"); the count forced to 0 turned red "PDS: a peer that sent on past its response ends where the response did". The other rows: none run. |
| A response built by the stdlib's `makeResponse` and `serializeResponse` comes back from the engine with its status, reason, fields and body, in every split. | `httpc/test/hostile_peer_test.mdk`, "round trip: a response from makeResponse and serializeResponse comes back in every split" | none run |
| The script kit cuts in order, counts the pieces after a response's end as excess, stops at a failure, names a `Step` without text, and its shared helpers build and name what they say. | `httpc/testkit/script_test.mdk`, "pieces cuts in order, the last piece shorter", "feedAll counts the pieces after the response's end as excess", "feedAll stops at a failure", "feedAllThenClose closes only an engine that needs more", "describe names each error's constructor and no text", "outcome adds the body's text to a response, and nothing to any other step", "done, needMore and failed spell the steps describe gives", "fed and fedThenClosed run a script in every split, without and with the close", "continue100 is an interim response, and a final one follows it", "measure gives the bytes a run allocated and the step it reached", "errorName and refusalName give a constructor, with the budget, ceiling or refusal", "headerTexts reads each field as name and text, in order", "setAll sets each field in turn, and stops at the first refusal", "responseBytes builds the response the stdlib parses back, with its content-length" | none run |
| A status other than the five, or one of the five with no `location`, is delivered under both pinnings. | `httpc/lib/redirect_test.mdk`, "a status other than 301, 302, 303, 307 and 308 is delivered, location or not", "a followed status with no location field is delivered" | none run |
| A `location` that is doubled, not UTF-8 or refused by `join`; a scheme that is not `http` or `https`; a target with userinfo. Each is delivered when pinned and refused with its own constructor when not. | `httpc/lib/redirect_test.mdk`, "two location fields, a value that is not UTF-8 or one url.join refuses: delivered when pinned, BadLocation when not", "a target that is not http or https is delivered when pinned, UnsupportedScheme when not", "a target with userinfo is delivered when pinned, UserinfoInLocation when not" | none run |
| A hop from `https` to `http` is delivered when pinned and `Downgrade` when not. | `httpc/lib/redirect_test.mdk`, "a redirect from https to http is delivered when pinned, Downgrade when not" | The downgrade refusal removed; this test and the refusal-order test went red. |
| Unpinned, a target on another origin is followed without `authorization`, `cookie` and `proxy-authorization`; pinned it is delivered. | `httpc/lib/redirect_test.mdk`, "a target on another origin is delivered when pinned; unpinned it is followed without credentials" | Credentials kept across an origin change; this test went red, with the relative-location, fragment and hop-back tests. |
| A target on the same origin is followed with the fields kept, an `http` host with no port and with port 80, and an IPv6 host written two ways, being one origin. | `httpc/lib/redirect_test.mdk`, "a target on the same origin is followed with the fields kept, pinned or not", "sameOrigin: scheme, host and effective port decide, and a URL with no host has no origin" | none run |
| The tenth hop is the last, for both pinnings, and the refusals come in the table's order. | `httpc/lib/redirect_test.mdk`, "the tenth followed hop is the last: n = 10 refuses TooManyHops, pinned or not", "a chain of redirects ends at the limit with TooManyHops, pinned or not", "refusals come in the order BadLocation, UnsupportedScheme, UserinfoInLocation, Downgrade, TooManyHops" | The limit `hops >= maxHops` made `hops > maxHops`; both hop-limit tests went red. The order test went red when the downgrade refusal was removed. |
| A `303` answering any method but `Get`, and a `301` or `302` answering `Post`, are followed as a `Get` with no body and without the four body fields, and the encoded rewrite has no `content-length`. | `httpc/lib/redirect_test.mdk`, "a 303 answering any method but Get is followed as a Get with no body", "the rewritten request is a Get on the wire with no content-length", "a 301 or 302 answering Post is followed as a Get with no body" | none run |
| A `301` or `302` answering `Put`, `Patch`, `Delete` or `Options`, and every `307` and `308`, keep method, body and fields. | `httpc/lib/redirect_test.mdk`, "a 301 or 302 answering Put, Patch, Delete or Options, and every 307 and 308, keep method and body" | A `301` rewriting a `Put`; this test went red. |
| A relative `location` is resolved against the hop's URL, and a target with no fragment takes the hop URL's. | `httpc/lib/redirect_test.mdk`, "a relative location is resolved against the hop's URL", "a target with no fragment takes the hop URL's, and one with a fragment keeps its own" | Credentials kept across an origin change; both went red, through the credential fields their requests carry. The resolution and the fragment rule themselves: none run. |
| A credential removed at one hop stays removed on a hop back to the first origin. | `httpc/lib/redirect_test.mdk`, "a credential removed at one hop stays removed on a hop back to the first origin" | Credentials kept across an origin change; red. |
| No top-level binding of `httpc/lib` has a host effect in its checked type: `medaka check` prints no `<` row for any binding of any module of `httpc/lib`; no `lib` module imports a test kit, however the line is spaced; a re-export is of `lib.*` or `url.lib.*` only. The test scans every `lib` module, and a pin names how many. | `httpc/test/boundary_test.mdk`, "real tree: every module is scanned, binding lines are read, and there are no findings", "controls: each leak is exactly one finding, a pure module none", "vacuity: the scan of a copy of the real lib names an added <Clock> binding" | The row filter made to match nothing; the controls and the vacuity test went red. Removing the `url.testkit` clause from the test-kit check turned control j red, removing `url.lib.` from the allowed prefixes turned control k red, and `isLibPath` accepting any `url.` prefix turned control n red. Each scratch control gives exactly one finding, or none for a pure module. The scan made to skip its first module (`traverse scanModule (drop 1 paths)`); the real-tree test went red (`member 1 of 3: expected 7 but got 6`), and the controls and the vacuity test with it. |
| A pinned call's URL is the origin's host and port with the target after it: the port is written only when it is not the default, an IPv6 host is bracketed, an upper-case host is accepted and the URL's host is lower case, and a target that starts with two slashes is a path that does not move the host. | `httpc/lib/origin_test.mdk`, "a default-port origin gives a URL without a port", "another port is written, with the target's path and query", "an IPv6 origin is bracketed in the URL", "an origin written in upper case is accepted, and the URL's host is lower case", "a target that starts with two slashes is a path and does not move the host" | none run |
| A pinned target is refused by the check that fires, each row naming it: one that does not start with `/` as not origin-form, one with a fragment as carrying a fragment, and an origin host the URL parser reads as another host (`evil.com/x`, `a@b`, `0:0::1`) as another host. | `httpc/lib/origin_test.mdk`, "a target that does not start with a slash is refused as not origin-form", "a target with a fragment is refused for its fragment", "an origin host the URL parser reads as another host is refused as another host" | The leading-slash check removed from `hopUrl`; the first test went red (`: expected Err "the target is not origin-form" but got Ok "http://h"`, on the target `""`). The fragment check removed; the second went red (`/a#f: expected Err "the target carries a fragment" but got Ok "http://h/a#f"`). The host comparison removed; the third went red (`evil.com/x: expected Err "the URL names another host than the origin" but got Ok "http://evil.com/x/"`). |
| A target, an origin host or a port that the URL parser itself refuses (a space, a bad escape, a backslash; the hosts `h:1` and `""`; the ports 70000 and -1) is `RequestRefused` with a text other than `hopUrl`'s three; the row does not tell the parser's refusal from any other `RequestRefused` text. `hopUrl`'s own port comparison has no row, since no input was found that reaches it: removing it left the file green, and no control for it was made. | `httpc/lib/origin_test.mdk`, "a target, an origin host or a port the URL parser refuses is refused by the parser" | none run |
| The origin of an unpinned hop holds the destination's host and port. | `httpc/lib/origin_test.mdk`, "the origin of an unpinned hop holds the destination's host and port" | none run |
| `defaultClient` holds the budgets and the ceiling its binding names, each setter changes its own value and no other, and setters compose in any order. | `httpc/lib/client_test.mdk`, "the default client connects within 10 seconds, waits 30 for silence and 120 in all", "each setter changes its own value and no other", "setters compose in any order" | none run |
| The wire ceiling of a `Client` is clamped to the range from 0 to `maxWireBytes`. | `httpc/lib/client_test.mdk`, "the wire ceiling is clamped to zero and to the engine's ceiling" | The clamp removed (`ceilingLimit = n`); the test went red (`member 1 of 4`: the ceiling one past `maxWireBytes` came back unclamped). |
| The loopback peer records a request as the stdlib parsed it, frames a request that arrives in pieces once and keeps the bytes after it, writes bytes as written, pauses and drips, holds a connection open until the client closes, and ends every script within its hold limit, including a script whose write fails because the client closed. | `httpc/testkit/peer_test.mdk`, "a request the client writes is recorded as the stdlib parsed it", "a request that arrives in pieces is framed once and the bytes after it are kept for the next", "bytes the peer writes arrive as written", "a pause delays the next act by at least its length", "a drip writes one byte at a time with the pause after each", "a connection awaiting its close stays open until the client closes, then the script ends", "a script whose write fails because the client closed ends before the hold limit", "a script nobody finishes and a script nobody dials each end at the hold limit" | `AwaitClose` made to return at once; "a connection awaiting its close stays open until the client closes, then the script ends" went red (`expected Ok (Bytes "", Errored) but got Ok (Bytes "", Closed)`). The other rows: none run. |
| The peer closes every connection it accepts, whichever way its script ends. The row counts the entries of the process's descriptor table and is skipped, with its reason printed, where they cannot be listed. | `httpc/testkit/peer_test.mdk`, "scripts that end in every way leave no descriptor open" | The close of an accepted connection removed; the row went red with descriptors leaked on every round, and the rows that read to the end of the stream went red too (`Errored`, not `Closed`). With two rounds in place of ten the row went red with `expected 12 but got 22`. |
| Two peers each record what their scripts read and report a connection no script accepted; a wait is on time when it took its bound or up to the slack more and not otherwise; a timed call gives its value and the milliseconds it took. | `httpc/testkit/peer_test.mdk`, "two peers each record what their scripts read, and report a connection no script accepted", "a wait is on time when it took its bound or up to the slack more, and not otherwise", "a timed call gives its value and the milliseconds a pause in it took" | none run |
| A complete response is delivered at once: reading stops at the first complete response and does not wait for the peer's close. | `httpc/shell/exchange_test.mdk`, "a complete response is delivered without waiting for the peer's close" | After `Done`, the read loop made to read on until the close; the test went red (`expected Ok (200, Some "hi") but got Err "BudgetSpent SilenceBudget"`). |
| A response with no length is read to the peer's close, a body cut short by the close is `ResponseMalformed`, and a peer that closes without a byte gives `NoResponse`. | `httpc/shell/exchange_test.mdk`, "a response with no length is read to the peer's close", "a body cut short by the peer's close is malformed", "a peer that closes without a byte gives no response" | none run |
| A peer that reads the request and sends nothing spends the silence budget, after at least its length and no later than the slack past it. | `httpc/shell/exchange_test.mdk`, "a peer that reads the request and sends nothing spends the silence budget" | The classification inverted, so that the deadline was named where the silence bound set the wait; the test went red (`expected Err "BudgetSpent SilenceBudget" but got Err "BudgetSpent Deadline"`). |
| The deadline caps each wait: a body that drips without end spends the deadline and not the silence budget, and so does a body that stops less than one silence budget before the deadline. | `httpc/shell/exchange_test.mdk`, "a body that drips without end spends the deadline, not the silence budget", "a body that stops less than one silence budget before the deadline spends the deadline" | The silence wait left uncapped, so that every read waited its whole silence budget and the deadline was checked between reads. The second test went red (`expected Err "BudgetSpent Deadline" but got Err "BudgetSpent SilenceBudget"`). The first stayed green under that change, and a probe of 20 runs under it ended at 1003 to 1008 ms, inside its window, because a drip never lets a wait reach the deadline: it holds the deadline and not the cap. |
| A dial to a listener whose accept queue is full spends the connect budget, and a dial to a closed port is `ConnectFailed` before any budget. | `httpc/shell/exchange_test.mdk`, "a dial to a listener whose accept queue is full spends the connect budget", "a dial to a closed port fails before any budget" | none run |
| Bytes after a complete response are discarded, and the call is delivered. | `httpc/shell/exchange_test.mdk`, "bytes after a complete response are discarded" | Excess bytes turned into `ResponseMalformed`; the test went red (`expected Ok (200, Some "hi") but got Err "ResponseMalformed"`). |
| A body past the wire ceiling fails the call as `CeilingExceeded WireCeiling`, and the peer's next write fails. | `httpc/shell/exchange_test.mdk`, "a body past the wire ceiling fails the call, and the peer's next write fails" | none run |
| Calls that fail by a refused dial, by silence, by the peer's close and by the wire ceiling leave no descriptor open. | `httpc/shell/exchange_test.mdk`, "calls that fail in every way leave no descriptor open" | The close removed from the path where the peer closed with nothing written; the row went red with every call of that kind leaving a descriptor open. The close in `closing` removed, with two rounds in place of fifty: the row went red (`expected 14 but got 20`). The other paths: none run. |
| Each wait is bounded by its own budget and by no other: with a client whose silence budget is longer than its connect budget by twice the slack, a dial to a full accept queue spends the connect budget, and a peer that sends nothing spends the silence budget. A budget equal to what is left of the deadline is spent as the budget, and one longer as the deadline. | `httpc/shell/exchange_test.mdk`, "a dial to a full accept queue spends the connect budget, not the longer silence budget", "a peer that sends nothing spends the silence budget, not the shorter connect budget", "a budget equal to what is left of the deadline is spent as the budget, and one longer as the deadline" | `connectBound` made to use the silence budget; the first went red (`member 3 of 3: member 2 of 2: expected 1306 <= 800`). `silenceBound` made to use the connect budget; the second went red (`member 3 of 3: member 1 of 2: expected 301 >= 1300`). `bounded`'s `<=` made `<`; the third went red (`member 1 of 2: expected (Duration 300, ConnectBudget) but got (Duration 300, Deadline)`). |
| A redirect on the pinned origin is followed on a new connection, and the second request carries the redirect's target. | `httpc/shell/client_async_test.mdk`, "a redirect on the pinned origin is followed on a new connection" | none run |
| A pinned call delivers a redirect to another port of its host and does not follow it: the second listener accepts nothing. | `httpc/shell/client_async_test.mdk`, "a redirect to another port of the pinned host is delivered, not followed" | The pinned re-check removed from the loop and `decide`'s pinned arm stubbed to follow a cross-origin URL (`if True then`); the test went red (`expected Ok (302, Some "") but got Err "BudgetSpent SilenceBudget"`: the call followed to a listener that never answered). |
| An unpinned redirect to another origin is followed as a `Get` with no body, no `authorization` and no `content-type`. | `httpc/shell/client_async_test.mdk`, "a redirect to another origin is followed as a GET with no credentials and no body" | Credentials kept across origins (`crossOrigin` made to return its argument unchanged); the test went red (`member 5 of 6: expected [False] but got [True]`). |
| A redirect that never ends is refused after the hop limit as `RedirectRefused TooManyHops`, and the peers see exactly `maxHops + 1` requests. | `httpc/shell/client_async_test.mdk`, "a redirect that never ends is refused after the hop limit" | The hop counter not advanced; the test went red (`expected Err "RedirectRefused TooManyHops" but got Err "BudgetSpent SilenceBudget"`: with no refusal the call dialled past the scripted listeners). |
| One deadline spans the hops of a call: no hop restarts it. | `httpc/shell/client_async_test.mdk`, "one deadline spans the hops of a call" | The deadline restarted on each hop; the test went red (`expected Err "BudgetSpent Deadline" but got Err "BudgetSpent SilenceBudget"`). |
| An `https` URL given to an unpinned call is refused before anything is dialled, and so is an unpinned redirect to one. | `httpc/shell/client_async_test.mdk`, "an https URL is refused before anything is dialled", "a redirect to an https URL is refused and not dialled" | none run |
| A pinned target that is not origin-form is refused before anything is dialled. | `httpc/shell/client_async_test.mdk`, "a target that is not origin-form is refused before anything is dialled" | none run |
| A pinned blocking call to a listener that never accepts spends the silence budget, and a blocking call to a port nobody listens on is `ConnectFailed`, pinned or not. | `httpc/shell/client_test.mdk`, "a pinned call to a listener that never accepts spends the silence budget", "a pinned call to a port nobody listens on fails to connect at once", "an unpinned call to a port nobody listens on fails to connect" | none run |
| A chunked response with a trailer is delivered with its body decoded, and a response written a byte at a time is delivered as sent. | `httpc/test/loopback_test.mdk`, "a chunked response with a trailer is delivered with its body decoded", "a response written a byte at a time with a pause between is delivered as sent" | none run |
| A body that stops short of its length, and a listener that never accepts, are each cut by the silence budget. | `httpc/test/loopback_test.mdk`, "a body that stops short of its length is cut by the silence budget", "a listener that never accepts is cut by the silence budget" | none run |
| Interim responses up to `maxInterimResponses` are skipped by a call, and one more is `CeilingExceeded InterimCeiling`. | `httpc/test/loopback_test.mdk`, "interim responses up to the limit are skipped and one more is refused" | `maxInterimResponses` changed from 5 to 6 in `httpc/lib/engine.mdk`; the row went red (`expected [Ok (200, Some "hi"), Err "CeilingExceeded InterimCeiling"] but got [Ok (200, Some "hi"), Ok (200, Some "hi")]`), and changed to 4 it went red with both calls `InterimCeiling`. The row uses the literal counts of the claim, since a count computed from the constant stayed green under the change. |
| A declared body past the parser's ceiling is `CeilingExceeded ParserCeiling` before the deadline, and a head that never reaches its blank line is the same refusal at the parser's ceiling. | `httpc/test/loopback_test.mdk`, "a declared body past the parser's ceiling is refused before the deadline", "a head that never reaches its blank line is refused at the parser's ceiling" | none run |
| A write that fills the kernel's buffers is cut by the deadline, and a body of a megabyte is received by the peer byte for byte. | `httpc/test/loopback_test.mdk`, "a write that fills the kernel's buffers is cut by the deadline", "a body of a megabyte is received by the peer byte for byte" | none run |
| The blocking `get` is answered by a peer in another process, and follows a redirect on the pinned origin to a second answer. The child ends of its own accord and is disposed of. | `httpc/test/loopback_test.mdk`, "a blocking call is answered by a peer in another process" | The blocking `get` replaced by a constant `Err NoResponse`; the test went red (`expected Ok (200, Some "hi") but got Err "NoResponse"`). The port line read before the child prints it; the test went red at once, inside its own wait (`the child printed no port in time`). |
| A child that prints no port is reported within the wait, killed and disposed of. | `httpc/test/loopback_test.mdk`, "a child that prints no port is reported within the wait" | none run |
| A host name dials only the first address it resolves to (L12): with a listener on each address of `localhost` in turn, one is reached and the other gives `ConnectFailed`, whichever order the resolver gives. The row's client has a deadline four slacks past its silence budget, so the outcome is the silence budget on any box that reaches the peer within that time. The row is skipped, with its reason printed, where `localhost` does not resolve, has one address, or has an address nothing can listen on. That a black-holed first address spends the connect budget is not held. | `httpc/test/loopback_test.mdk`, "a host name dials only the first address it resolves to, so a peer on another of its addresses is not reached" | The same address listened on both times (`[first, first]`); the test went red (`expected Ok ["BudgetSpent SilenceBudget", "ConnectFailed"] but got Ok ["ConnectFailed", "ConnectFailed"]`). The deadline of the row's client made 100 ms; the test went red (`got Ok ["BudgetSpent Deadline", "ConnectFailed"]`), and made 10 s it stayed green. A deadline equal to the silence budget stayed green on this box. The skip on a listener that cannot be opened was seen by making the listen fail and the skip arm a failure: the row printed its reason (`no listener can be opened on 127.0.0.1: Name or service not known`). |
| Each program listed under "What the type guarantees, and what it does not" is refused by the compiler with its stated diagnostic at its line, and its twin, which differs by one line, is accepted. | `httpc/test/refused_test.mdk`, "a blocking call pinned to one host cannot dial a literal other host", "a blocking call pinned to one host cannot dial a host computed at run time", "a blocking call pinned to one host cannot take a URL of any host", "an async call pinned to one host cannot dial a literal other host", "an async call pinned to one host cannot take a URL of any host", "an origin cannot be built from outside its module", "the constructor of an origin cannot be imported", "an origin of any host cannot be returned as an origin of one host", "an origin of one host cannot be returned as an origin of another" | One twin made identical to its fixture (the replacement of the host literal equal to the original); the first row went red (`member 1 of 2: member 2 of 2: the twin was refused`). The diagnostic match made to never succeed turned the fixture half of every row red, with the twin halves green. |
| `medaka manifest` of the pinned example's function is the checked-in `httpc/capabilities/pinned.toml`, and of the fetch example is `httpc/capabilities/fetch.toml`. | `httpc/test/refused_test.mdk`, "the pinned example's manifest is the checked-in one", "the fetch example's manifest is the checked-in one" | The pinned example's host changed from `example.com` to `example.org`; the first row went red (`line 3: expected "Net = \"example.com\"" but got "Net = \"example.org\""`). The fetch row: none run. Each row compares the rows an example declares in its signatures, so a change to a body that keeps its signatures is not seen: the arm `Ok u => getUrl defaultClient u` of `httpc/examples/fetch.mdk` replaced by `Ok u => Err (RequestRefused "off")` left both rows green. |
| No module of `httpc/shell` imports a test kit or names a label other than `Clock` and `Net` in a binding's row; a `lib` module that imports a `shell` module, a `shell` module that imports a test kit or `url.testkit`, and a `shell` binding with a `<Stdout>` row are each exactly one finding, and a `shell` binding with `<Clock, Net "x">` and one with an open async row are none. | `httpc/test/boundary_test.mdk`, "real tree: every shell module is scanned and none imports a test kit or names a label beyond Clock and Net", "controls: the shell fence names an import of a shell module from lib, a test kit in shell and a label beyond Clock and Net, and lets Clock and Net through" | The shell row filter made to accept every label (`foreignLabel line = False`); the controls test went red (a shell binding with a `<Stdout>` row gave no finding where one was expected). The scan made to skip its first module (`traverse scanModule (drop 1 paths)`); the real-tree shell test went red (`member 1 of 4: expected 3 but got 2`, the 3 being the listing's count). |
| A `<`, `>`, `,` or bar inside a quoted index, an escaped quote included, does not hide a label beyond `Clock` and `Net` from the shell fence: each of four such bindings with a `<Stdout>` row is exactly one finding. | `httpc/test/boundary_test.mdk`, "controls: a quoted index does not hide a label beyond Clock and Net from the shell fence" | The text of each string literal left in the line before the split (`(unquoted line)` made `line`); the member whose index holds a bar went red (`expected [...names a label other than Clock or Net in say ...] but got []`). The escape rule turned off (`q.inLiteral && c == '\\'` made `False`); the member whose index holds an escaped quote and a bar went red. |
| A joined authority does not hide a label beyond `Clock` and `Net` from the shell fence: `medaka check` prints a join as `(h \| k)` in a qualifier, outside any row, and writes a row one atom per operand, so no bar of a join sits inside a row. The binding `say : (h : String) -> (k : String) -> String @(h \| k) -> <Net h, Net k, Stdout> Unit` is exactly one finding. A row written with a join inside it, `<Net ("a.com/*" \| "b.com/*"), Stdout>`, does not parse. | `httpc/test/boundary_test.mdk`, "controls: a binding with a joined authority in its qualifier is exactly one finding on the shell fence" | The row read to its first comma (`before ","` added ahead of the bar cut in `groupLabels`); the test went red (`expected [...names a label other than Clock or Net in say ...] but got []`), with the quoted-index test. A scan that cuts at a bar, as before, is not red here, because the printer writes no bar into a row: this row cannot tell a bar-cutting scan from the current one, and holds the form as printed today. |

## Known holes

These are limits of the tests above, not promises. The engine's own limits,
L1 to L4, are under "Where it differs from the stdlib's parser, and its
limits", and the calls' limits, L5 to L12, under "Limits of the calls".

- **The boundary test reads top-level binding rows and import lines only.** A
  row written in a `data` field is not seen, and neither is an impl method,
  whose row is written in the interface's own module. Neither occurs in
  `httpc/lib` today, and the test says so in its header. The scan of
  `httpc/shell` reads the same lines and checks labels only: that a `Net "h"`
  row names the right host is the compiler's refusal, held by
  `httpc/test/refused_test.mdk`.
- **`exit` has no effect row.** A `lib` binding that calls `exit` passes the
  boundary test. The row belongs on the extern in `stdlib/runtime.mdk`,
  outside this package.
- **A re-export of a host function is a finding only when the module is
  outside `lib` and `url.lib`.** `export import` adds no binding, so no row
  shows. A re-export of a host function from one of those two prefixes passes.
- **A binding whose host effect carries no row passes.** Reading the build
  fingerprint is one: the extern has no row, so `medaka check` prints none.
- **The engine's excess count is exercised on the whole-feed split only.**
  `feedAll` adds the pieces after a response's end to its excess, because a
  `Done` carries no engine to feed on. In the 1-byte and 7-byte splits of the
  excess rows of `httpc/test/hostile_peer_test.mdk` the count therefore comes from the
  test helper, and only the whole-feed member holds the engine's own count.
- **Two hostile-peer tests overflow the interpreter's call stack.** "101
  fields, and a header section past 65,536 bytes, are ParserCeiling" and
  "head limit: a head of 73,730 bytes is read, and one byte more is
  ParserCeiling" die under the interpreter in the stdlib's per-byte scan
  (`E-STACK-OVERFLOW`, evaluator call depth exceeded). The file is held
  natively.
- **A close after only interim responses is `NoResponse`.** The peer sent
  bytes, and the engine reports none. No test holds this either way.
- **The boundary test and the ledger-style checks are copies** of those in
  the `xcrypto` project, and are replaced by `xcrypto/testkit` when it is
  importable.
- **The copy of the serializer is held by no test against its original.**
  See "The copy".
- **L2 and L4 are limits of the engine, held by tests that pin their
  current behaviour.** The cost test for the chunk count bounds a quadratic
  and does not hold it linear, and the refusal of a bodiless status with a
  framing field is a stand-in for the stdlib's framing.
- **Most tests have no recorded control.** The ledger says which. A test
  with no control is a claim that the code agrees with the test today, not
  that the test would notice if it stopped.
- **The engine's cost is not timed.** The cost tests assert allocation, and a
  slow engine that allocates little would pass them. The call's deadline is
  what bounds the time.
- **Three claims about a hop were observed by hand on 2026-11-30 and are held
  by no committed test.**
  - The call never shuts down its write side: a peer that read the request
    head and waited 0.4 s saw no end of stream.
  - The body of a `3xx` response is read whole, within the ceilings, and
    dropped: a redirect whose response carried a body was followed, and the
    final response held none of it.
  - `ConnectFailed` and `TransportFailed` carry the stdlib's text: a refused
    dial gave `ConnectFailed "Connection refused"`, and a reset during an
    upload gave `TransportFailed "Connection reset by peer"`.
- **A pinned call delivers an `https` redirect through the loop** is neither
  held nor observed. Only `decide` is held: "a target on another origin is
  delivered when pinned; unpinned it is followed without credentials", in its
  `https` row of `httpc/lib/redirect_test.mdk`.
- **The memory a call holds is bounded, scales with the ceiling and is a
  constant factor above it.** Peak resident size was measured by hand on
  2026-11-30 and is held by no committed test. The base is 3.3 to 3.4 MB for
  a `204`. At the default wire ceiling an endless body peaked at 20.3 MB,
  endless one-byte chunks at 29.9 MB, an endless head at 3.7 to 4.0 MB, an
  interim flood at 4.1 MB, and a delivered 5 MiB body at 45 MB (the probe also
  decodes and prints it). At a 1 MiB ceiling the endless body peaked at 7.7 MB
  and the one-byte chunks at 13.8 MB. That is within the base plus about four
  times the default ceiling for a refused response, and within the base plus
  about ten times a small ceiling for chunked framing.
- **A one-byte chunk drip costs CPU, and the deadline still fires on time.**
  Observed by hand on 2026-11-30 at deadlines of 3 s and 6 s, not at the
  default deadline, held by no committed test: a peer sending one-byte chunks, each in its own segment every
  0.1 to 0.5 ms, held the client at 3.4 CPU-seconds in 3 s of wall time and
  8.1 to 9.6 CPU-seconds in 6 s, more than one core, and the call ended at its
  deadline (3000 to 6005 ms).
- **The chunk-count ceiling is held by no test.** Observed by hand on
  2026-11-30: 200 000 one-byte chunks gave `CeilingExceeded ParserCeiling`
  with the stdlib's "chunk count exceeds 65536 resource limit", where curl and
  Node deliver the response; an endless chunk stream ended as `WireCeiling`.
- **No test here produces a reset or a failed write.** The in-tree peer cannot
  reset a connection, so the rule that a read error is `TransportFailed` and
  not the end of a response with no length, and the rule that a failed write
  is `TransportFailed`, are held by no test.
- **No test holds a malformed head that the peer then holds open.** The rows
  of L1 hold the engine's `NeedMore`, and the short-body row of
  `httpc/test/loopback_test.mdk` shows the silence budget cutting a response
  that stops, but no row joins the two.
- **Three defensive checks are held by no test and may be unreachable.** The
  serializer's refusal arm in `exchange` (the URL parser refuses every target
  that was tried first), the port comparison in `hopUrl`, and the pinned
  loop's re-check of each redirect (`decide`'s pinned arm already delivers).
  Replacing each by a constant or a panic left every test green.
- **A timed row can fail on a slow box.** Most assert that a call took at
  least its budget and at most `budgetSlack` more, with the times derived from
  `testClient`; the rest assert an upper bound only. The descriptor rows read the process's descriptor table and
  are skipped, with the reason printed, where it cannot be listed.

## Status

None of these tests is enrolled in a CI gate. `httpc/` has a manifest, so it
is a project, and a project needs a floor gate under `httpc/test/` and a row
in the gate registry. Neither exists yet.
