# An HTTP client in pure Medaka

**Status:** DESIGN (2026-11-17). Nothing built. No tracking issue yet: the
GitHub organisation is flagged, so issues are drafted as files and filed when
it is restored.

## 1. What this is

An HTTP/1.1 client and the URL type it stands on, written in Medaka, shipped
as two packages beside `pds/`, `sqlite/`, `gzip/` and `parsec/`. Every
ecosystem this language is compared with keeps both outside its standard
library and treats them as part of the language all the same: Rust has `url`
and `reqwest`, Haskell `network-uri` and `http-client`, OCaml `uri` and
`cohttp`, Python `requests` beside a standard library that already has a
client.

`stdlib/http.mdk` is the server's half: it frames and parses messages and
opens no connection. The request serializer exists as
`pds/lib/httpclient.mdk`, private to the PDS. Nothing in the tree has a URL
type.

Two things are settled with Val and not reopened here.

- **Outside the stdlib** (2026-11-17). Package to stdlib is a file move; the
  reverse is a breaking change.
- **One long-running branch while the flag stands** (2026-11-17). Everything
  here lives on `feat/http-client` and nothing merges to `main` until CI is
  back (§ 7).

The rest of the design follows the TLS client's (its design document is on
the `feat/tls-client` branch, and is "the TLS design" below), which names an
HTTPS client as its first consumer: pure Medaka, no `<FFI>`, no new extern,
no change to the compiler or the stdlib, and the effect system carries every
guarantee it can.

### Out of scope

HTTP/2 and HTTP/3. A server, a router, a web framework. Streaming request or
response bodies (§ 5.5 gives the reason, which is a stdlib reason). `HEAD`
and `CONNECT`. A cookie jar. Proxies, including the `HTTP_PROXY` family of
environment variables. Retries. A cache. Authentication schemes beyond a
header the caller sets. Multipart bodies. A WebSocket client.
Internationalised domain names: a host must already be ASCII.

## 2. Guarantees, and what carries each one

| # | Guarantee | Carried by | Checked by |
|---|---|---|---|
| H1 | A call pinned to an origin reaches only that host | `Net h` on every function that takes an `Origin h`; `Origin` is abstract and its constructor checks the host against the index | the typechecker |
| H2 | A program that can reach any host says so | every function that takes a `Url` performs `Net` bare | the typechecker, read back by `medaka manifest` |
| H3 | A pinned call never follows a redirect off its origin | H1: the next hop's host is runtime data, so dialling it is `Net` bare, which the pinned row does not admit | the typechecker; the pure redirect decision has its own tests |
| H4 | URL parsing, request serialization, response decoding and the redirect decision perform no host effect | the pure layer of each package | the typechecker, read back by a boundary test (§ 6) |
| H5 | A URL this parser accepts reads the same under the WHATWG URL Standard | a strict grammar that refuses what the two standards read differently (§ 4.2) | the WHATWG corpus, by rule (§ 4.5) |
| H6 | A caller cannot supply a framing field or put a line break in a header | the serializer owns `Host`, `Content-Length` and `Transfer-Encoding`; a `Request` is built only by checked constructors | type abstraction and tests |
| H7 | The memory one response can hold is bounded | a wire ceiling in the engine, the decoded ceilings of `stdlib/http.mdk`, a bound on interim responses | a scripted peer |
| H8 | Every wait is bounded | a connect budget, a silence budget and a whole-call deadline; `Clock` in the row | a stalled loopback peer |
| H9 | A credential set on a request does not cross origins on a redirect | the pure redirect decision drops `authorization`, `cookie` and `proxy-authorization` when the origin changes | tests |
| H10 | A pinned name resolves to an address the caller expects | not provided | nothing |

H1 to H4 are effect guarantees. H5 is a differential claim against a public
corpus. H10 is a limitation, and it is the one `pds/README.md` already states:
`Net` knows names, not addresses and not ports. A program pinned to
`api.example.com` reaches whatever that name resolves to today.

### 2.1 The host is in the type

This sketch is checked. The `url` package and the engine are each stood in
for by a few lines.

```medaka
import bytes as B
import bytes.{Bytes, encodeUtf8}
import net as N
import net.{Connection}

-- Stands in for the `url` package: plain data, no authority.
data Url = Url { host : String, port : Int, target : String }

-- Where a request goes. Abstract, so only this module builds one, and the
-- constructor checks the host against the index.
export data Origin (h : Authority Net) = Origin (String @h) Int

http : (host : String) -> Origin host
http host = Origin host 80

-- A destination chosen at run time.
data AnyOrigin = AnyOrigin (h : Authority Net) (Origin h)

originOf : Url -> AnyOrigin
originOf url = AnyOrigin (Origin url.host url.port)

-- Stands in for the pure engine and the driver's read loop.
exchange : Connection h -> Bytes -> <Net h> Result String Int
exchange conn bytes = match N.sendAll conn bytes
  Err e => Err e
  Ok () => map B.length (N.recvAll conn)

-- The pinned call: an origin and an origin-form target.
get : Origin h -> String -> <Net h> Result String Int
get (Origin host port) target = match N.connect host port
  Err e => Err e
  Ok conn => exchange conn (encodeUtf8 "GET \{target} HTTP/1.1\r\n\r\n")

-- The unpinned call: the origin comes out of a URL, so the row is the top.
getUrl : Url -> <Net> Result String Int
getUrl url = match originOf url
  AnyOrigin origin => get origin url.target

api : Origin "api.example.com"
api = http "api.example.com"

models : Unit -> <Net "api.example.com"> Result String Int
models u = get api "/v1/models"

main = println (isOk (models ()))
```

`medaka manifest --fn models` prints what a host or a reviewer reads:

```text
[package.capabilities]
Net = "api.example.com"
```

A caller bounded to one host cannot reach another by a second literal, by a
host computed at run time (which is what a redirect's `Location` is), or
through a URL. Nor can an origin be built whose index names one host while
its field holds another:

```text
error: performs <Net "evil.example.net"> where only <Net "api.example.com"> is allowed
error: performs <Net> where only <Net "api.example.com"> is allowed
error: performs <Net> where only <Net "api.example.com"> is allowed
error: `forged` reaches the whole domain where its declared bound admits only "api.example.com"; stay within the bound, or widen it
```

So there are two ways to call, and the type says which one a program used.
A program that talks to one service names the service once, as an `Origin`,
and every request against it is a path. A program that follows URLs it was
handed, a crawler or a package fetcher, takes a `Url` and shows `Net` with no
host in its manifest. Neither form needs a switch.

A pinned target is origin-form: it starts with `/`. It is not resolved as a
reference, so no string a caller passes as a target can change the host.

### 2.2 Redirects

A redirect is where a client is told, by the peer, to go somewhere else. The
two forms treat it differently, and H3 is why.

- A pinned call follows a redirect whose target is the same origin (scheme,
  host and port). Any other `3xx` is returned to the caller as the response
  it is, with its `Location` header. The caller who wants to follow it holds
  the decision and the wider row.
- An unpinned call follows up to 10 hops. It refuses a hop from `https` to
  `http`. When a hop changes origin it drops the request's `authorization`,
  `cookie` and `proxy-authorization` fields.

Both rewrite the method the way browsers and every mainstream client do: a
`303` becomes a `GET` with no body, a `301` or `302` answering a `POST` does
the same, and `307` and `308` repeat the request as it was.

The decision is one pure function from the hop's URL, the request and the
response to an answer: deliver the response, follow with this URL and this
request, or refuse. The drivers only act on it.

## 3. Packages

Two sibling projects, each with its own manifest.

| Project | Holds | Depends on |
|---|---|---|
| `url/` | the URL type: parsing, serialization, reference resolution, normalization, percent-coding, query pairs | stdlib |
| `httpc/` | requests and responses, the exchange engine, the redirect decision, the drivers | `url`, later `gzip` and `tls` |

`url` is useful alone, which is why it is its own project: the PDS, a router
and a link checker all want a URL and no socket. The client is not called
`http`, because `findModuleFile` (`compiler/driver/loader.mdk`) consults
declared dependency names first, so a dependency of that name would capture
the stdlib's `http`. `httpc` is the name of Erlang's client.

Each package keeps the `pds/` split. `lib/` is pure. `shell/` holds the few
functions that touch the host; `url` has none and so has no `shell/`.
`testkit/` holds what tests share, and nothing in `lib/` or `shell/` may
import it.

## 4. The `url` package

### 4.1 The syntax is RFC 3986

The grammar is RFC 3986 § 3 and its ABNF in Appendix A: scheme, authority
(userinfo, host, port), path, query, fragment. A `Url` is always absolute: it
has a scheme. A relative reference is not a value of its own; it exists only
as the argument of `join`, which resolves it against a base by the algorithm
of § 5.2. This is the shape of Rust's `url`.

Parsing preserves what was written. Two things are folded, because RFC 3986
§ 6.2.2.1 makes them case-insensitive: the scheme is lowercased, and so is the
host of a network scheme (another scheme's host is kept as written, as the
WHATWG opaque host is). Everything else in `toString (parse s)` is `s`, byte
for byte. A path that is signed, or that a server compares literally, goes onto
the wire as the caller wrote it. `normalize` is the explicit step: it applies
§ 6.2.2 (uppercase the hex digits of an escape, decode an escaped unreserved
character, remove dot segments) and § 6.2.3 (drop a default port and an empty
one, give an empty path its `/`). It also does four things the RFC does not
license, to agree with the WHATWG serialization wherever this parser accepts: a
port is written as its integer (`:0080` is `:80`); a path with no authority that
would begin with `//` is written `/.` first; the query of a network scheme
writes `'` as `%27`; and the userinfo of a network scheme writes `;`, `=` and
every `:` after the first as an escape. `join` cleans the dot segments of the
base path before it merges, as a browser does, so `join` and `normalize`
never disagree about a dot.

### 4.2 Strict, and never a repair

Two standards describe URLs. RFC 3986 is a grammar. The WHATWG URL Standard is
an algorithm that accepts what browsers must accept and repairs it: it trims
spaces, deletes tabs and newlines, turns `\` into `/`, supplies missing
slashes, reads `0x7f.1` as an address. A URL that two components of one system
read differently is a known route to request forgery, because the check and
the fetch disagree about the host.

This parser refuses instead of repairing. For all schemes:

- G1. Every byte is in `0x21` to `0x7E`. Nothing is trimmed or deleted.
- G2. Each component holds the characters the RFC's grammar gives it and no
  others. `\` is not a separator.
- G3. `%` is followed by two hex digits.
- U1. The schemes `ftp` and `file` are refused: WHATWG gives them semantics
  (authority repair, a default port, drive letters, `localhost`) that this
  package implements neither of, and a loud refusal beats a guess.
- U2. An empty userinfo and an empty password (`http://@h/`, `http://u:@h/`)
  are refused: the grammar allows them, WHATWG drops them, and no RFC rule
  licenses removing the delimiter.
- A port is at most 65535 for every scheme, and its leading zeros are read as
  a value.

For the four network schemes (`http`, `https`, `ws`, `wss`):

- N1. There is an authority and its host is not empty.
- N2. The host is an IPv6 address in brackets, a dotted-decimal IPv4 address
  of four octets, or a DNS name: labels of ASCII letters, digits, hyphen and
  underscore, at most 63 bytes each and 253 in all. A DNS name holds no
  percent-escape and no empty label, so a trailing dot is refused.
- N3. A DNS name whose last label is a number, in decimal or in `0x` hex, is
  refused. The WHATWG algorithm and `inet_aton` both read such a name as an
  address.
- N4. The port is at most 65535 (as stated above, for every scheme).

An IPv6 literal has no zone identifier, and the `IPvFuture` form is refused.
A non-ASCII host is refused, so a caller with an internationalised name
passes its A-label (`xn--…`). Userinfo is parsed, since the grammar has it;
`httpc` refuses a URL that carries any (RFC 9110 § 4.2.4 deprecates it).

For every other scheme except `ftp` and `file` the host is the RFC's `reg-name`
and is kept as written.

### 4.3 Interface

```medaka-nocheck: signatures of the planned modules; nothing here is implemented
-- url/lib/url.mdk
export data Url                       -- deriving (Eq, Debug); Display is toString
export data Host
public export data HostKind = DnsName | Ipv4Literal | Ipv6Literal | RegisteredName
public export data Component =
  | SchemePart | UserinfoPart | HostPart | PortPart | PathPart | QueryPart | FragmentPart
public export data UrlError = UrlError Component Int String   -- where, byte offset, why

parse : String -> Result UrlError Url
toString : Url -> String
join : Url -> String -> Result UrlError Url
normalize : Url -> Url

scheme : Url -> String
userinfo : Url -> Option String
host : Url -> Option Host
port : Url -> Option Int
effectivePort : Url -> Option Int     -- the written port, or the scheme's default
path : Url -> String
query : Url -> Option String
fragment : Url -> Option String
withQuery : Option String -> Url -> Result UrlError Url
hostKind : Host -> HostKind
hostText : Host -> String             -- the form to dial: an IPv6 address without brackets

-- url/lib/percent.mdk
encodeComponent : String -> String    -- every byte outside `unreserved`, as UTF-8
decodeComponent : String -> Result UrlError String
decodeBytes : String -> Result UrlError Bytes

-- url/lib/query.mdk
pairs : Url -> Result UrlError (List (String, String))
encodePairs : List (String, String) -> String
withPairs : List (String, String) -> Url -> Url
```

`Url` and `Host` are abstract, so a value of either is one the parser
admitted. Accessors return components as written, still escaped. A test
matches an error on its component and offset, never on its text.

`pairs` reads a query as `application/x-www-form-urlencoded`: split on `&`,
then on the first `=`, `+` is a space, escapes are decoded. `stdlib/http.mdk`
has a decoder of the same format that is private to its request path
(`parseTargetQuery`). The two are not merged here, since the stdlib does not
change; if `url` ever moves into the stdlib, that decoder moves onto it.

### 4.4 What `url` does not do

It does not resolve names, classify an address as private or public, know
about `file` paths or drive letters, parse the body of a `data:` URL, or
convert an internationalised name. It has no mutable builder. It knows the
default port of the four network schemes and of nothing else.

### 4.5 The answer key

Two public sources, vendored as files with a provenance row each. No expected
value is typed by hand.

| What | Source |
|---|---|
| reference resolution | the 42 examples of RFC 3986 § 5.4, read out of the RFC's own text by the test: 41 resolve to their targets, and `http:g` is refused by N1 |
| the top-level split | the regular expression of RFC 3986 Appendix B, run through `stdlib/regex.mdk` over every input the parser accepts |
| accept, reject and component values | `urltestdata.json` from `web-platform-tests/wpt`: 904 cases, 270 of them expected failures |

The WHATWG corpus is the answer key of a different standard, so it is used by
rule, not row by row. Each case lands in exactly one class.

| Class | WHATWG | This parser | Allowed |
|---|---|---|---|
| A | fails | refuses | always |
| B | parses | accepts, and scheme, host, port and the whole URL agree under `normalize` | always |
| S | parses | refuses | only under a numbered strictness rule that is a predicate on the input text |
| L | fails | accepts | never for a network scheme; elsewhere only under a numbered rule |
| D | parses | accepts, and a compared value differs | never |

D empty is guarantee H5. The S and L rules are written as predicates in the
test, so a row is strict because of what its input contains, not because the
parser happened to refuse it. The test prints the count of each class and
rule, and a case no rule claims is a failure. The rules of § 4.2 are the
starting set; a rule the corpus forces beyond them is recorded and reviewed.
Phase 0 as built (`url/README.md` has the counts): all 904 cases are classified
with D empty; the rules added beyond § 4.2 are U1 and U2 (refusals), a
reference whose first segment holds a colon (R1), an empty-host authority with a
userinfo or port (L1) and a relative reference against an opaque base (L4).
A reviewer found, by differential against Node, that agreement on the corpus
is not agreement everywhere: `join` against a base with dot segments, and the
userinfo encode set, were class D beyond the corpus and are fixed in § 4.1.

## 5. The `httpc` package

### 5.1 Layers

The pure layer is a codec, an engine and a decision.

- The **codec** serializes a request. It is `pds/lib/httpclient.mdk`, which
  imports only stdlib modules, moved here. Responses are parsed by
  `stdlib/http.mdk`, which stays the one owner of response framing.
- The **engine** is a state machine that owns no socket, in the manner of
  Python's `h11` and of the TLS engine. It is given the bytes that arrived
  and says whether it needs more, has a response, or has failed. It skips
  interim `1xx` responses up to a bound, holds the wire ceiling, and decides
  when a response that declared no length has ended.
- The **redirect decision** of § 2.2.

Two entry points feed the engine, one blocking and one over `Async`. As built
(phase 2) the blocking one is `runAsync` of the async one, and both dial with
`stdlib/net_async.mdk`, because the connect budget needs `connectWithin` and
`stdlib/net.mdk`'s `connect` has no bound (D21). They share every line of
protocol logic. The transport under a driver is to be one closed sum, a plain
connection today and a TLS session as a second arm when `tls/` provides
`Session h`; phase 2 has the plain connection only, with no sum yet.

### 5.2 Interface

A sketch at the depth a later phase's contract will fix.

```medaka-nocheck: signatures of the planned modules; nothing here is implemented
-- pure
export data Request                    -- method, header fields, body
public export data Method = Get | Post | Put | Patch | Delete | Options
request : Method -> Request
withHeader : String -> String -> Request -> Result HttpError Request
withBody : String -> Bytes -> Request -> Result HttpError Request   -- media type, bytes

export data Response
status : Response -> Int
header : String -> Response -> Option Bytes
body : Response -> Bytes

-- shell
export data Origin (h : Authority Net)
http : (host : String) -> Origin host
https : (host : String) -> Origin host
originAt : Scheme -> (host : String) -> Int -> Origin host

export data Client                     -- limits, budgets, redirect policy, user agent
defaultClient : Client

send : Client -> Origin h -> String -> Request -> <Clock, Net h> Result HttpError Response
sendUrl : Client -> Url -> Request -> <Clock, Net> Result HttpError Response
get : Client -> Origin h -> String -> <Clock, Net h> Result HttpError Response
getUrl : Client -> Url -> <Clock, Net> Result HttpError Response
```

A `Request` says what to send and never where. The destination is always an
argument of the call, which is what puts it in the row. The async driver has
the same functions over `Async <Clock, Net h | e>`. With TLS the rows gain
`Rand`, and a `Client` is built from a `TrustStore`, so `Trust` appears where
the store is made and not on every call.

### 5.3 Errors and status

A response is `Ok` whatever its status. A `404` is an answer, as it is in
`reqwest`, Go and `fetch`. `HttpError` is one public sum type for the ways a
call can fail to produce a response: the request was refused before a byte
was sent, the connection could not be made, the transport failed, a budget
ran out (and which), the response was malformed, a ceiling was exceeded, a
redirect was refused. A test matches on the constructor.

### 5.4 Budgets

Three, as in `pds/shell/egress.mdk`, because any two leave a hole: a connect
budget, a silence budget that a response which keeps arriving restarts, and a
deadline for the whole call. A peer that sends nothing is closed by the
second, and one that sends a byte per interval only by the third.

### 5.5 What the stdlib parser decides

The client lives inside `stdlib/http.mdk`'s response parser, and three limits
come with it.

- A decoded body is at most 5 MiB (`maxHttpBodyBytes`), and a response is
  held whole in memory. A package tarball larger than that needs an
  incremental parser, which is stdlib work.
- A `HEAD` response declares a length and sends no body, and the parser has
  no way to be told. `Method` therefore has no `Head`.
- The ceilings are constants. A `Client` can lower what it accepts and cannot
  raise it.

Each is drafted as a follow-up for the stdlib, to be proposed when CI is back.
None blocks the phases below.

### 5.6 Compression

Later, and off until it lands: `accept-encoding: gzip` is sent only by a
client that decodes it. `inflate` in `gzip/lib/inflate.mdk` returns the whole
output with no bound, so a small response could expand without limit. The
phase that adds decoding first gives `gzip` a bounded inflate.

## 6. Testing

| What | Oracle |
|---|---|
| `url` | § 4.5 |
| request serialization | the cases that move with the codec from `pds/test/httpclient_test.mdk` |
| engine, hostile peer | a scripted peer in the test feeding bytes to the engine: a truncated response, an oversized one, a flood of interim responses, a body past its declared length, bytes after a complete response |
| redirect decision | a table of hop, request and response against the expected answer, covering each status, each method rewrite, the origin change and the downgrade |
| drivers | a loopback server built from `stdlib/http.mdk`, including one that stalls |
| effect guarantees | the boundary test, a checked-in manifest for a pinned example, and fixtures that must be refused with the diagnostics of § 2.1 |
| HTTPS | `openssl s_server` on loopback, as the TLS design does |

The pure layers run under the interpreter and native. `stdlib/net.mdk` is
native only, so the drivers are too. A request to a real site is a manual
probe and never a gate.

The boundary test for `url` is the strictest form: no top-level binding of
`url/lib` has a row in its checked type, read from `medaka check`. The
vendored answer key has a ledger in the format `xcrypto` uses for its
vectors, and a test that every file is the file its row names. When this
branch meets `feat/tls-client`, both packages take the general boundary
checker and the ledger check from `xcrypto/testkit`, and the local copies are
deleted.

## 7. Phases

| Phase | Work | Needs |
|---|---|---|
| 0 | the `url` project: the pinned answer key, parsing, resolution and normalization, percent-coding and query pairs, a README with its claims | |
| 1 | the `httpc` project and its pure layer: the codec moved from the PDS, requests and responses, the engine, the redirect decision | 0 |
| 2 | `Origin`, the two plaintext drivers, loopback tests, manifests and refused fixtures | 1 |
| 3 | gzip decoding over a bounded inflate | 1 |
| 4 | HTTPS: the TLS arm of the transport, a client built from a trust store | 2, and phase 5 of the TLS design |
| 5 | the PDS drops `pds/lib/httpclient.mdk` for the `httpc` codec | 1, and CI |
| 6 | connection reuse | 4 |

A project is created with its first module and its first test.

Phases 0 to 3 need nothing from the TLS branch. Phase 4 begins by merging
`feat/tls-client` into this branch, or by rebasing onto `main` if both have
landed.

The PDS keeps dialling loopback after phase 5. Its outbound calls go to a
reverse proxy on the same machine by design (`pds/shell/egress.mdk`), as
containment, and this document does not propose changing that.

### Phase 1 as built

`httpc/` holds the pure layer: `lib/error` (the whole `HttpError` sum, the
phase 2 constructors included), `lib/request` (checked constructors, `Destination`,
`encode` over a private copy of the PDS serializer), `lib/response`,
`lib/engine` (bytes in, `NeedMore`, `Done response excess` or `Failed`, a
persistent value) and `lib/redirect` (`decide`). `httpc/README.md` is the
current statement of what it refuses and what holds each claim. What phase 2
inherits:

- The engine reports bytes past a complete response (`Done _ n`); whether a
  driver treats them as an error is phase 2's decision, and it must be made
  before phase 5, since the PDS refuses such a response today.
- The engine takes its framing from `stdlib/http.mdk`, whose response scan
  cannot tell an incomplete head from a malformed one. A malformed head is
  therefore found at the close or at a ceiling, and each feed after the head
  costs the head plus the chunk heads (quadratic in the number of chunks).
  A stdlib response scan with the request side's verdicts removes both
  (`followups/` in the sprint directory drafts it).
- The same stdlib frames a 1xx, 204 or 304 response by its `content-length` or
  `transfer-encoding` field, against RFC 9112 section 6.3. The engine refuses
  such a head unless the stdlib itself frames it as the head alone, instead of
  delivering a response a conforming peer does not see.
- The request serializer is a copy of `pds/lib/httpclient.mdk` until phase 5;
  the PDS keeps its own copy until then, and phase 5 changes its wire bytes.
- `encode` writes `connection: close` and the pure layer has no budgets: both
  belong to phases 2 and 6.

### Phase 2 as built

`httpc/` gains `lib/origin` (`Origin h`, `http`, `httpAt`, `originOf`,
`hopUrl`), `lib/client` (`Client` and its three budgets and ceiling),
`shell/exchange` (one request and response on one new connection under the
budgets), `shell/client_async` and `shell/client` (`send`, `get`, `sendUrl`,
`getUrl`, and the redirect loop), `testkit/peer` (an in-process scripted
server and a child-process peer), the refused fixtures and the two checked-in
manifests. `httpc/README.md` is the current statement of what each guarantee
rests on, with its claims ledger and its Known holes. What phases 3 and 4
inherit:

- A pinned call's host is in its row (`Origin h`, `<Clock, Net h>`); an
  unpinned call names `Net` whole, and an `Origin *` stands for a host known
  only at run time (D21 does not add an existential). The type pins the host and
  not the port: the dial uses the origin's own port on every hop, and a redirect
  to another port is delivered and not followed.
- A host **name** is dialled one address at a time, the next when one
  refuses, within the connect budget. Phase 2 shipped with the runtime's
  non-blocking connect trying only the first address, so `localhost` on a
  server that listens on IPv4 only failed with `ConnectFailed`; the runtime
  fix that walks the list followed it. The walk is sequential, so a first address that never
  answers spends the connect budget. Name resolution is outside every budget,
  and `stdlib/net.mdk`'s `connect` has no bound: those two are stdlib limits,
  drafted as issue files in the sprint directory and not fixed, since phase 2
  may change nothing outside `httpc/`.
- Excess bytes after a complete response are discarded (phase 5 must keep or
  refuse that, since the PDS refuses them today); a send that fails is
  `TransportFailed` even when the server had answered; a blocking call made from
  async code holds the caller's scheduler.
- `https`, and an unpinned redirect to it, is refused; the transport sum of D18
  and the TLS arm are phase 4's. Phase 4 begins by merging `feat/tls-client`;
  the two branches share the base `1a46b2288` and merged without a conflict at
  the tips of 2026-11-30. `url` and `httpc` then take the boundary checker and
  the ledger check from `xcrypto/testkit` and delete their local copies.
- Three claims about a hop and the chunk-count ceiling were observed by hand and
  are held by no committed test, and three defensive checks are held by no
  test; `httpc/README.md` lists them under Known holes.

### Landing while CI is down

None of this touches `compiler/`, `stdlib/` or `pds/` before phase 5. Each
sprint runs on its own branch cut from `feat/http-client` and is merged back
fast-forward after its review. A directory with a manifest is a project and
needs a floor gate and a `test/gates.toml` row, whose shard is derived and
cannot be validated without CI, so nothing merges to `main` until the flag is
lifted. Enrolment is then one small PR per project. Compiler and stdlib
defects found along the way are drafted as issue files.

## 8. Decisions

Adopted under decision-triage on 2026-11-17 unless marked. Each can be
overturned in one line.

| # | Decision | Settled by |
|---|---|---|
| D1 | outside the stdlib | Val |
| D2 | one long-running branch, nothing to `main` while the flag stands | Val |
| D3 | pure Medaka, no FFI, no compiler or stdlib change | the TLS design's D2; the same reasons hold |
| D4 | two projects, `url` and `httpc` | precedent: Rust, Haskell and OCaml all split here |
| D5 | the names | `http` would capture stdlib imports; reversible |
| D6 | RFC 3986 grammar, strict, refuse and never repair | long-term: a divergence must be loud. Go, Haskell and OCaml parse RFC 3986; Rust's `url` follows WHATWG, and rule D keeps the two in agreement wherever this parser accepts |
| D7 | a `Url` is always absolute; a reference exists only inside `join` | Rust's `url` |
| D8 | parsing preserves; `normalize` is a separate, explicit step | Go and `network-uri`; a signed path must reach the wire unchanged |
| D9 | no IDNA; a non-ASCII host is refused | Go, `network-uri` and OCaml's `uri` leave it to a separate library; the refusal is loud |
| D10 | the WHATWG corpus is applied by rule, classes A, B, S, L, D | a list of approved rows is smaller than the affected set |
| D11 | the destination is an argument, `Origin h` or a `Url`, never a field of the request | it is what puts the host in the row (§ 2.1, checked) |
| D12 | a pinned call follows same-origin redirects only and returns the rest | H3 follows from the row; Go's `ErrUseLastResponse` returns the response the same way |
| D13 | an unpinned call follows 10 hops, refuses `https` to `http`, drops credentials across origins | 10 is `reqwest`'s and Go's default; every mainstream client drops credentials; the downgrade refusal is stricter than they are and is the loud choice |
| D14 | a pure engine with thin drivers | the `pds/lib` and `pds/shell` law; `h11`; the TLS design's D7 |
| D15 | responses are parsed by `stdlib/http.mdk`, within its ceilings, with no `HEAD` | one fact, one producer |
| D16 | a status is never an error | `reqwest`, Go, `fetch` |
| D17 | three budgets, `Clock` in every driver row | `pds/shell/egress.mdk` |
| D18 | the transport is a closed sum with a TLS arm added in phase 4 | two cases, both known; a record of functions carries no authority index |
| D19 | no proxy from the environment | a destination chosen by the environment is `Net` at top; the TLS design's D10 |
| D20 | the PDS keeps its loopback egress | `pds/shell/egress.mdk` states it as containment |
| D21 | the blocking calls are `runAsync` of the async ones, both dialling through `net_async.connectWithin`; an unpinned call's origin is an `Origin *`, with no existential | the connect budget needs a bounded dial and `net.connect` has none; one loop and one exchange for both; the cost was the first-address-only dial (phase 2 review), since fixed in the runtime, which leaves a sequential walk of the addresses |
