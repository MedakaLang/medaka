# httpc/

An HTTP/1.1 client for Medaka, in the form it has in phase 1: the pure layer.
It builds a request through checked constructors and writes it as bytes, reads
a response out of the bytes a peer sends, and decides what to do with a
redirect. It opens no socket, reads no clock and has no driver, so none of it
can fail for a reason outside its inputs. The driver, the `Origin` that puts a
host in a type, the budgets and `send` are phase 2, and the design they
follow is [docs/design/HTTP-CLIENT-DESIGN.md](../docs/design/HTTP-CLIENT-DESIGN.md).
The package depends on `url/` by path and on nothing else outside the stdlib.

| Path | Holds |
|---|---|
| `httpc/medaka.toml` | the package manifest |
| `httpc/lib/error.mdk` | `HttpError`, the one sum for every way a call fails to produce a response, with `Budget`, `Ceiling` and `RedirectRefusal` |
| `httpc/lib/request.mdk` | `Request`, `Method`, the checked constructors, `Destination`, `destination`, `encode`; it holds the request serializer, a copy (see "The copy") |
| `httpc/lib/response.mdk` | `Response`, a wrapper over the stdlib parser's result, and its accessors |
| `httpc/lib/engine.mdk` | `Engine`, `Step`, `start`, `feed`, `peerClosed`, `maxWireBytes`, `maxInterimResponses` |
| `httpc/lib/redirect.mdk` | `Pinning`, `Decision`, `decide`, `sameOrigin`, `maxHops` |
| `httpc/lib/error_test.mdk`, `httpc/lib/request_test.mdk`, `httpc/lib/response_test.mdk`, `httpc/lib/engine_test.mdk`, `httpc/lib/redirect_test.mdk` | the tests of the five modules |
| `httpc/testkit/script.mdk` | feeds byte scripts to the engine in tests, and names a `Step` without its diagnostic text |
| `httpc/testkit/script_test.mdk` | the test of the script kit |
| `httpc/test/hostile_peer_test.mdk` | the hostile-peer table of design section 6 and the framing cases of the PDS client, held against the engine |
| `httpc/test/engine_cost_test.mdk` | the engine's allocation against the bytes it is fed |
| `httpc/test/boundary_test.mdk` | the purity test of `httpc/lib` |

## An example

Saved as example.mdk in `httpc/` and run there with `MEDAKA_ROOT` set to the
repository root, as `medaka run example.mdk`. It parses a URL, builds a
request, takes the URL's destination, writes the request as bytes, feeds the
engine a `302` and asks `decide` what to do with it. The output is what that
run printed. The request prints with the CR LF line ends it has on the wire, which
the block below does not show.

```medaka-nocheck: run by hand; the output is pasted from a run
import bytes as B
import bytes.{Bytes}
import lib.engine.{Step(..), feed, start}
import lib.redirect.{Decision(..), Pinning(..), decide}
import lib.request as Q
import lib.request.{Method(..)}
import lib.response as R
import url.lib.url.{parse, toString}

reply : Bytes
reply =
  B.encodeUtf8
    "HTTP/1.1 302 Found\r\nlocation: /next\r\ncontent-length: 0\r\n\r\n"

show : Decision -> String
show Deliver = "deliver"
show (Follow u _) = "follow \{toString u}"
show (Refuse _) = "refuse"

main = match (
  parse "http://example.com:8080/a/b?x=1#top",
  Q.withHeader "accept" "text/plain" (Q.request Get),
)
  (Ok u, Ok req) => match Q.destination u
    Ok dest =>
      println (Q.destinationTarget dest)
      println (match Q.encode dest req
        Ok wire => B.decodeUtf8Lossy wire
        Err _ => "refused")
      match feed reply (start 65536)
        Done res excess =>
          println
            "\{R.status res} excess \{excess}: \{show (decide Unpinned 0 u req res)}"
        _ => println "no response"
    Err _ => println "no destination"
  _ => println "refused"
```

```text
/a/b?x=1
GET /a/b?x=1 HTTP/1.1
host: example.com:8080
accept: text/plain
connection: close


302 excess 0: follow http://example.com:8080/next#top
```

The `host` field carries the port because 8080 is not the scheme's default.
The target has no fragment. The `Location` was a relative reference, a path alone,
and the followed URL is that reference resolved against the hop's URL, with
the hop's fragment inherited. The blank line after `connection: close` ends
the head, and the request has no body, so no `content-length` is written.

## What it refuses

A refusal is an `Err` or a `Failed` that names the constructor. A test
matches the constructor and never the diagnostic text. The reasons are of two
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
  `stdlib/http.mdk`.
- **Anything the stdlib parser calls malformed**, at the close or when a
  ceiling is reached. See "Where it differs from the stdlib's parser".
- **No bytes at all** before the close is `NoResponse`.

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

- **No connection.** There is no socket, no driver, no `Origin`, no `Client`,
  no `send`. `ConnectFailed`, `TransportFailed` and `BudgetSpent` are in the
  `HttpError` sum so that adding them later does not break a caller's
  exhaustive match, and nothing in phase 1 produces them.
- **No budgets.** Nothing here reads a clock. A peer that sends a byte at a
  time forever is not cut off by this package; phase 2's deadline does that.
- **No gzip, no HTTPS, no connection reuse.** Each is a later phase.
- **No `HEAD` or `CONNECT`.** The stdlib parser has no way to be told that a
  response to a `HEAD` declares a length and sends no body, so `Method` has
  no `Head`.
- **No response body over `maxHttpBodyBytes`**, and no streaming: a response
  is held whole until it ends. A larger body needs an incremental parser,
  which is stdlib work.
- **No proxy**, no cookie jar, no retry, no cache.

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
  error. Whether a driver treats excess bytes as one is phase 2's decision,
  and the PDS client, which refuses them today, would become quieter if it
  took this engine without one.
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

## Where it differs from the stdlib's parser, and why

The engine does not parse a response. It finds where a response ends through
`http.responseBoundaryWithin` and reads it with `http.parseResponseClassified`
over exactly those bytes, so `stdlib/http.mdk` remains the one owner of
framing. Two properties of that parser show through the engine.

- **A malformed head is found at the close or at a ceiling, not when it
  arrives.** The parser gives an incomplete message and a malformed one the
  same class, and `responseBoundary` answers `None` for both. The engine reads
  only the class that means a ceiling was hit. A peer that sends a bare line
  feed, an obs-fold, both `content-length` and `transfer-encoding`, two
  differing `content-length` fields or `transfer-encoding: gzip`, and then
  holds the connection open, gets `NeedMore` until the close. Phase 2's
  budgets cut it, and as a budget error, not a malformed one.
- **After the head, each feed costs the head plus the chunk heads.** The
  boundary call rereads from the start of the response. The engine's total
  allocation is linear in the bytes fed, and the ledger's cost row holds
  that, but a peer that drips a body one byte at a time
  behind a large head costs CPU in proportion to both. Nothing here bounds it
  except phase 2's deadline.

A follow-up for the stdlib, a response scan with the request side's verdicts,
would remove both. It has been drafted and is not filed.

## The copy

The request serializer in `httpc/lib/request.mdk` is a copy of
`pds/lib/httpclient.mdk` at `ad9fcfa5e`, lines 22 to 83 and 112 to 195, about
145 lines. Design section 5.1 says the codec is moved here. This sprint could
change only `httpc/`, so it is copied, and the PDS drops its file in phase 5.
Only the request half was copied. The PDS's response vocabulary, its
`findHeader` and its `httpclient:` diagnostics have no twin here, since this
package has one `Response` and one error sum.

What the copy costs:

1. About 145 lines exist twice, and a defect fixed in one must be fixed in
   the other until phase 5. Nothing catches drift. The cross-file duplicate
   rule of the pre-commit hook scans `compiler`, `stdlib` and `sqlite` only,
   and no test of either project reads the other.
2. The copies differ on purpose: the `content-length` rule, `connection:
   close` and the reserved names. Phase 5 therefore changes the PDS's
   wire bytes, not only its imports.
3. Phase 5 is a caller migration, not an import swap. Four files of the PDS
   import `lib.httpclient`, and the PDS's response vocabulary has no twin
   here.
4. The PDS refuses a response followed by excess bytes today, and this engine
   delivers one with the count. That is a quieter behaviour for the PDS
   after phase 5, and phase 2's driver policy has to decide it before then.

The module header of `httpc/lib/request.mdk` carries the same provenance and
the three differences.

## How it is held

Run a test file by hand from the repository root, with `MEDAKA_ROOT` set to
it and a built `./medaka`:

```sh
MEDAKA_ROOT="$PWD" ./medaka test httpc/lib/request_test.mdk
```

The same form runs each file in the ledger. The files in `httpc/lib` and
`httpc/testkit` run under `--engines eval,native`. `httpc/test/hostile_peer_test.mdk`,
`httpc/test/engine_cost_test.mdk` and `httpc/test/boundary_test.mdk` run
natively: the first has one row deeper than the interpreter's call stack
allows, the second measures allocation, and the third spawns `medaka check`.

### Claims ledger

One row per claim that holds now. The test is where it is checked, by file
and name. The control is a change made to a copy of the code or to the test
and reverted, that turned the named test red, with the slice report that
recorded it; those reports are not in the repository. Where no control was
run the cell says "none run", and such a row is a review item. A claim with
no row below is not made.

| Claim | Test (file, name) | Control seen red |
|---|---|---|
| Each reserved name, in any case, is refused with `RequestRefused`. | `httpc/lib/request_test.mdk`, "withHeader refuses every reserved name, in any case" | Slice S-httpc-codec, control a: `upgrade` dropped from `reservedNames`; the test went red with "upgrade: accepted" and the other 21 stayed green. The other nine names: none run. |
| A name that is empty or not a token, and a value with a control or non-ASCII byte, is refused, by `withHeader` and by the serializer under it. | `httpc/lib/request_test.mdk`, "withHeader refuses a name that is empty or not a token", "withHeader refuses a value with a control or non-ASCII byte", "the serializer refuses a method that is not a token, a target that is not origin-form and a bad host" | S-httpc-codec, control b: a line feed let through the serializer's own value check; only the serializer test went red ("a host with a bare LF: accepted"). The `withHeader` rows alone stayed green, because the stdlib's `makeHeader` refuses the line feed a second time. |
| `withBody` is refused on a `Get`, and a media type with a control byte is refused. | `httpc/lib/request_test.mdk`, "withBody on a GET is refused", "withBody refuses a media type with a control byte", "withBody sets the body and its content-type on a method that takes one" | none run |
| `withHeader` replaces, `withoutHeader` removes in any case, and `rewriteToGet` drops the body and the four body fields. | `httpc/lib/request_test.mdk`, "withHeader sets a lowercased field, and a second set replaces it", "withoutHeader removes a field in any case and leaves the rest", "rewriteToGet makes a GET with no body and none of the body's fields" | none run |
| The serializer's bytes for the PDS doctest's request are the PDS's, with `connection: close` added and `content-length: 0` dropped; the fields keep their order. The rest of the copy is not compared by any test. | `httpc/lib/request_test.mdk`, "encode: the PDS doctest request, with connection: close and no content-length", "encode: host, the caller's fields in order, connection, then content-length" | S-httpc-codec, control c: `content-length: 0` written on a `Get`; the first test went red with the extra field in the bytes. Drift of the rest of the copy against the PDS: checked once by a hand diff in the codec slice, held by no test. |
| `content-length` is written for a body, or for `Post`, `Put` and `Patch`, and for no other request. | `httpc/lib/request_test.mdk`, "encode: content-length is written for a body, or for POST, PUT and PATCH" | S-httpc-codec, control c: red for the `Get` without a body. |
| The destination of a `Url`: scheme, host and port to dial; target as path then query, never the fragment; `host` field without the default port and with an IPv6 host in brackets. | `httpc/lib/request_test.mdk`, "destination: the scheme, the host and the port to dial", "destination: the target is the path then the query, never the fragment", "destination: the host field drops the scheme's default port and brackets IPv6" | none run |
| `destination` refuses a scheme that is not `http` or `https`, and any userinfo. | `httpc/lib/request_test.mdk`, "destination refuses a scheme that is not http or https", "destination refuses any userinfo" | none run |
| Every request the property generates, once encoded, is read back by the stdlib's request parser with the same method, target, fields, body and `connection: close`. | `httpc/lib/request_test.mdk`, prop "encode then the stdlib's parseRequestClassified gives the request back", "the round trip oracle accepts a request with fields and a body, and refuses a wrong one" | S-httpc-codec, control c: the property failed and the oracle test went red. |
| Every `http` or `https` URL without userinfo that `url.parse` accepts has a destination whose `encode` is `Ok`, and the sweep that checks it reaches the claim and rejects a share of its inputs. | `httpc/lib/request_test.mdk`, prop "every URL url.parse accepts without userinfo and with a network scheme encodes", "the sweep reaches the claim, rejects a share of its inputs and every claimed input encodes" | none run |
| A response's `status`, `reason`, `headers` (order, duplicates, lowercase names), `header`, `headerValues`, `trailers` and `body` are what the stdlib built and parsed, for every body size to 40 bytes. | `httpc/lib/response_test.mdk`, "status, reason and body are what was built", "headers keeps the order and the duplicates, with the names lowercased", "header finds the first field of a name in any case", "headerValues gives every field of a name in received order", "an empty body and a status with no body", "the reason may be empty", "a chunked body has its coding removed and its trailers kept apart", "a body of every size from 0 to 40 bytes reads back whole" | none run |
| The error sum's constructors are distinct, compare by payload and print as written, and the test's list covers every constructor. | `httpc/lib/error_test.mdk`, "every error is equal to itself", "no two errors in the list are equal", "the same constructor with a different payload differs", "the constructors print as written", "the list covers every constructor of the sum" | none run |
| Every response in the engine tests ends in the same `Step` fed whole, in 1-byte pieces and in 7-byte pieces. | `httpc/lib/engine_test.mdk`, "split invariance: a declared, a chunked and a bodiless response end the same in every split" | none run |
| An engine is a value: one `NeedMore` fed two different continuations gives each its own answer, and an empty feed changes nothing. | `httpc/lib/engine_test.mdk`, "persistence: one NeedMore engine fed two different continuations gives each its own answer", "empty feed: an empty chunk changes nothing and is not a close" | S-httpc-engine, control b: a shared buffer with no copy on divergence; both tests went red (`hewor` where `world` was expected). |
| The engine's allocation is linear in the bytes fed: a declared body at 64 times the size allocates at most 192 times as much, and a head at 10 times the size at most 30 times. The ratios are measured by the test; the bounds are three times the linear ratio. | `httpc/test/engine_cost_test.mdk`, "a declared body fed in 1 KiB pieces: 64x the bytes allocate at most 192x", "a head fed in 64-byte pieces: 10x the bytes allocate at most 30x" | S-httpc-engine, control a: a buffer rebuilt on every feed; both red, at ratios of about 3752 and 86. |
| A head alone that declares a body over the stdlib's ceiling is `CeilingExceeded ParserCeiling`, before a body byte. | `httpc/lib/engine_test.mdk`, "early ceiling: content-length 5242881 fails with only the head fed"; `httpc/test/hostile_peer_test.mdk`, "HP4: content-length 5242881 fails with the head alone, before any body byte" | S-httpc-engine, control c: the head-only class check removed; the `engine_test` row went red (`NeedMore`). The HP4 row: none run. |
| Five interim responses then a final one is `Done`, a sixth is `InterimCeiling`, and a `101` is `ResponseMalformed`. | `httpc/lib/engine_test.mdk`, "interim: five interim responses then a final one is Done", "interim: a sixth interim response is CeilingExceeded InterimCeiling", "interim: a 101 is ResponseMalformed"; `httpc/test/hostile_peer_test.mdk`, "HP7: five 100 Continue then a 200 is Done 200 with its body", "HP8: six 100 Continue then a 200 is InterimCeiling", "HP9: a 103 with a link field, then a 200, is Done 200", "HP10: a 101 Switching Protocols is ResponseMalformed" | S-httpc-engine, control d: the bound off by one; the sixth-interim row went red (`Done`). The other rows: none run. |
| The wire ceiling fails at the first feed past it unless a response ended within it, `start` clamps a larger ceiling, and a close-delimited body ends at the close. | `httpc/lib/engine_test.mdk`, "wire ceiling: a close-delimited body fails at the first feed past start's ceiling", "wire ceiling: a response that ends within the ceiling is Done, whatever follows", "wire ceiling: start clamps a larger ceiling to maxWireBytes", "close: a close-delimited response ends at peerClosed"; `httpc/test/hostile_peer_test.mdk`, "HP5: a close-delimited body past start 4096's ceiling is WireCeiling", "HP15: a response with no length is NeedMore, and Done at the close" | none run |
| Zero bytes then the close is `NoResponse`; a declared body cut short, a head cut mid-field, a message with `transfer-encoding` and `content-length`, a bare line feed, an obs-fold, differing lengths, `gzip`, and a chunked body missing its last chunk are `NeedMore` and then `ResponseMalformed` at the close. | `httpc/lib/engine_test.mdk`, "close: zero bytes then the close is NoResponse", "close: a declared body cut short at the close is ResponseMalformed"; `httpc/test/hostile_peer_test.mdk`, "HP1: a declared body cut short is NeedMore, and malformed at the close", "HP2: a head cut mid-field is NeedMore, and malformed at the close", "HP3: no bytes, then the close, is NoResponse", "HP13: transfer-encoding and content-length together are NeedMore, and malformed at the close", "HP14: duplicate differing lengths, a bare LF, an obs-fold and a gzip coding are malformed at the close", "HP16: a chunked response missing its zero chunk is NeedMore, and malformed at the close" | S-httpc-engine-cases, control b: `peerClosed` treated as `NeedMore` for a failure; HP1, HP2, HP13, HP14 and HP16 went red. HP3 and the two `engine_test` rows: none run. |
| 101 fields, and a header section past the stdlib's ceiling, are `CeilingExceeded ParserCeiling`. | `httpc/test/hostile_peer_test.mdk`, "HP6: 101 fields, and a header section past 65,536 bytes, are ParserCeiling" | none run |
| A response followed by excess bytes is `Done` with their count. | `httpc/lib/engine_test.mdk`, "excess: a declared body plus 5 bytes is Done with 5"; `httpc/test/hostile_peer_test.mdk`, "HP11: a declared body of 2 and 5 more bytes is Done 200 hi with excess 5", "HP12: a complete chunked response then the start of another is Done with excess 17", "HP17: a 204 with no framing then 3 more bytes is Done 204 with excess 3" | S-httpc-engine-cases, control a: the count forced to 0; HP11, HP12 and HP17 went red, in the whole-feed split only (see "Known holes"). The `engine_test` row: none run. |
| The 16 cases of the PDS client's own test file hold against the engine, each in every split except the cost case, which runs once per size. | `httpc/test/hostile_peer_test.mdk`, the 16 tests named "PDS: ..." (the first is "PDS: chunked-body parse cost grows linearly, not quadratically, with chunk count") | S-httpc-engine-cases, controls a and b: control b turned five of them red ("PDS: unsupported transfer coding remains rejected", "PDS: malformed response keeps the legacy PDS diagnostic and class", "PDS: resource response keeps the legacy PDS diagnostic and class", "PDS: a declared body one byte short of its length has not ended", "PDS: a chunked response still short of its terminator has not ended"), and control a turned red "PDS: a peer that sent on past its response ends where the response did". The other ten: none run. |
| A response built by the stdlib's `makeResponse` and `serializeResponse` comes back from the engine with its status, reason, fields and body, in every split. | `httpc/test/hostile_peer_test.mdk`, "round trip: a response from makeResponse and serializeResponse comes back in every split" | none run |
| The script kit cuts in order, counts the pieces after a response's end as excess, stops at a failure and names a `Step` without text. | `httpc/testkit/script_test.mdk`, "pieces cuts in order, the last piece shorter", "feedAll counts the pieces after the response's end as excess", "feedAll stops at a failure", "feedAllThenClose closes only an engine that needs more", "describe names each error's constructor and no text" | none run |
| RD1, RD2: a status other than the five, or one of the five with no `location`, is delivered under both pinnings. | `httpc/lib/redirect_test.mdk`, "RD1: a status other than 301, 302, 303, 307 and 308 is delivered, location or not", "RD2: a followed status with no location field is delivered" | none run |
| RD3, RD4, RD5: a `location` that is doubled, not UTF-8 or refused by `join`; a scheme that is not `http` or `https`; a target with userinfo. Each is delivered when pinned and refused with its own constructor when not. | `httpc/lib/redirect_test.mdk`, "RD3: two location fields, a value that is not UTF-8 or one url.join refuses: delivered when pinned, BadLocation when not", "RD4: a target that is not http or https is delivered when pinned, UnsupportedScheme when not", "RD5: a target with userinfo is delivered when pinned, UserinfoInLocation when not" | none run |
| RD6: a hop from `https` to `http` is delivered when pinned and `Downgrade` when not. | `httpc/lib/redirect_test.mdk`, "RD6: a redirect from https to http is delivered when pinned, Downgrade when not" | S-httpc-redirect, control b: the downgrade refusal removed; RD6 and the refusal-order test went red. |
| RD7: unpinned, a target on another origin is followed without `authorization`, `cookie` and `proxy-authorization`; pinned it is delivered. | `httpc/lib/redirect_test.mdk`, "RD7: a target on another origin is delivered when pinned; unpinned it is followed without credentials" | S-httpc-redirect, control a: credentials kept across an origin change; RD7 went red (with RD13, RD14, RD15). |
| RD8: a target on the same origin is followed with the fields kept, an `http` host with no port and with port 80, and an IPv6 host written two ways, being one origin. | `httpc/lib/redirect_test.mdk`, "RD8: a target on the same origin is followed with the fields kept, pinned or not", "sameOrigin: scheme, host and effective port decide, and a URL with no host has no origin" | none run |
| RD9: the tenth hop is the last, for both pinnings, and the refusals come in the table's order. | `httpc/lib/redirect_test.mdk`, "RD9: the tenth followed hop is the last: n = 10 refuses TooManyHops, pinned or not", "RD9: a chain of redirects ends at the limit with TooManyHops, pinned or not", "refusals come in the order BadLocation, UnsupportedScheme, UserinfoInLocation, Downgrade, TooManyHops" | S-httpc-redirect, control c: `hops > maxHops`; both RD9 tests went red. The order test went red under control b. |
| RD10, RD11: a `303` answering any method but `Get`, and a `301` or `302` answering `Post`, are followed as a `Get` with no body and without the four body fields, and the encoded rewrite has no `content-length`. | `httpc/lib/redirect_test.mdk`, "RD10: a 303 answering any method but Get is followed as a Get with no body", "RD10: the rewritten request is a Get on the wire with no content-length", "RD11: a 301 or 302 answering Post is followed as a Get with no body" | none run |
| RD12: a `301` or `302` answering `Put`, `Patch`, `Delete` or `Options`, and every `307` and `308`, keep method, body and fields. | `httpc/lib/redirect_test.mdk`, "RD12: a 301 or 302 answering Put, Patch, Delete or Options, and every 307 and 308, keep method and body" | S-httpc-redirect, control d: a `301` rewriting a `Put`; RD12 went red. |
| RD13, RD14: a relative `location` is resolved against the hop's URL, and a target with no fragment takes the hop URL's. | `httpc/lib/redirect_test.mdk`, "RD13: a relative location is resolved against the hop's URL", "RD14: a target with no fragment takes the hop URL's, and one with a fragment keeps its own" | S-httpc-redirect, control a: both went red, through the credential fields their requests carry. The resolution and the fragment rule themselves: none run. |
| RD15: a credential removed at one hop stays removed on a hop back to the first origin. | `httpc/lib/redirect_test.mdk`, "RD15: a credential removed at one hop stays removed on a hop back to the first origin" | S-httpc-redirect, control a: red. |
| No top-level binding of `httpc/lib` has a host effect in its checked type: `medaka check` prints no `<` row for any binding of any module of `httpc/lib`; no `lib` module imports a test kit, however the line is spaced; no `lib` module re-exports a module from outside `lib` or `url.lib`. The test scans every `lib` module, and a pin names how many. | `httpc/test/boundary_test.mdk`, "real tree: every module is scanned, binding lines are read, and there are no findings", "controls: each leak is exactly one finding, a pure module none", "vacuity: the scan of a copy of the real lib names an added <Clock> binding" | S-httpc-boundary: the row filter made to match nothing; the controls and the vacuity test went red. Removing the `url.testkit` clause from the test-kit check turned control j red, and removing `url.lib.` from the allowed prefixes turned control k red. Each scratch control gives exactly one finding, or none for a pure module. |

## Known holes

These are limits of the tests above, not promises.

- **The boundary test reads top-level binding rows and import lines only.** A
  row written in a `data` field is not seen, and neither is an impl method,
  whose row is written in the interface's own module. Neither occurs in
  `httpc/lib` today, and the test says so in its header.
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
  `Done` carries no engine to feed on. In the 1-byte and 7-byte splits of
  HP11, HP12 and HP17 the count therefore comes from the test helper, and
  only the whole-feed member holds the engine's own count. Control a above
  went red in that member alone.
- **One hostile-peer row overflows the interpreter's call stack.** The fourth
  member of HP6, a header section past 65,536 bytes, dies under the
  interpreter in the stdlib's per-byte scan (`E-STACK-OVERFLOW`, evaluator
  call depth exceeded). Every other test of that file passes under the
  interpreter when run alone. The file is held natively.
- **A close after only interim responses is `NoResponse`.** The peer sent
  bytes, and the engine reports none. No test holds this either way.
- **The boundary test and the ledger-style checks are copies** of those in
  the `xcrypto` project, and are replaced by the `xcrypto` project's test kit when the
  branches meet.
- **The copy of the serializer is held by no test against its original.**
  See "The copy".
- **Most tests have no recorded control.** The ledger says which. A test
  with no control is a claim that the code agrees with the test today, not
  that the test would notice if it stopped.
- **Time is not tested.** The cost test asserts allocation, and a slow engine
  that allocates little would pass it.

## Status

None of these tests is enrolled in a CI gate. `httpc/` has a manifest, so it
is a project, and a project needs a floor gate and a row in the gate
registry. Those are written from a cost sample that CI produces, and there is
no CI on this branch. They are added in one PR after the flag lifts, and the
project-enrolment check is expected to be red until then.
