# url/

An absolute-URL type for Medaka: `parse` a string by the grammar of RFC 3986,
read its parts, resolve a reference against it with `join`, put it in one
canonical form with `normalize`, and read or write its query as pairs. It is
strict and it repairs nothing: an input the grammar does not give a meaning is
an `Err` that names the component and the byte offset, never a guess. The code
is pure Medaka with no effect in the type of any top-level binding. It is
written for `httpc`, the HTTP client that
[docs/design/HTTP-CLIENT-DESIGN.md](../docs/design/HTTP-CLIENT-DESIGN.md)
builds on it, and for anything else that must agree with the host a client
will dial.

| Path | Holds |
|---|---|
| `url/lib/url.mdk` | `Url`, `Host`, `parse`, `toString`, the accessors, `join`, `normalize`, `withQuery` |
| `url/lib/percent.mdk` | percent-coding, and `Component` and `UrlError`, the error type |
| `url/lib/query.mdk` | `pairs`, `encodePairs`, `withPairs`: a query as `application/x-www-form-urlencoded` pairs |
| `url/testkit/corpus.mdk` | the loader: reads the vendored answer key into typed cases |
| `url/testkit/provenance.mdk` | the ledger check: decides whether vendored files are the files their ledger rows name |
| `url/test/` | the tests that apply both to the real tree, and the vendored answer key |
| `url/test/vectors/` | `urltestdata.json` of `web-platform-tests/wpt` with its licence, and `rfc3986.txt` |

## An example

Saved as `example.mdk` in `url/` and run there with `MEDAKA_ROOT` set to the
repository root, as `medaka run example.mdk`. The output is what that run
printed.

```medaka-nocheck: run by hand; the output is pasted from a run
import lib.url.{Url, UrlError(..), parse, join, toString, normalize}
import string as S

show : Result UrlError Url -> String
show (Ok u) = toString u
show (Err (UrlError _ n why)) = "refused at \{n}: \{why}"

main = match parse "HTTP://Example.COM:80/a/b/../c?x=1#top"
  Err _ => println "unreachable"
  Ok u => println (S.join "\n" [
    toString u,
    toString (normalize u),
    show (join u "../d?y=2"),
    show (parse "http://example.com\\@evil.test/"),
  ])
```

```text
http://example.com:80/a/b/../c?x=1#top
http://example.com/a/c?x=1#top
http://example.com:80/d?y=2
refused at 18: character not allowed here (G2)
```

`parse` lowercases the scheme and the host and changes nothing else.
`normalize` is the explicit step that drops the default port and the dot
segments. The last line is a backslash, which a browser reads as a slash and
so reads as the host `example.com`; here it is a refusal, at byte 18.

## What it refuses

Each rule is a predicate on the input text. The reason for every one is the
same: two components of one system that read a URL differently disagree about
its host, and the disagreement is a way to make a request go where a check
said it would not. A refusal is the only answer that cannot be read two ways.

For every scheme:

- **G1.** A byte outside `0x21` to `0x7E` is refused. Nothing is trimmed and
  no tab or newline is deleted.
- **G2.** A component holds only the characters the RFC's grammar gives it.
  `\` is not a separator.
- **G3.** A `%` is followed by two hex digits.
- **U1.** The schemes `ftp` and `file` are refused. They are special schemes
  in the WHATWG standard, with authority repair, a default port, drive
  letters, `localhost` and host escapes, and this package implements none of
  them. The four network schemes and every other scheme are read by the
  grammar alone.
- **U2.** An empty userinfo (`http://@h/`) or an empty password
  (`http://u:@h/`) is refused. The grammar admits them, a reader that drops
  them and one that keeps them name different URLs, and RFC 3986 § 6.2.3
  licenses neither. A password is empty when the first `:` of the userinfo is
  its last byte, so `u:p:@h` is accepted.
- A port above 65535 is refused, for every scheme. Leading zeros are read as
  a value: `:0080` is port 80.

For the four network schemes (`http`, `https`, `ws`, `wss`):

- **N1.** There is an authority and its host is not empty.
- **N2.** The host is a bracketed IPv6 address, a dotted-decimal IPv4 address
  of four octets, or a DNS name: labels of ASCII letters, digits, hyphen and
  underscore, at most 63 bytes each and 253 in all, with no percent-escape.
  A trailing dot or an empty label is refused.
- **N3.** A DNS name whose last label is a number, in decimal or in `0x` hex,
  is refused, because `inet_aton` and the WHATWG algorithm read such a name as
  an address.
- **N4.** The port is at most 65535.

The host is lowercased for a network scheme only. For any other scheme the
host is the RFC's `reg-name` and is kept as written. An IPv6 literal has no
zone identifier, the `IPvFuture` form is refused, and a non-ASCII host is
refused, so a caller with an internationalised name passes its A-label
(`xn--...`). Userinfo is parsed, since the grammar has it; a client that
refuses userinfo says so itself.

## What it does not do

- It does not convert an internationalised domain name (no IDNA).
- It does not resolve names or classify an address as private or public.
- It does not know `file` paths or drive letters.
- It does not parse the body of a `data:` URL.
- It has no WHATWG repairing mode: nothing is trimmed, deleted or supplied.
- It has no mutable builder. A `Url` comes from `parse`, and `join`,
  `normalize`, `withQuery` and `withPairs` each return a new one.
- It knows the default port of the four network schemes and of nothing else.

## Where it differs from WHATWG, on purpose

The WHATWG URL Standard is an algorithm that accepts what browsers must
accept and repairs it. Its public test corpus, `urltestdata.json`, is the
answer key of a different standard, so each of its 904 cases is classified by
rule and never compared row by row.

| Class | WHATWG | This parser | Allowed |
|---|---|---|---|
| A | fails | refuses | always |
| B | parses | accepts, and scheme, host, port and the whole URL agree under `normalize` | always |
| S | parses | refuses | only under a numbered strictness rule, a predicate on the input text |
| L | fails | accepts | never for a network scheme; elsewhere only under a numbered rule |
| D | parses | accepts, and a compared value differs | never |

The counts are those pinned in `expectedReport` of
`url/test/corpus_test.mdk`. 734 of the 904 cases are read by `parse` (no base,
or an input with a scheme) and 170 are references resolved by `join` against
their base.

| Class | Cases |
|---|---|
| A | 251 |
| B | 280 |
| S | 354 |
| L | 19 |
| D | 0 |

Each case is claimed by the first predicate that matches it, in this order.
`base:` marks a rule that fires on the base's text and not on the reference.

| S predicate | Cases | Predicate |
|---|---|---|
| U1 | 76 | the input's scheme is `ftp` or `file` |
| base:U1 | 55 | the same, for the base |
| U2 | 10 | the authority's userinfo is empty, or its password is |
| G1 | 96 | a byte outside `0x21` to `0x7E` |
| G2 | 42 | a character its component does not allow |
| G3 | 9 | a `%` without two hex digits |
| N1 | 34 | a network scheme with no authority or an empty host |
| N2 | 10 | a network host that is not an address or a DNS name |
| N3 | 10 | a DNS name whose last label is a number |
| N4 | 0 | a network port above 65535 |
| base:G1, base:G2 | 3, 1 | G1 and G2, for the base |
| R1 | 8 | a reference with no scheme whose first segment holds a `:` |
| H | 0 | the expected `href` is itself refused by `parse` |

`base:U2`, `base:G3` and `base:N1` to `base:N4` are 0.

| L predicate | Cases | Predicate |
|---|---|---|
| L1 | 9 | a non-network authority with an empty host and a userinfo or a port, such as `sc://:/` |
| L4 | 10 | a reference with no scheme, not a lone fragment, against a base whose path is rootless and has no authority |

Five predicates go beyond the rules of the design's § 4.2, and each is a
statement about the grammar or about a refusal:

- **R1** (RFC 3986 § 4.2, `path-noscheme`): a relative reference whose first
  segment holds a `:` would read as a scheme. WHATWG reads it as a path;
  the grammar has no such reference.
- **L1:** the grammar accepts `sc://:/` and `sc://@/`, with an empty host,
  where WHATWG fails.
- **L4** (RFC 3986 § 5.2 against WHATWG's opaque path): the algorithm of the
  RFC resolves `i` against `sc:sd`, and WHATWG says an opaque-path base
  cannot take a relative reference.
- **U1** and **U2** are the two refusals above, kept as predicates so a case
  they remove is counted as strictness and not as an error.

### What `normalize` does that the RFC does not

`normalize` applies RFC 3986 § 6.2.2 and § 6.2.3: it uppercases the hex digits
of an escape, decodes an escaped unreserved character, removes dot segments,
drops a default port, gives an empty path its `/`, and lowercases the host. It
also does three things the corpus's answer key required:

- A path with no authority whose cleaned form would begin with `//` is printed
  with a `/.` prefix, which is the same path and is what WHATWG prints.
  `join` does the same.
- A port is written as its integer, for every scheme: `:0080` is `:80`.
- **A `'` in the query of a network scheme is written `%27`.** That is
  WHATWG's query encode set, a scheme-based normalization. It is not an
  equivalence the RFC licenses, because `'` is a sub-delim: a program that
  treats `normalize` as RFC-equivalence-preserving sees a query change.
  Non-network schemes keep the query as written.

## How it is held

None of these tests is enrolled in a CI gate. Run one by hand from the
repository root, with `MEDAKA_ROOT` set to it:

```sh
MEDAKA_ROOT="$PWD" ./medaka test url/test/corpus_test.mdk
```

The same form runs each test file in the ledger below. The boundary test
spawns `medaka check`, so it needs the built `./medaka`.

### Claims ledger

One row per claim that holds now. The test is where it is checked. The control
is a change, made to a copy of the code or to the data, that turned the named
test red and was reverted; where no control was run, the cell says so. A claim
with no row below is not made.

| Claim | Test (file, name) | Control seen red |
|---|---|---|
| The vendored answer key is byte-identical to the file each ledger row names: same SHA-256 and byte count, no file without a row, no row without a file, and the ledgers pin the upstream commit and each row's upstream path. | `url/test/vector_provenance_test.mdk`, "real tree: wpt ledger, 2 rows scanned, no findings", "real tree: rfc ledger, 1 row scanned, no findings", "real tree: the wpt ledger pins the commit, the licence and each upstream path", "real tree: the rfc ledger pins the document and its upstream path" | One bit of `urltestdata.json` flipped: the wpt ledger test went red. In a scratch copy, a byte changed, an extra file, and a row with no file each give exactly one finding ("control (a): one byte changed in the copy", "control (b): an extra file with no row", "control (c): a row with no file"). |
| The ledger check itself: a missing key, a missing ledger, a ledger that does not parse and an absent directory are each an `Err`, and a matching file is clean. | `url/testkit/provenance_test.mdk`, "clean: one file that matches its row", "a directory that does not exist is an Err" | none run |
| The loader reads 904 cases, numbered 0 to 903 in file order, 270 failing and 634 parsing, and a case missing a key is an `Err` that names it. | `url/testkit/corpus_test.mdk`, "real corpus: 904 cases, numbered 0 to 903 in file order", "a case missing input is an Err naming the case and the key" | The pinned 904 changed to 905: the first test went red. |
| `parse` accepts exactly the grammar, under G1 to G3, N1 to N4, U1 and U2, each rule with an accepting and a refusing case, an error naming component and offset. | `url/lib/url_test.mdk`, "G1: a byte outside 0x21 to 0x7E is refused", "G2: each component holds only its own characters", "G3: a % is followed by two hex digits", "N1: a network scheme needs an authority and a non-empty host", "N2: a network host is an address or a DNS name", "N3: a DNS name whose last label is a number is refused", "N4: a port is at most 65535, however many zeros it has", "U1: the schemes ftp and file are refused, every other scheme is read by the grammar", "U2: an empty userinfo or an empty password is refused, for every scheme" | U1: `file` accepted again (`ftp` still refused): four tests of `url/test/corpus_test.mdk` went red (the unclaimed and D-empty tests, the counts, the Appendix B count). The other rules: none run. |
| A printed `Url` is the input apart from the case of the scheme and, for a network scheme, the host; and it parses back to itself. | `url/lib/url_test.mdk`, "toString is the input apart from the case of scheme and, for a network scheme, host", "a printed URL parses back to itself", "a printed URL is the input, with the host lowercased" | none run |
| Every corpus case is A, B, S, L or D, none is unclaimed, and L is empty for the four network schemes. | `url/test/corpus_test.mdk`, "every case is A, B, S, L or D; none is unclaimed; L is empty for network schemes" | U1 reverted, as above: red. |
| Class D is empty: wherever both sides accept, scheme, host, port and the normalized URL agree. | `url/test/corpus_test.mdk`, "class D is empty: every case both sides accept agrees on scheme, host, port and normalized URL" | U1 reverted, as above: red, listing the `file` cases. |
| The class and predicate counts are those in this file. | `url/test/corpus_test.mdk`, "the class and predicate counts" | U1 reverted, as above: red. |
| The split into scheme, authority, path, query and fragment of every input and `href` that `parse` accepts is the split of RFC 3986 Appendix B's regular expression, over 569 strings. | `url/test/corpus_test.mdk`, "Appendix B: every input and href that parse accepts splits as the RFC's expression does", "Appendix B compares a known number of strings" | U1 reverted, as above: the count test went red. The split test: none run. |
| The 42 examples of RFC 3986 § 5.4 are read from the vendored RFC text, 23 in § 5.4.1 and 19 in § 5.4.2, and 41 resolve to their targets. `http:g` is refused, by N1, because a network scheme needs an authority. | `url/test/corpus_test.mdk`, "RFC 3986 § 5.4: 42 examples; 41 resolve to their targets and http:g is refused by N1"; `url/testkit/corpus_test.mdk`, "real RFC: 23 examples in 5.4.1 and 19 in 5.4.2" | The last-slash arm of `merge` made to drop the base path: the 42-examples test went red. |
| `join` takes the five branches of § 5.2.2, removes dot segments, and gives a target that is parsed, so G1 to N4 apply to it. | `url/lib/url_test.mdk`, "join: the five branches of § 5.2.2, one reference each", "join: dot segments", "removeDotSegments: the two examples of § 5.2.4, and the edges", "join: the target is parsed, so the rules apply to it, at offsets of the printed string" | The `merge` mutation above. Otherwise none run. |
| `normalize` applies § 6.2.2 and § 6.2.3, and the three additions above (`/.`, port as integer, `'` as `%27`). | `url/lib/url_test.mdk`, "normalize, § 6.2.2.1: the hex digits of an escape are uppercase; scheme and host lowercase", "normalize, § 6.2.2.2: an escape of an unreserved byte is decoded", "normalize, § 6.2.2.3: dot segments are removed after the escapes are decoded", "normalize, § 6.2.3: a default or empty port is dropped and an empty path is /, for network schemes only", "D3: a path with no authority that would begin with // is printed with a /. prefix", "D4: normalize writes a port as its integer, for every scheme", "D5: normalize writes ' as %27 in the query of a network scheme only" | none run |
| `normalize` is idempotent and a normalized `Url` parses back to itself. | `url/lib/url_test.mdk`, "normalize twice is normalize once", "a normalized URL parses back to itself" | none run |
| `pairs` undoes `withPairs` for arbitrary names and values, including `&`, `=`, `+`, `%` and non-ASCII. `encodePairs` writes a space as `+` and never `%20`. | `url/lib/query_test.mdk`, "pairs undoes withPairs for arbitrary names and values", "pairs undoes withPairs when the names and values are one character", "encodePairs writes no %20" | `+` no longer decoded in `pairs`: the two round-trip properties and the `+` example went red. `encodePairs` writing `%20` leaves both round-trip properties green, because `pairs` reads `%20` as a space; "encodePairs writes no %20" and the `encodePairs` example went red. |
| Of the nine corpus cases that carry `searchParams`, this parser compares three and refuses six, and the three agree with the key. | `url/test/corpus_test.mdk`, "searchParams: the cases ours accepts serialize their pairs as the key does" | none run |
| `withQuery` refuses what the query production refuses, at the offset in the new query. | `url/lib/url_test.mdk`, "withQuery refuses what the query production refuses, at the offset in the new query" | none run |
| Parse, `normalize` and `join` take time linear in the input. Measured, not held by a test: a one-off program timed the same total bytes as 100 inputs of 10 KB and as one of 1 MB. The 1 MB time over the 10 KB time was between 0.5 and 1.9 for `parse` over eight input shapes (path, escapes, query, fragment, userinfo, DNS name, IPv6, IPv6 with `::`), 1.8 and 2.0 for `normalize`, and 1.6 and 1.8 for `join` (two runs each). | `url/lib/url_test.mdk`, "a 1 MB path parses" (it holds only that a 1 MB path parses) | none: no gate measures this |
| No top-level binding of `url/lib` has a host effect in its checked type: `medaka check` prints no `<` row for any binding, over 3 modules and 113 binding lines, and no `lib` module imports `testkit`. | `url/test/boundary_test.mdk`, "real tree: 3 modules scanned, 113 binding lines read, no findings" | The row filter made to match nothing: the controls and the vacuity test went red. Five scratch controls each give exactly one finding or none (a signed `<Clock>` binding, an inferred one, a module that does not typecheck, a `testkit` import, and a pure module): "controls: each leak is exactly one finding, a pure module none". A scratch copy of the real lib with a `<Clock>` binding added names it: "vacuity: the scan of a copy of the real lib names an added <Clock> binding". |

## Known holes

- **The boundary test reads top-level binding rows only.** It reads the types
  `medaka check` prints for top-level bindings. A row written in a `data`
  field is not seen, and neither is an impl method, whose row is written in
  the interface's own module. Neither occurs in `url/lib` today, and the test
  says so in its header.
- **The vendored files are held equal to their ledger rows, not to upstream.**
  No test fetches upstream.
- **The linear-time claim is a measurement.** No gate times the parser.
- **Most rule tests have no recorded control.** The rows above say which. A
  change to a parse rule that moves a corpus count turns the counts test red,
  but that is not a control run for the rule's own test.
- **The ledger check and the boundary test are local copies** of those in the
  `xcrypto` project of the TLS branch. They are to be replaced by that
  project's testkit when the two branches meet (design § 6).
- **`url/` is not enrolled as a CI gate.** There is no CI on this branch; it is
  one PR after the flag lifts.
