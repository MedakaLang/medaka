# x509/

A strict DER reader for X.509 v3 certificates and public keys, for a future
TLS 1.3 client written in Medaka. It is a separate project, outside the
stdlib. The design, and the reasons for each decision, are in
[docs/design/TLS-DESIGN.md](../docs/design/TLS-DESIGN.md); the sibling project
whose verifiers will consume what this one reads is [xcrypto/](../xcrypto/README.md).

## Status: the DER half

`x509/lib/` reads, from bytes, a certificate (RFC 5280 § 4.1) and a
SubjectPublicKeyInfo, and refuses an input that breaks a rule named below with
a typed `ParseError` that carries the byte offset where the rule broke. The
tests pin each class of refusal at its offset over inputs built from parts;
that every input which breaks DER is refused is not claimed (no fuzz or
totality test exists), and `wellFormed` is stricter than DER in one named
case. It reads syntax and decides nothing about a
certificate's meaning: no name is matched, no chain is built, no signature is
verified, no trust store exists, and nothing reads PEM. Those are the later
parts of the design's phase 3.

Nothing here is a security claim. The reader is variable time, and every byte
it reads is public data. No claim of constant time is made for anything in
`x509/` (see "What is not claimed").

None of the tests below is enrolled in a CI gate, and `x509/` has no row in
`test/gates.toml` and no preflight mapping, so nothing runs them unless you
do. Each test file prints its own count of tests with `medaka test <file>`.
This README states no totals that command gives. The one count it writes, the
238 vendored keys, is the data's, and no test types it:

```sh
cat xcrypto/test/vectors/wycheproof/rsa_*.json xcrypto/test/vectors/wycheproof/ecdsa_*.json | grep -c '"publicKeyDer"'
```

## Layout

| Path | Holds |
|---|---|
| `x509/medaka.toml` | the package `x509`, with a dependency on `../xcrypto` for the tests |
| `x509/lib/parse_error.mdk` | `ParseError`, the one error type of the reader, its `Display` and `errorOffset` |
| `x509/lib/der.mdk` | strict DER: windows over one input, tags, lengths, the content of BOOLEAN, INTEGER, BIT STRING, NULL, OBJECT IDENTIFIER, UTCTime and GeneralizedTime, and `wellFormed`, which checks a value of any type against the rules this module has (a limit is named under `wellFormed`) |
| `x509/lib/algorithms.mdk` | AlgorithmIdentifier and SubjectPublicKeyInfo, and the meaning of the algorithms this client knows: RSA and EC public keys, six signature schemes |
| `x509/lib/certificate.mdk` | the certificate envelope: the TBSCertificate bytes, the fields in order, the extensions as identified raw values |
| `x509/testkit/build.mdk` | the tests' DER and OID builder: writes the bytes a reader is graded against, from parts a test chose |
| `x509/testkit/build_test.mdk` | one row group per builder function |
| `x509/testkit/shared.mdk` | what the test files share: `mebibyte`, `digest`, `dt`, `firstGroup`, `firstPublicKey` over the vendored suites, and `expectLinear`, the one scaling check |
| `x509/testkit/shared_test.mdk` | the shared helpers, each against the value it must give; `expectLinear` also against a quadratic reader and a wrong answer, which it must fail |
| `x509/test/parse_error_test.mdk` | the text and offset of every `ParseError` constructor |
| `x509/test/der_test.mdk` | `lib/der.mdk` over constructed encodings: every row of its domain table, `wellFormed`'s accepted and refused values, its depth bound, and the scaling and nesting rows |
| `x509/test/algorithms_test.mdk` | `lib/algorithms.mdk` over the vendored Wycheproof keys (238, counted above) and over structures built from their parts |
| `x509/test/certificate_test.mdk` | `lib/certificate.mdk` over certificates the builder makes from parts, including the values of Name attributes |
| `x509/test/boundary_test.mdk` | the `x509` instance of the boundary checker of `xcrypto.testkit.boundary`: what `x509/lib` loads and names |

`x509/lib/` imports only the stdlib and `x509/lib/` itself. The tests and the
test kit import `xcrypto`: its test kit (`xcrypto.testkit.wycheproof` in the
test files and `testkit/`, `.timing` in `testkit/shared.mdk`, `.boundary` and
`.scratch` in `boundary_test.mdk`) and, in `algorithms_test.mdk`,
`xcrypto.vartime.rsa`, `xcrypto.vartime.ec` and `xcrypto.lib.refusal`, to show
that each key `lib/algorithms.mdk` reads is one `xcrypto` accepts. No `lib/`
module imports `xcrypto`.

## Running the tests

Run one by hand from the repository root, with `MEDAKA_ROOT` set to it:

```sh
MEDAKA_ROOT="$PWD" ./medaka test x509/test/der_test.mdk
```

The same form runs each test file in the table above. A test that reads a
vendored file or times a run is native only: `medaka test` binds no `readFile`
under the interpreter, and the interpreter has no tail calls: it was seen to
stop at a call depth of 25000 on a 1 MiB input, and no test holds that.
Run under both engines, a whole file is refused by the interpreter arm (0 of
its tests run, and each counts as an error), because its `test` declarations
reach `readFile` and `getEnv`. The rows that need neither are the ones whose
title starts `domain:`, and `--filter "domain:"` selects them:

```sh
MEDAKA_ROOT="$PWD" ./medaka test --engines eval,native --filter "domain:" x509/test/der_test.mdk
```

That command runs under both engines for `der_test.mdk`, `algorithms_test.mdk`,
`certificate_test.mdk` and `x509/testkit/shared_test.mdk`. `x509/testkit/build_test.mdk` and
`x509/test/parse_error_test.mdk` have only pure tests and run whole under
`--engines eval,native`. `x509/test/boundary_test.mdk` spawns `medaka` and
runs natively only. The native-only tests are the `vendored:`, `large:` and
`scaling:` ones of the three readers' test files, the `vendored:` and
`scaling:` ones of `shared_test.mdk`, and all of `boundary_test.mdk`.

The title prefixes are a convention of these files, and each `--filter`
below selects the tests whose title contains it:

| File | `--filter` | Selects |
|---|---|---|
| `x509/test/boundary_test.mdk` | `"real tree"`, `"module list"`, `"scratch:"` | the real-tree test and the two controls |
| `x509/test/der_test.mdk`, `algorithms_test.mdk`, `certificate_test.mdk`, `x509/testkit/shared_test.mdk` | `"domain:"` | the pure rows (both engines) |
| the same four | `"vendored:"` | the rows over vendored Wycheproof data |
| the first three | `"large:"` | 1 MiB and 10^5-element inputs |
| the same four | `"scaling:"` | the timing rows: the min of five runs at two sizes against a bound of 10 times |

The wall times below were each measured once, one file after another, under
`nice`, on a 12-core box shared with other work, including `medaka test`'s
own compile of the file; no test holds them. A first run with a cold cache is
slower, and another box or another load moves every figure.

| File | Wall time |
|---|---|
| `x509/test/boundary_test.mdk`, the whole file | 31 s |
| `x509/test/der_test.mdk`, the whole file | 5 s |
| `x509/test/parse_error_test.mdk`, the whole file | 1 s |
| `x509/test/algorithms_test.mdk`, the whole file | 3 s |
| `x509/test/certificate_test.mdk`, the whole file | 8 s |
| `x509/testkit/build_test.mdk`, the whole file | 1 s |
| `x509/testkit/shared_test.mdk`, the whole file | 3 s |

About 5 s or less each: `--filter "domain:"`, `"vendored:"`, `"large:"` and
`"scaling:"` on each of the four test files that have such rows.
`x509/test/boundary_test.mdk` also runs `xcrypto`'s check over its tree, which is
why it is the slowest file in the table; its `--filter` times were not
measured. The boundary files' walls are one measured set, in
`xcrypto/README.md`, "Running the boundary tests".

## The modules

### `x509/lib/parse_error.mdk`

`ParseError` has nine constructors, one per class of refusal, so a caller or a
test branches on the constructor and never on the text. The first payload of
each is the byte offset where the rule broke, into the bytes the reader was
given; `errorOffset` returns it. One refusal is numbered in other bytes: a
refused `RSAPublicKey` (any refusal in reading the key's bytes: a tag, a
negative INTEGER, a third INTEGER, bytes after the SEQUENCE) is at an offset
into the key's own bytes, which `SubjectPublicKeyInfo` keeps as `Bytes` (see
`lib/algorithms.mdk`, below). The classes are `Truncated` (the input, or
the enclosing element, ends inside a tag, a length or a content),
`ForbiddenLength` (a length DER forbids), `HighTagNumber`, `UnexpectedTag`
(the tag due, in hex, and the identifier byte found), `TrailingBytes`,
`BadContent` (a primitive's content breaks its type's rule, or an element's
identifier is one DER forbids: the type and the rule are named), `Unsupported`
(well-formed, and not taken: a version, an algorithm, a curve, a parameter
encoding, a negative INTEGER where a non-negative one is due, a value nested
deeper than 16 levels), `Duplicate` (an extension OID twice) and `Mismatch`
(two encodings that must be equal and differ). The other payloads are `Int`s
and `String`s, so the module imports no reader. `impl Display ParseError`
gives each constructor one line of text. `byteHex` writes a byte as two
lowercase hex digits, for the tag in an `UnexpectedTag` text.

### `x509/lib/der.mdk`

`derOf` copies the input to one array, once. A `Der` is that array and a window
of it. `element` reads the next element of a window: its `Tag`, an `Element`
whose `content` is the window of its content bytes and whose `encoding` is the
window of its whole tag, length and content, and the rest of the window.
`expect` is `element` when the next tag is the one due. `optional` reads an
element only when the next tag is the one given, and returns the window
unchanged otherwise. `finish` refuses a window with anything left. No read
copies the input, no export descends into an element's content unless the
caller passes that window on, and the one export that recurses on the input's
nesting, `wellFormed`, stops at 16 levels, so no nesting costs stack.
`windowOffset` gives a window's start, an offset into the input, and
`windowBytes` a copy of a window, the one way bytes leave a `Der`.

The content readers each take an element's content window: `boolean`,
`integer` (the content bytes), `unsigned` (a non-negative INTEGER's magnitude
with no leading zero byte; zero is the empty `Bytes`), `smallInteger` (at most
seven content bytes, as an `Int`), `null`, `oid` (the opaque `Oid`, its
content bytes), `bitString` (the unused-bit count and the bytes), `octets` (a
BIT STRING with no unused bits, as its bytes), `utcTime`, `generalizedTime`
and `time` (either, by the element's tag), the last three giving a
`time.DateTime`; and `wellFormed`, below. `oidOf` builds an `Oid` from its arcs, or `None` for fewer
than two arcs, a first arc above 2, a second arc of 40 or more under a first
arc of 0 or 1, or a negative arc. `oidText` renders an `Oid` in dotted
decimal. An arc whose value fits an `Int` (below 2^62) is rendered in decimal
and a larger arc as `0x` and its value in lowercase hex, so the text is linear
in the OID's length. The first subidentifier holds the first two arcs (40
times the first, plus the second); under a first arc of 2 the second arc, the
value less 80, follows the same rule, and is rendered `2.` and the hex of that
value when it does not fit.

What it refuses, each with the rule's X.690 section in the module doc:

- Tags: the high-tag-number form (tag number 31) is refused. A tag compares
  its class, its constructed bit and its number, so a constructed OCTET STRING
  (`24`) is not the primitive tag due.
- Lengths: the definite form only, in the fewest bytes. The indefinite form,
  a long form with a leading zero byte and a long form below 128 are refused.
  At most four length bytes are read; a count above four, or above the bytes
  left in the window, is refused before any length byte is accumulated, so a
  length of 2^63 - 1, 2^64 - 1, 2^64 or 127 bytes is a `ParseError` and never
  an `Int` overflow. A length or a content that runs past its window is
  `Truncated`.
- BOOLEAN is one byte, `00` or `ff`. INTEGER has at least one byte and no
  redundant leading byte (`00` before a byte below `80`, `ff` before one of
  `80` or more). NULL is empty. An OBJECT IDENTIFIER has at least one
  subidentifier, no subidentifier has a leading `80` byte, and the content
  ends at the end of one. A BIT STRING has an unused-bit count of 0 to 7, 0
  when no byte follows, and its unused bits are zero.
- UTCTime is exactly `YYMMDDHHMMSSZ`, YY of 50 or more meaning 19YY and below
  50 meaning 20YY; GeneralizedTime is exactly `YYYYMMDDHHMMSSZ`, with no
  fraction and no offset. Either is read for any year. Every field is checked
  against the Gregorian calendar (a leap year divisible by 4, except a century
  year not divisible by 400), the hour below 24, the minute and second below
  60.

`wellFormed` takes an `Element` that `element` has read, of any type, such as
the value of an attribute in a Name, and checks it and everything inside it
against the rules above without being told its type. The element it is given
is level 1, it descends at most 16 levels, and a deeper element is
`Unsupported` at its own offset; each byte is read once. For each element:

- A universal tag number 0, the end-of-contents octets of BER, is `BadContent`.
  A context-specific `[0]` is not that, and is read.
- A constructed universal element is read only when it is a SEQUENCE or a SET;
  any other, a constructed string among them, is `BadContent` (X.690 § 10.2).
  This is stricter than DER, which allows a constructed EXTERNAL (tag number
  8), EMBEDDED PDV (11) and CHARACTER STRING (29): `wellFormed` refuses a
  constructed element of those three numbers, and no test holds that.
- A primitive universal element of a type that is always constructed, SEQUENCE,
  SET and the types of tag numbers 8, 11 and 29, is `BadContent`.
- Any other primitive universal element is read by its type's content reader
  when this module has one (BOOLEAN, INTEGER, BIT STRING, NULL, OBJECT
  IDENTIFIER, UTCTime, GeneralizedTime). A character string type is accepted
  with its characters unchecked. A universal type with no reader here (OCTET
  STRING, ENUMERATED, REAL, ObjectDescriptor and the rest) is accepted as
  encoded.
- A constructed element of any class has its content read as elements to its
  end, each checked in the same way; an element that overruns the content, or
  a stray byte that starts none, is refused.
- A primitive element of another class is accepted as encoded.

So a value tagged UTCTime or GeneralizedTime must hold a time. A UTCTime of
month 13 is refused, and a test holds it. `17 01 41` and `18 04 32303233` (the
identifier bytes, in hex) are refused by the same readers' length rules, and no
test holds those two encodings.

### `x509/lib/algorithms.mdk`

`algorithmIdentifier` reads a SEQUENCE of an OID and at most one more element
(the parameters), and nothing after them; the record keeps the OID, the
parameters' whole encoding when present, and the SEQUENCE's own encoding.
`subjectPublicKeyInfo` reads a SEQUENCE of an identifier and a BIT STRING with
no unused bits, and nothing after them; `spkiFromDer` reads one from bytes and
nothing after it. Both keep their own encoding.

`publicKeyOf` gives the key as the parts `xcrypto` takes:

- An RSA key (RFC 3279 § 2.3.1): `rsaEncryption` with parameters that are
  exactly the NULL `05 00`, and a BIT STRING holding one `RSAPublicKey`, a
  SEQUENCE of two non-negative INTEGERs and nothing after it. The result is
  `RsaKey` with the modulus and the exponent as unsigned big-endian bytes with
  no leading zero byte. A zero modulus is read, and `xcrypto` refuses it.
- An EC key (RFC 5480 § 2.1.1): `id-ecPublicKey` with parameters that are
  exactly one OBJECT IDENTIFIER, `secp256r1` or `secp384r1`. The result is
  `EcKey` with the `NamedCurve` and the BIT STRING's bytes as the point. A
  SEQUENCE there (specifiedCurve), a NULL (implicitCurve), absent parameters
  and any other curve are refused. The point is passed through, so a compressed
  point or an empty one is read, and `xcrypto` refuses it.
- Every other key algorithm (Ed25519 and DSA among them) is `Unsupported`, with
  the dotted OID in the text.

`signatureAlgorithmOf` gives one of six schemes: ECDSA with SHA-256, SHA-384 or
SHA-512 and no parameters (RFC 5758 § 3.2), or PKCS #1 v1.5 with SHA-256,
SHA-384 or SHA-512 and NULL parameters or none (RFC 4055 § 5). Every other
identifier is `Unsupported`, naming the OID: SHA-1 and MD5 with RSA, ECDSA with
SHA-1, RSASSA-PSS and Ed25519 among them. Key size, exponent, point form and
whether a point is on the curve are `xcrypto`'s checks, made by a caller.

Offsets: `algorithmIdentifier`, `subjectPublicKeyInfo` and `spkiFromDer` refuse
with offsets into the input they read. An `AlgorithmIdentifier` keeps the
offset of its encoding in that input, and `publicKeyOf` and
`signatureAlgorithmOf` refuse an algorithm, a curve or a parameter encoding
there (the offset is not part of its `Eq`, so one identifier read at two places
is one value). A curve OID that is not a valid OBJECT IDENTIFIER is refused as
`BadContent` at the byte of the input where it breaks, inside the parameters. A
refused `RSAPublicKey` is at an offset into the key's bytes, which the record
keeps as `Bytes`. The OID constants are built once from their arcs inside the
module and are not exported.

### `x509/lib/certificate.mdk`

`certificateFromDer` reads `Certificate ::= SEQUENCE { tbsCertificate,
signatureAlgorithm, signatureValue }` and nothing after it, then the
TBSCertificate field by field, in the order of RFC 5280 § 4.1, with nothing
after its last field:

1. `[0] EXPLICIT version`, exactly INTEGER 2 (v3). An absent field, which is
   v1, and every other number are `Unsupported`.
2. The serial number, an INTEGER kept as encoded. Zero, a negative number and
   a long one are read.
3. `signature`, an AlgorithmIdentifier, which must be byte for byte the outer
   `signatureAlgorithm`; a difference is `Mismatch`, at the outer one.
4. `issuer` and `subject`, each a `Name` (its whole SEQUENCE encoding, and its
   RDNs as lists of `Attribute` values with the type OID, the value's tag and
   the value's content). An empty Name is read; an RDN is a non-empty SET; an
   attribute is exactly a type and a value, the value being read by
   `lib.der.wellFormed` and kept as encoded.
5. `validity`, a SEQUENCE of exactly two times, each UTCTime or
   GeneralizedTime, as two `DateTime` values. The order of the two is not
   checked.
6. `subjectPublicKeyInfo`, through `lib.algorithms`. A key of an algorithm that
   module does not take is read, and `publicKeyOf` refuses it later.
7. `[1]` issuerUniqueID and `[2]` subjectUniqueID, which are refused
   (`Unsupported`).
8. The optional `[3]` field of extensions: a non-empty SEQUENCE, each element a
   SEQUENCE of an OID, an optional BOOLEAN `critical` and an OCTET STRING. An
   absent field is the empty list; an empty SEQUENCE is refused; two extensions
   of one OID are `Duplicate`, the check being a `Set` of `Oid`. An extension
   is `(extensionId, critical, value)` with `value` the content of its OCTET
   STRING. `critical` absent is FALSE; `critical` encoded as FALSE (`01 01
   00`) is read as FALSE, although X.690 § 11.5 says DER omits a default value,
   because the value is unambiguous; `01 01 ff` is TRUE; any other byte is
   refused.

The signatureValue is a BIT STRING with no unused bits, read as its bytes.
`Certificate.tbs` is the whole encoding of the TBSCertificate (tag, length and
content), the bytes its signature covers. `extensionNamed` finds an extension
by OID. Offsets are into the bytes passed to `certificateFromDer`.

### `x509/testkit/build.mdk`

The builder writes the bytes a reader is graded against, so it imports no
module of `x509/lib`: it takes the stdlib and, for the minimal length field and
the bytes of a list, `xcrypto.testkit.wycheproof`. It builds one TLV or one
structure of RFC 5280 from parts the caller chose (lengths, INTEGERs, BIT
STRINGs, OIDs from their arcs by its own base-128 encoder, names, times,
extensions, a `TbsParts` record, a whole certificate, a nesting of SEQUENCEs),
and builds no signature: a test starts from a vendored key's parts or from a
public byte pattern and rebuilds the structure with one part changed.
`oidChecked` answers `Err` for arcs that no OID has; `oidElement` stops on them,
because arcs a test types that no OID has are a fault of the test.

### `x509/testkit/shared.mdk`

What the test files of the project share. It imports no module of `x509/lib`
either, only the stdlib, `xcrypto.testkit.wycheproof` and
`xcrypto.testkit.timing`. `expectLinear build read answer smallN` builds an
input of `smallN` and one of `4 * smallN`, reads each, the fastest of five
runs, checks both answers, and holds the large input to under 10 times the
time of the small one; every `scaling:` row calls it. `digest` is a length and
a hash, for comparing a 1 MiB `Bytes` without `Debug`, which is quadratic.

### `x509/test/boundary_test.mdk`

The test imports `x509Boundary`, the registered instance of the checker for this
project, from `xcrypto/testkit/boundary.mdk`: `lib` is a pure directory that
may load the stdlib, `x509/lib`, `xcrypto/lib` and `xcrypto/vartime`, and is
fenced off from `testkit`. Its real-tree test holds that `x509/lib`
holds exactly the modules the test lists, that the checker scans that many, and
that it finds nothing. What the checker judges (the closed import world, the
host labels a pure module may name, the interfaces it may implement, no `test`
or `prop` in it) is described in `xcrypto/README.md`, "What the checker is".
It is judged for `x509/lib` by the same code as for `xcrypto/lib`.

## The project boundary

`x509/lib/` may load the stdlib, `x509/lib/`, `xcrypto/lib/` and
`xcrypto/vartime/`, and may spell an import of the last two as
`xcrypto.lib.<module>` and `xcrypto.vartime.<module>`. It may not load
`xcrypto/testkit/` or any `x509/testkit/` file. No `lib/` module imports
`xcrypto` yet: the four modules import only the stdlib and `x509/lib/`, so
the keys leave `x509` as bytes (`RsaKey`, `EcKey`) and `algorithms_test.mdk`
shows that `xcrypto` accepts them.

`x509/test/boundary_test.mdk` runs `x509Boundary`, the registered instance of
the boundary checker of `xcrypto/testkit/boundary.mdk`, through
`checkBoundary`. `lib` is a pure directory, fenced off from `testkit`, and its
deps row names `(xcrypto, lib)` and `(xcrypto, vartime)`. Because a deps row
names `xcrypto`, the check also runs `xcryptoBoundary` over `xcrypto/`, its
findings are reported as `x509`'s with the prefix `dependency xcrypto: `, and
`x509/medaka.toml` must declare `xcrypto = "../xcrypto"`. No `medaka.toml` may
sit below `x509/`: the checker refuses one by its name in any ASCII letter case
or with U+212A for the `k`, and one whose directory the filesystem resolves to
`medaka.toml` under any other spelling. The rules, the refusal classes C1 to C8
and what is not claimed are in `xcrypto/README.md`, "What the checker is".

The real-tree test, "real tree: x509/lib holds exactly the named modules, all
scanned, no findings", holds that `x509/lib` holds exactly the modules its
`expectedLib` lists, that the checker scans that many and finds nothing. The
scratch tests build a project named `x509` inside `MEDAKA_ROOT`: "scratch: lib
modules importing xcrypto.vartime.nat and xcrypto.lib.hkdf are clean" and
"scratch: a lib module importing xcrypto's test kit, and one that prints, are
each found, and nothing else". Because no real `lib/` module imports a
dependency, only the scratch tests and the matrix of
`xcrypto/test/boundary_deps_test.mdk` exercise the deps row.

## Claims ledger

One row per claim a test holds. The test file is where it is checked (the
quoted words are the start of a test's title, and `--filter` takes them). The
control is a change made to a copy of the code, which turns the test red, on
the named input. A claim with no row below is not made, and the claims that no
change turns red, and the parts of a claim that no named control holds, are in
"What is not claimed". The prefix of a label is what it is a control of:

- `X-M<n>`, `W<n>`, `O<n>` and `T1`: `lib/der.mdk`, graded by `der_test.mdk`
  (and, for `W<n>`, by `certificate_test.mdk`): `W<n>` are `wellFormed`'s,
  `O<n>` the OID text and the first subidentifier's;
  `PE-M<n>`: `lib/parse_error.mdk`; `U<n>`: the offsets of `lib/algorithms.mdk`;
- `A-M<n>`: `lib/algorithms.mdk`, graded by `algorithms_test.mdk`, except
  `A-M13`, `A-M16` and `A-M17`, which change the test's own suites or filters,
  and `A-M14`, which changes the builder's OID encoder; `B<n>`, with
  no `M`, also changes `lib/algorithms.mdk` (a different set of changes from
  `A-M<n>`, not the boundary);
- `C-M<n>` and `E<n>`: `lib/certificate.mdk`, graded by `certificate_test.mdk`;
- `K<n>`: `testkit/build.mdk`, graded by `build_test.mdk`;
- `S<n>`: `testkit/shared.mdk`, graded by `shared_test.mdk`;
- `B-M<n>`: the boundary test (`x509/test/boundary_test.mdk`).

A number after a prefix is only a name in this ledger. These controls were run
against the current `x509/` and seen red: those of `lib/der.mdk` (`X-M`, `W`,
`O`, `T1`), `PE-M4`, `U1` to `U3`, `S1` to `S8`, `K33`, `A-M3`, `A-M5`,
`A-M10`, `A-M12`, `A-M13`, `A-M14`, `A-M15`, `A-M16`, `A-M17` and `B19`. Every
other control (the `C-M`, `E` and `K1` to `K32` ones, the other `A-M` and `B`
ones, `PE-M1` to `PE-M2` and `B-M`) was seen red when added, against an earlier
version of its test, and has not been run on the current tree: for those rows
the control is a past observation, and the row claims only that the test passes
now. Where a row names a time (a ratio or seconds), it was measured once on a
shared box and no test holds the figure; the test holds the bound of 10 times.

| Claim | Test file | Control that reds |
|---|---|---|
| Every `ParseError` constructor has its text pinned. | `parse_error_test.mdk` "every constructor's text is pinned" | PE-M1: the text of one constructor changed (a word, a colon, a full stop), each of the nine tried alone: the test goes red each time. |
| `errorOffset` is each constructor's first payload. | `parse_error_test.mdk` "errorOffset is each constructor's first payload" | PE-M2: one arm of `errorOffset` returns 0, each of the nine tried alone: the test goes red each time (for `Duplicate`, `expected [1, 2, ..., 9] but got [1, 2, 3, 4, 5, 6, 7, 0, 9]`). |
| `byteHex` writes a byte as two lowercase hex digits. | `parse_error_test.mdk` "byteHex is two lowercase hex digits of a byte" | PE-M4 (`byteHex` writes the decimal): the test goes red (`expected "00" but got "0"`); the `UnexpectedTag` text row of the first test goes red with it. |
| A tag in the high-tag-number form is `HighTagNumber`. | `der_test.mdk` "domain: element refuses a truncated input" | X-M11: the form read as a tag: `1f 01 00` goes red (`expected Err (HighTagNumber 0) but got Ok`). |
| A tag compares class, constructed bit and number: `24 00` is not the primitive OCTET STRING tag `04`. | `der_test.mdk` "domain: expect compares the whole tag" | X-M10: `expect` compares the tag number only: `24 00` against `octetStringTag` goes red. |
| The indefinite form, a long form with a leading zero byte and a long form below 128 are `ForbiddenLength`. | `der_test.mdk` "domain: element refuses a truncated input" | X-M1 (leading zero accepted): `30 82 00 85` + 133 bytes. X-M2 (below 128 accepted): `30 81 05` + 5 bytes. X-M3 (indefinite read to the end of the window): `30 80 02 01 05 00 00`. Each goes red. |
| A long form of more than four length bytes is refused before any byte of it is accumulated: 2^63 - 1, 2^64 - 1, 2^64 and 127 length bytes are errors, not a panic. | `der_test.mdk` "domain: element refuses length fields of 2^63 - 1" and "domain: element refuses a truncated input" | X-M4 (no bound on the count of length bytes): `30 88 7f ff ff ff ff ff ff ff` and `30 89 01` + 8 zero bytes abort the test run with `E-INT-OVERFLOW`. |
| A length or content that runs past its window is `Truncated`. | `der_test.mdk` "domain: element refuses a truncated input" | X-M5 (the content length not checked against the window): `30 05 01` goes red (`expected Err (Truncated 2 "the content") but got Ok ..`). |
| An INTEGER's content is non-empty. | `der_test.mdk` "domain: integer is non-empty and minimal" | X-M21 (the empty check removed): the empty content goes red (`expected Err (BadContent 0 "INTEGER" "empty") but got Ok`). |
| An INTEGER has no redundant leading byte. | `der_test.mdk` "domain: integer is non-empty and minimal" | X-M6 (a non-minimal INTEGER accepted): `00 7f` goes red. X-M6 with only the `ff` case removed: `ff 80` goes red. |
| `unsigned` refuses a negative INTEGER and drops the sign byte; zero is the empty `Bytes`. | `der_test.mdk` "domain: integer is non-empty and minimal" | X-M16 (a negative accepted): `unsigned` of `80` goes red. X-M25 (the sign byte kept): `unsigned` of `00 80` goes red (`got Bytes "0080"`). |
| `smallInteger` reads at most seven content bytes; eight are refused without a panic. | `der_test.mdk` "domain: integer is non-empty and minimal" | X-M17 (the limit raised to eight): the eight-byte row aborts with `E-INT-OVERFLOW`. |
| BOOLEAN is `00` or `ff`; `01` is refused. | `der_test.mdk` "domain: boolean takes one byte" | X-M7 (any non-zero byte TRUE): `01` goes red. |
| A BOOLEAN of a length other than one is refused. | `der_test.mdk` "domain: boolean takes one byte" | X-M22 (the length check removed): the test aborts with `E-INDEX-OOB`. |
| NULL is empty. | `der_test.mdk` "domain: null is empty" | X-M23 (any content accepted): `00` goes red. |
| An OID subidentifier has no leading `80` byte, and the content ends at a subidentifier's end. | `der_test.mdk` "domain: oid takes minimal subidentifiers" | X-M9: `2a 80 01` (a leading `80` accepted) and `2a 86` (ending inside an arc accepted) go red. |
| An empty OID is refused. | `der_test.mdk` "domain: oid takes minimal subidentifiers" | X-M24 (the empty check removed): the empty content goes red. |
| `oidOf` encodes arcs as X.690 § 8.19 does: `[2, 999, 3]` is `88 37 03`. | `der_test.mdk` "domain: oidOf encodes arcs" and "vendored: oidOf of rsaEncryption's arcs" | X-M32 (the first arc times 41 for 40): the `[2, 999, 3]` row goes red (`expected Oid (Bytes "883703") but got Oid (Bytes "883903")`). |
| `oidOf` refuses a second arc of 40 or more under a first arc of 0 or 1. | `der_test.mdk` "domain: oidOf encodes arcs" | O6 (the limit 41): `[1, 40]` goes red (`expected None but got Some (Oid (Bytes "50"))`). |
| `oidText` renders an arc in decimal while it fits an `Int` (below 2^62), and in hex past that, with no overflow. | `der_test.mdk` "domain: oidText renders an arc in decimal while it fits an Int" | O1 (a nine-byte arc rendered in hex): `1.2.72057594037927936` goes red (`got "1.2.0x100000000000000"`). X-M19 (the decimal limit raised to 40 bytes): the test aborts with `E-INT-OVERFLOW`. |
| The first subidentifier is 40 times the first arc plus the second, and `oidOf` and `oidText` agree at each boundary (0.39, 1.0, 1.39, 2.0, and a second arc that reaches 2^62). | `der_test.mdk` "domain: the first subidentifier holds 40 times the first arc plus the second" | O2 (the boundary 39): `[0, 39]` goes red (`got Some "1.-1"`). O3 (the boundary 81): `2.0` goes red (`got Ok "1.40"`). O4 (a nine-byte first subidentifier at 2^62 compared with `<=`) and O5 (the nine-byte limit on its first byte moved by one) abort with `E-INT-OVERFLOW`. |
| A BIT STRING has 0 to 7 unused bits, and its unused bits are zero. | `der_test.mdk` "domain: bitString takes 0 to 7 unused bits" | X-M8: `01 01` (padding bit set accepted) and `08 00` (eight unused bits accepted) go red. |
| `octets` refuses a BIT STRING with unused bits. | `der_test.mdk` "domain: bitString takes 0 to 7 unused bits" | X-M26 (the check removed): `octets` of `01 aa` goes red. |
| `optional` reads an element only under a matching tag, and a malformed element under a matching tag is refused. | `der_test.mdk` "domain: expect compares the whole tag" | X-M27 (the tag test removed): `optional [0]` on `02 01 00` goes red. X-M28 (a malformed element read as `None`): `optional [0]` on `a0 05 02 01` goes red. |
| `finish` refuses a window with a byte left. | `der_test.mdk` "domain: expect compares the whole tag" | X-M12 (`finish` a no-op): `finish` on `00` goes red. |
| UTCTime: YY 50 to 99 is 19YY, and 00 to 49 is 20YY. | `der_test.mdk` "domain: utcTime reads YYMMDDHHMMSSZ" | X-M13: the window off by one both ways: `500101000000Z` (read as 2050) and `491231235959Z` (read as 1949) go red. |
| The calendar: the century rule of the leap year, and the days of each month. | `der_test.mdk` "domain: generalizedTime reads" and "domain: utcTime reads YYMMDDHHMMSSZ" | X-M14: every year divisible by 4 a leap year (`19000229000000Z` goes red) and April given 31 days (`0431` goes red). |
| A time ends in `Z`; a lowercase `z` is refused. | `der_test.mdk` "domain: utcTime reads YYMMDDHHMMSSZ" | X-M29 (the check removed): `250101000000z` goes red. |
| A time has exactly the digits of its form; a second of 60 is refused. | `der_test.mdk` "domain: utcTime reads YYMMDDHHMMSSZ" | X-M30 (the length check removed): the test aborts with `E-INDEX-OOB`. X-M31 (seconds to 60): the second-60 row goes red. |
| `time` reads UTCTime (tag number 23, identifier byte `17`) and GeneralizedTime (tag number 24, byte `18`) by the element's tag, and refuses another tag. | `der_test.mdk` "domain: time reads either type" | X-M18 (any other tag read as GeneralizedTime): the constructed UTCTime `37` goes red (`UnexpectedTag` expected, `BadContent` got). T1 (UTCTime recognised by its tag number alone): the same row goes red (`got Ok (DateTime ..)`). |
| `windowOffset` is the window's start in the input. | `der_test.mdk` "domain: an element's encoding and content are windows" | X-M20 (`windowOffset` returns 0): the row goes red (`expected (Bytes "020105", 2) but got (Bytes "020105", 0)`). |
| Reading a SEQUENCE of 2^k INTEGERs element by element is linear: four times the elements cost under ten times. | `der_test.mdk` "scaling: a SEQUENCE of 2^k INTEGERs read element by element" | X-M15 (the rest of the window copied for each element read): the row goes red (`expected 64.6 < 39.2`, 3.9 s against 64.6 s, a ratio of 16.5; one run of the mutant). |
| The OID constants of `lib/algorithms.mdk` and the builder's encoder equal the OIDs inside the vendored keys. | `algorithms_test.mdk` "vendored: every SPKI of the RSA, P-256 and P-384 groups" | B19 (the last arc of `rsaEncryption` changed): the base row, the vendored RSA findings and the scaling row go red (`Unsupported .. "the public key algorithm 1.2.840.113549.1.1.1"`). A-M5 (the two curve OIDs swapped) goes red on the base P-256 row and on the vendored EC findings. A-M15 (the last arc of `idEcPublicKey` changed, `1.2.840.10045.2.2`): the vendored test goes red, and so does the EC test of the first vendored keys (`the base P-256 key: expected Ok (EcKey ..) but got Err (Unsupported 2 "the public key algorithm 1.2.840.10045.2.1")`). A-M14 (the builder encodes the first subidentifier as `first * 41 + second`): every vendored group has the finding `the builder's bytes differ`. |
| Every vendored SPKI is read, and each parsed key equals its group's own fields: for RSA the modulus and exponent with the one leading `00` byte removed, for EC the curve and the uncompressed point. | `algorithms_test.mdk` "vendored: every SPKI of the RSA, P-256 and P-384 groups" | A-M3 (the sign byte kept): every RSA group has a finding `a field differs`. A-M5 (curve OIDs swapped): the P-256 groups have the same finding. A-M10 (the unused-bits byte kept in the point): the EC groups go red. |
| The RSA, P-256 and P-384 groups are counted from the vendored data, and each count is non-zero, so the findings are not read over an empty list. | `algorithms_test.mdk` "vendored: every SPKI of the RSA, P-256 and P-384 groups" | A-M13 (the RSA suites named by a prefix that matches no file), A-M16 (the P-256 filter changed to a curve name that matches no key) and A-M17 (the same for P-384): each goes red on its own count (`expected values to differ but both were 0`, member 2 of 7 for A-M16 and member 3 of 7 for A-M17). A-M3 prints one finding per RSA group, each prefixed with its place in the list. |
| `xcrypto` accepts each parsed key: `publicKeyFromParts` for RSA, `pointFromSec1` for EC. | `algorithms_test.mdk` "vendored: every SPKI of the RSA, P-256 and P-384 groups" | A-M10 (EC): each group has a finding `xcrypto refuses it`. A-M12 (the modulus and exponent swapped, RSA): each RSA group has a finding `xcrypto refuses it: an RSA modulus in bits 17 is outside 2048 to 8192` (or `bits 2`). |
| RSA parameters are exactly `05 00`: absent parameters and `05 01 00` are refused. | `algorithms_test.mdk` "domain: an RSA key is read as unsigned bytes" and "vendored: the domain rows of an RSA SPKI" | A-M1 (absent parameters accepted): the parameters-absent row goes red. A-M2 (the parameters checked by tag only): `05 01 00` goes red. |
| The `RSAPublicKey` is a SEQUENCE of exactly two INTEGERs with nothing after the SEQUENCE: a third INTEGER and trailing bytes are refused, and so is a negative modulus or exponent. | `algorithms_test.mdk` "domain: an RSA key is read as unsigned bytes" | A-M4 (a negative modulus read as its magnitude): `02 .. 80 ..` goes red. B1 (a third INTEGER accepted), B2 (trailing bytes after the SEQUENCE accepted) and B3 (a negative exponent accepted) go red on their rows. |
| A modulus of zero is read; `xcrypto` refuses it. | `algorithms_test.mdk` "domain: an RSA key is read as unsigned bytes" | B13 (a zero modulus refused): the row goes red. |
| An EC key's parameters are exactly one OID, `secp256r1` or `secp384r1`: another curve, a SEQUENCE and absent parameters are refused. | `algorithms_test.mdk` "domain: an EC key is read as its curve and point" | A-M6 (an unknown curve read as P-256): the P-521 row `1.3.132.0.35` goes red. A-M7 (any parameters that parse read as a curve): `30 03 02 01 01` goes red, by its pinned text. B4 (absent parameters accepted) goes red. |
| An EC key's point is the BIT STRING's bytes, passed through: an empty point is read, and `xcrypto` refuses it. | `algorithms_test.mdk` "domain: an EC key is read as its curve and point" | B12 (an empty point refused): the row goes red. A-M10: the point would start `00 04`. |
| An Ed25519 public key is refused with the OID named. | `algorithms_test.mdk` "domain: an EC key is read as its curve and point" | B5 (any other algorithm routed to the RSA reader): the Ed25519 row goes red, by its pinned text. |
| An SPKI is one SEQUENCE of an identifier and a BIT STRING with no unused bits, and nothing after it. | `algorithms_test.mdk` "domain: an SPKI is one SEQUENCE" | B9 (unused bits accepted): the one-unused-bit row goes red. B8 (an element after the BIT STRING accepted): that row goes red. A-M11 (`spkiFromDer` ignoring trailing bytes): one trailing byte goes red. |
| An AlgorithmIdentifier is a SEQUENCE of an OID and at most one more element, with nothing after; its `parameters` and `encoding` are the encodings of the parameters element and of the SEQUENCE. | `algorithms_test.mdk` "domain: an AlgorithmIdentifier is a SEQUENCE" | B7 (the trailing check dropped): three elements goes red. B14 (the SEQUENCE tag unchecked): an OCTET STRING there goes red. B21 (`encoding` the content window) and B20 (the SPKI's `encoding` the content window) go red. |
| The parameter rules of the six signature schemes: ECDSA takes no parameters and refuses `05 00`; PKCS #1 v1.5 takes NULL or none and refuses `05 01 00`. SHA-256 with PKCS #1 is read as SHA-256, not SHA-384. | `algorithms_test.mdk` "domain: each signature identifier is read" | A-M8 (ECDSA with `05 00` accepted): that row goes red. A-M9 (PKCS #1 refused without parameters): `1.2.840.113549.1.1.11` with none goes red. B17 (PKCS #1 with `05 01 00` accepted) goes red. B18 (SHA-256 mapped to SHA-384) goes red; it is the one mapping of an OID to its scheme that has a control. |
| A `sha1WithRSAEncryption` signature identifier is refused with the OID named. | `algorithms_test.mdk` "domain: each signature identifier is read" | B6 (an unknown OID mapped to a scheme): `sha1WithRSAEncryption` goes red. |
| Each function of the builder writes the bytes X.690 and RFC 5280 give. | `build_test.mdk`, one test per function | K1 to K32, one change per function (for example K1: `lengthField 128` gives `80`, not `81 80`; K5: the sign guard `>` for `>=`, so `0x80` loses its zero byte; K10: an OID without continuation bits, `1.2.840` gives `2a 06 48`; K18: `booleanOf True` writes `01`; K32: `nestedSequences` one level short). Each goes red on its named row. K33 (`oidChecked` accepts arcs that no OID has): the `no arcs` row goes red (`expected Err "no OBJECT IDENTIFIER has the arcs []" but got Ok (Bytes "")`). |
| `wellFormed` refuses end-of-contents: a universal tag number 0, and not a context-specific `[0]`. | `der_test.mdk` "domain: wellFormed refuses what BER allows" and "domain: wellFormed takes the values listed here" | W3 (the check removed): `00 00` goes red (`expected Err (BadContent 0 "element" "the end-of-contents tag, which DER does not use") but got Ok ()`). W17 (the class test removed, so a tag number 0 of any class is end-of-contents): the second test goes red (`a context-specific constructed [0] of one UTF8String: expected Ok () but got Err (BadContent 0 "element" "the end-of-contents tag, which DER does not use")`); a test reports its first failing row, and the `80 00` row follows that one. |
| `wellFormed` refuses a constructed universal type other than SEQUENCE and SET: a constructed UTF8String of characters (`2c 0f`). | `der_test.mdk` "domain: wellFormed refuses what BER allows" | W4 (the check removed): `2c 0f` goes red (`got Err (Truncated 4 "the content")`, the pinned class is `BadContent`). |
| `wellFormed` refuses a primitive universal type that DER encodes only constructed: SEQUENCE (`10 00`), SET (`11 00`), CHARACTER STRING (`1d 01 61`), EXTERNAL (`08 00`) and EMBEDDED PDV (`0b 00`). | `der_test.mdk` "domain: wellFormed refuses what BER allows" | W13 (the check removed): `10 00` goes red (`expected Err (BadContent 0 "element" "a primitive universal type that is always constructed (X.690 § 8.9.1, § 8.12.1)") but got Ok ()`). W14 (each of the five type numbers removed from the list, alone): that type's own row goes red, five runs. |
| `wellFormed` reads a primitive universal element by its type's content reader: BOOLEAN, INTEGER, BIT STRING, NULL, OBJECT IDENTIFIER and UTCTime are refused when malformed, each at its content. | `der_test.mdk` "domain: wellFormed refuses what BER allows" | W6 (BOOLEAN), W7 (INTEGER `02 02 00 01`), W8 (BIT STRING of one unused bit and no byte), W9 (NULL holding a byte), W10 (OBJECT IDENTIFIER `06 03 2a 80 01`), W11 (UTCTime of month 13): each removed alone, that row goes red (`got Ok ()`). |
| `wellFormed` reads the content of a constructed element as elements to its end: a primitive SEQUENCE inside a SEQUENCE is refused at its own offset, and a context-specific `[12]` holding bytes that are not elements is `Truncated`. | `der_test.mdk` "domain: wellFormed refuses what BER allows" | W5 (the content not read): the primitive-SEQUENCE-inside-a-SEQUENCE row goes red in `der_test.mdk`, and the `ac 04` row in `certificate_test.mdk` (`expected Err (Truncated 44 "the content") but got Ok ()`). |
| A child element is read inside its parent's content window, and never past it: `04 02 01` and `30 03 04 02 01 05` are `Truncated`. | `der_test.mdk` "domain: element refuses a content that runs one byte past the window it is read from" and "domain: wellFormed refuses what BER allows" | W12 (the content length checked against one byte more than the window): `04 02 01`, `30 03 04 02 01 05` and a child that ends one byte past its parent go red (`got Ok ..`). |
| `wellFormed` reads 16 levels and refuses the 17th as `Unsupported` at its own offset, for 17 nested SEQUENCEs and for a 10^5-deep value alike. | `der_test.mdk` "domain: wellFormed reads 16 nested levels" and "large: wellFormed refuses a 10^5-deep value" | W16 (the bound 15): the 16-level row goes red (`expected Ok () but got Err (Unsupported 30 "an element nested deeper than 15 levels")`). W2 (the bound removed): the 17-level row and the 10^5-deep row go red (`expected Err (Unsupported 32 "an element nested deeper than 16 levels") but got Ok ()`). The unbounded reader returns `Ok ()` for the 10^5-deep value, so that row is red by the missing refusal, not by a crash. |
| `wellFormed` is linear: a SEQUENCE of 4 times the INTEGERs costs under 10 times. | `der_test.mdk` "scaling: wellFormed over a SEQUENCE of 2^k INTEGERs" | W15 (the rest of the window copied for each child): the row goes red (`expected 85.88 < 75.98`, a ratio of 11.3 over one run of the mutant, whose small size alone took 7.6 s). |
| A Name attribute's value is read by `wellFormed`: a constructed UTF8String (`2c 0f`), a BOOLEAN `01`, an INTEGER `02 02 00 01`, an OBJECT IDENTIFIER `06 03 2a 80 01`, `00 00`, a context-specific `[12]` whose content is not elements (`ac 04`), and a primitive SEQUENCE, SET or CHARACTER STRING (`10 00`, `11 00`, `1d 01 61`) are each refused as `BadContent` at the value's offset. | `certificate_test.mdk` "domain: a Name is read as encoded" and "vendored: the domain rows over the first vendored" | W1 (the call of `wellFormed` removed): the `2c 0f` row goes red (`expected Err (BadContent 40 "element" "a constructed universal type other than SEQUENCE and SET (X.690 § 10.2)") but got Ok ()`). W2, W3, W4, W5, W6, W7, W10, W13 and W14 each go red on their own row at this level (W14 for `11 00` and `1d 01 61`). |
| A Name attribute's value of 16 nested SEQUENCEs is read; one of 17, and one 10^5 deep, is refused as `Unsupported` at its 17th SEQUENCE, not at the value's offset. | `certificate_test.mdk` "domain: a Name is read as encoded" and "large: a 10^5-deep Name value" | W16: the 16-level row goes red (`expected Ok () but got Err (Unsupported 70 ..)`). W2: the 17-level row and the 10^5-deep row go red. |
| `publicKeyOf` and `signatureAlgorithmOf` refuse an algorithm, a curve or a parameter encoding at the offset of the identifier in the input it was read from: in an SPKI, after a NULL, and inside a certificate. | `algorithms_test.mdk` "domain: a refused signature identifier is refused at its own offset" and the RSA and EC rows of "domain: an RSA key" and "domain: an EC key", `certificate_test.mdk` "domain: a key of an unknown algorithm is read" and the `signatureAlgorithmOf` row of "domain: the outer signature algorithm" | U1 (every `Unsupported` at offset 0): the offset rows of `algorithms_test.mdk` go red (`expected Err (Unsupported 4 "the parameters, other than NULL, of 1.2.840.113549.1.1.1") but got Err (Unsupported 0 ..)`), and those of `certificate_test.mdk` (`expected Err (Unsupported 248 "the signature algorithm 1.3.101.112") but got Err (Unsupported 0 ..)`). |
| Two AlgorithmIdentifiers with the same parts are equal wherever they were read: an SPKI read alone and read inside a certificate. | `certificate_test.mdk` "domain: the base certificate parses to every part" | U2 (`Eq` also compares the offset): the row `publicKeyInfo is the SPKI read by lib.algorithms` goes red (the SPKI read alone has `offset = 2`). |
| A curve OID that is not a valid OBJECT IDENTIFIER is refused as `BadContent` at the byte of the input where it breaks (here `06 02 2a 86`, ending inside a subidentifier), an offset derived from the builder's layout. | `algorithms_test.mdk` "domain: an EC key is read as its curve and point" | U3 (the offset inside the parameters' copy returned): the row goes red (`expected Err (BadContent 16 "OBJECT IDENTIFIER" "ends inside a subidentifier") but got Err (BadContent 3 ..)`). |
| `digest` is the length and a hash of its bytes. | `shared_test.mdk` "domain: digest is the length and a hash" | S1 (the hash replaced by 0): the row goes red (`the hash is of the bytes: expected 0 but got 180884623740`). S8 (the length replaced by 0): the row goes red (`the length: expected 3 but got 0`). |
| `dt` is the date and time of its six fields in order. | `shared_test.mdk` "domain: dt is the date and time of its six fields" | S4 (month and day swapped): the test goes red. |
| `mebibyte` is 2^20. | `shared_test.mdk` "domain: mebibyte is 2^20" | S5 (2^20 + 1): the test goes red (`expected 1048576 but got 1048577`). |
| `firstPublicKey` is the key of the first group of its suite, not of another. | `shared_test.mdk` "vendored: firstPublicKey is the key of the suite's first group" | S3 (`firstGroup` returns the second group): the test goes red (`expected (294, ..) but got (292, ..)`). |
| `expectLinear` fails a reader whose cost grows with the square of its input, and one that answers wrongly, and passes one whose cost grows with its input. | `shared_test.mdk` "scaling: expectLinear passes a reader", "scaling: expectLinear fails a reader whose cost grows with the square" and "scaling: expectLinear fails a reader that answers wrongly" | S2 (the bound 10 raised to 10^6): the quadratic row goes red (`expected "Fail" but got "Pass"`). S7 (the bound 0.5, below what a linear reader's two sizes cost): the passing row goes red (`expected "Pass" but got "Fail"`). S6 (the answers not compared): the wrong-answer row goes red. |
| `Certificate.tbs` is the whole TBSCertificate encoding, tag and length included. | `certificate_test.mdk` "domain: the base certificate parses to every part" and "vendored: the domain rows over the first vendored" | C-M1 (`tbs` the content window): the `tbs` row goes red, in both tests. |
| `validity` is notBefore then notAfter, issuer and subject are not swapped, and an extension's `value` is the OCTET STRING's content. | `certificate_test.mdk` "domain: the base certificate parses to every part" | C-M10 (the two times swapped), C-M11 (issuer and subject swapped, two rows), C-M13 (`value` the OCTET STRING's encoding, two rows): each goes red on its named row. |
| Only v3 (`[0] INTEGER 2`) is read: an absent version, 0, 1 and 3 are `Unsupported`. | `certificate_test.mdk` "domain: the version is exactly INTEGER 2" | C-M2: the absent row (a v1 read), and each of `[0] INTEGER 0`, `1` and `3` (any version accepted), goes red alone. |
| `[0]` holds exactly one INTEGER. | `certificate_test.mdk` "domain: the version is exactly INTEGER 2" | E4 (the trailing check dropped): `[0]` holding two elements goes red. |
| Unique identifiers `[1]` and `[2]` are refused. | `certificate_test.mdk` "domain: unique identifiers" | C-M7 (skipped instead): `[1]` and `[2]` each go red. |
| An absent `[3]` field is the empty list of extensions. | `certificate_test.mdk` "domain: extensions are distinct" | C-M16 (an absent field refused): `extensions absent` goes red. |
| An empty Extensions SEQUENCE is refused; nothing follows the SEQUENCE inside `[3]`. | `certificate_test.mdk` "domain: extensions are distinct" | C-M6 (an empty SEQUENCE accepted): that row goes red. C-M18 (the trailing check dropped): `[3]` holding a SEQUENCE and a second element goes red. |
| Two extensions of one OID are `Duplicate`, with the dotted OID in the text. | `certificate_test.mdk` "domain: extensions are distinct" | C-M3 (the check removed): the two-extensions row goes red (`expected Err (Duplicate 224 "extension 2.5.29.19") but got Ok ()`). |
| The duplicate check is linear: four times the extensions (6250 to 25000, distinct OIDs) cost under ten times. | `certificate_test.mdk` "scaling: 4 times the extensions with distinct OIDs" | C-M8 (a `List` searched per extension): the row goes red, 1.92 s against 56.2 s, a ratio of 29.3, one run of a mutant that takes about eight minutes to fail. |
| `critical` absent is FALSE; `01 01 00` is read as FALSE; `01 01 01` is refused. | `certificate_test.mdk` "domain: extensions are distinct" | C-M14 (absent read as TRUE): the absent row goes red. C-M4 (an encoded FALSE refused): `01 01 00` goes red. E10 (any non-zero byte TRUE): `01 01 01` goes red. |
| An extension is exactly an OID, an optional BOOLEAN and an OCTET STRING: a fourth element and a value of another tag are refused. | `certificate_test.mdk` "domain: extensions are distinct" | E5 (the trailing check dropped): the fourth element goes red. C-M15 (any element accepted as the value): the non-OCTET-STRING value goes red. |
| The outer signature algorithm is byte for byte the TBS's: a differing OID byte, and `05 00` in one and not the other, are `Mismatch` at the outer one. | `certificate_test.mdk` "domain: the outer signature algorithm is byte for byte" | C-M5 (the equality removed): all three rows go red. E11 (compared by OID only): the `05 00` row goes red. |
| The signatureValue is a BIT STRING with no unused bits. | `certificate_test.mdk` "domain: the signatureValue is a BIT STRING" | C-M12 (read through `bitString`, the unused bits kept): the one-unused-bit row goes red. |
| Nothing follows the Certificate, which has exactly three elements, nor the TBS's last field. | `certificate_test.mdk` "domain: the signatureValue is a BIT STRING" and "domain: nothing follows the TBS's last field" | E2 (the check after the outer SEQUENCE dropped): one byte after the Certificate. E3 (the check after the signature dropped): a fourth element. C-M9 (the check after the extensions dropped): one byte after the TBS's last field. Each goes red. |
| A Validity is exactly two times. | `certificate_test.mdk` "domain: nothing follows the TBS's last field" | E1 (the check after the second time dropped): a Validity of three times goes red. |
| An RDN is a non-empty SET, and an attribute is exactly a type and a value. | `certificate_test.mdk` "domain: a Name is read as encoded" | E7 (an empty RDN accepted): `31 00` goes red. E8 (the attribute's trailing check dropped): an attribute of three elements goes red. |
| The serial is kept as encoded (zero is `00`), and a non-minimal one is refused. | `certificate_test.mdk` "domain: the serial is read as encoded" | C-M17 (read as its magnitude): `serial zero` goes red. E6 (no INTEGER check): the non-minimal serial goes red. |
| `extensionNamed` finds an extension by its OID, and gives `None` when it is absent. | `certificate_test.mdk` "domain: extensionNamed finds an extension by OID" | E9 (always `None`): the first-extension row goes red. |
| `x509/lib` holds exactly the modules the boundary test lists, all scanned, and the `x509` instance finds nothing. | `boundary_test.mdk` "real tree" | B-M1: a module added to `lib/` that the list does not name, and a listed module missing from the tree, each go red. |
| Under the `x509` instance, a `lib/` module that imports `xcrypto.vartime.nat` and one that imports `xcrypto.lib.hkdf` are clean; a `lib/` module that imports a module of `xcrypto/testkit` is found, with the spelling, loaded-file and closure findings, and one that prints is found with the host-label finding, and nothing else. | `boundary_test.mdk` "scratch: lib modules importing xcrypto.vartime.nat and xcrypto.lib.hkdf are clean", "scratch: a lib module importing xcrypto's test kit, and one that prints, are each found, and nothing else" and "module list" | No mutant is recorded for these rows. "module list" holds both directions of B-M1 in a scratch tree. |

## What is not claimed

- **Constant time, or any timing property.** Everything the reader reads is
  public data, and every function is variable time. The scaling rows hold a
  ratio between two sizes of one input, which is a bound on growth on one box,
  not a bound on any time.
- **Security, validation, or audit by anyone else.** The reader judges the
  syntax of a certificate. It does not verify a signature, build a chain, check
  a validity period against a clock or decide whether a certificate may be
  trusted. No one outside the project has audited it.
- **Extension values.** An extension is `(OID, critical, value)` with the value
  as raw bytes. basicConstraints, keyUsage, extendedKeyUsage, subjectAltName,
  nameConstraints, the key identifiers and authorityInfoAccess are not decoded,
  and which extensions must be present or critical is not checked.
- **Name matching, path validation, trust stores, PEM.** None exists. A `Name`
  is its encoding and its RDNs; a value is checked as DER by `wellFormed` and
  kept as its tag and its content bytes, its string types' characters are not
  validated, and no comparison of two names is defined.
- **The profile rules that are policy, not syntax.** The reader keeps what the
  bytes say: a zero or negative serial, a serial of any length, an empty issuer
  or subject, a notBefore after a notAfter, UTCTime and GeneralizedTime in any
  year, any signature algorithm identifier inside the certificate (SHA-1 and
  MD5 included), and a SubjectPublicKeyInfo of any algorithm. RFC 5280's rule
  that UTCTime is used through 2049 is not enforced. The size of an RSA key is
  `xcrypto`'s to refuse.
- **Identifiers `publicKeyOf` and `signatureAlgorithmOf` refuse**, by name:
  RSASSA-PSS (its parameter encodings are not decoded), Ed25519, DSA, P-192,
  P-521, secp256k1, SHA-1 and MD5. They are `Unsupported`, with the OID named,
  and `certificateFromDer` itself does not refuse them.
- **SET OF order.** The elements of an RDN are read in the order they are
  encoded, and DER's sorted order is not checked. The reader has no check
  for it, so no change removes one, and `certificate_test.mdk` reads a
  multi-valued RDN out of order and gives it as encoded.
- **The `critical` FALSE relaxation.** An extension that encodes `critical` as
  FALSE is read as FALSE, although DER omits a default value. The row is
  claimed (C-M4); that this is the right call for a certificate in use is a
  judgment, not a test.
- **That a unique identifier is a defect.** `[1]` and `[2]` are refused; RFC
  5280 § 4.1.2.8 says a CA must not generate them and that an application
  should be able to parse them.
- **`x509/lib` importing `xcrypto`.** No `lib/` module does
  (`grep -n '^import xcrypto' x509/lib/*.mdk` prints nothing); the boundary
  checker allows `xcrypto/lib` and `xcrypto/vartime` there.
- **A real-world certificate corpus.** No certificate that a CA issued is in
  the tree. The tests use the vendored Wycheproof SPKIs (238) and certificates
  the builder makes from parts. x509-limbo is not vendored, and how it is
  carried is open.
- **Rows no change turns red.** Each of these passes, and no change made to
  a copy of the code turns it red, so none is held:
  - a 10^5-deep nesting read as one `element` and descended one level at a
    time with no stack growth (`der_test.mdk` "large: a 10^5-deep nesting",
    `certificate_test.mdk` "large: a 10^5-deep nesting where the TBS is due"):
    no recursive reader exists to remove, and a recursive one would overflow
    the row; a control would be a recursive variant of `element`;
  - that a 1 MiB INTEGER, a 1 MiB OID, a 1 MiB serial and 10^5 extensions are
    read (the `large:` rows): they complete, and hold no time;
  - that `oidText` is linear in an arc's length: the row renders a 1 MiB OID
    and no time is read; the rows hold that the result is total;
  - that a 1 MiB modulus is read in linear time (`algorithms_test.mdk`
    "scaling: a modulus 4 times as long") and a serial 4 times as long
    (`certificate_test.mdk` "scaling: a serial 4 times as long"): neither
    module has a per-element loop, so no mutant exists. Measured once for the
    modulus (1 MiB against 4 MiB): ratios of 4.3, 4.6 and 4.6, the small side
    about 10 ms; for the serial (4 MiB against 16 MiB): 4.2 and 4.0;
  - `windowBytes` and `derOf` as copies of exactly their window (`windowOffset`
    is held; the others are read in every other row, and no change to one is
    a named control);
  - the three four-byte length rows of the domain table (2^31, 2^31 - 1 and
    2^32 - 1): they use the check that `30 05 01` holds, and no control names
    them;
  - the arc lists `oidOf` refuses other than `[1, 40]` (`[]`, `[1]`, `[3, 1]`,
    `[0, -1]` and the rest): no change to the refusal is a named control (the
    encoding is held, and O6 holds `[1, 40]`);
  - that an AlgorithmIdentifier inside a certificate has nothing after its
    parameters, as a property of `certificateFromDer`: the check is
    `lib/algorithms.mdk`'s and is held there (B7), and no change to the
    certificate module removes it;
  - a Validity's two times of either encoding and in any order, an empty Name,
    a multi-valued RDN out of DER order, an empty signatureValue read as empty,
    a serial that is zero, negative, 21 bytes or 1 MiB, an unknown key
    algorithm in the SubjectPublicKeyInfo: each is read as encoded, so there is
    no check on it to remove. The module does refuse two neighbours of these,
    and no control is named for either: a Validity element that is not a time
    (`UnexpectedTag`, from `time`) and a signatureValue that is not a BIT STRING
    (`UnexpectedTag`). A non-minimal serial is refused too, and its row has a
    control;
  - what `wellFormed` accepts, none of it held because no stricter variant
    exists to compare with: a character string with a byte outside its
    alphabet (a PrintableString holding `@`, an IA5String holding `ff`, a
    BMPString of an odd length), a universal
    primitive type with no content reader here (OCTET STRING, ENUMERATED, REAL,
    ObjectDescriptor and the rest), an empty SEQUENCE or SET, a primitive
    element of another class, and a context-specific `[0]` with no content;
  - that a GeneralizedTime value is read by `generalizedTime` inside
    `wellFormed` (removing it turns no row red), and that a UTCTime value in a
    Name is refused at the certificate: `certificate_test.mdk` has no UTCTime
    value row, and W11 is held in `der_test.mdk` only;
  - the vendored rows rest on the vendored data (the command at the top counts
    its keys), and no test types a count of groups: each count is derived, and
    held to be non-zero (A-M13);
  - that the builder imports no module of `x509/lib`: read from its import
    list (`array`, `bytes`, `list` and `xcrypto.testkit.wycheproof` for
    `testkit/build.mdk`; the stdlib and `xcrypto.testkit.wycheproof` and
    `.timing` for `testkit/shared.mdk`), and no test checks it;
  - `firstGroup` of a suite that does not exist being an error, `shared_test.mdk`
    "vendored: firstGroup of a suite that does not exist is an error": the
    error is `loadSuite`'s, and no change to `shared.mdk` removes it.
- **Parts of a ledger claim that no named control holds.** The rows pass; no
  change to a copy of the code is named that turns each red, and a row's
  claim above is cut to what its controls hold. A control for each is one
  change to the module, the test to name the row it turns red:
  - an `RSAPublicKey` that is a single INTEGER, or that is not a SEQUENCE
    (`algorithms_test.mdk` "domain: an RSA key"; a change that reads the
    key's bytes without `expect sequenceTag`, or without the second INTEGER);
  - an EC key whose parameters are NULL (implicitCurve; the same test, the
    row `parameters 05 00 (implicitCurve)`);
  - a DSA public key refused with the OID named (the row `a DSA key,
    1.2.840.10040.4.1`; Ed25519 has the control B5);
  - each signature identifier's OID read as its scheme: the five mappings
    other than SHA-256 with PKCS #1 (ECDSA with SHA-256, SHA-384 and SHA-512;
    PKCS #1 with SHA-384 and SHA-512), each by one OID mapped to another
    scheme;
  - SHA-1 with ECDSA, MD5 with RSA, RSASSA-PSS and Ed25519 as signature
    identifiers refused with the OID named (the rows of the refused table;
    `sha1WithRSAEncryption` has the control B6), each by one OID added to the
    table of schemes;
  - the `x509` boundary instance finding nothing beyond the three expected
    findings of the scratch tree: a change that adds a spurious finding is not
    named;
  - a constructed EXTERNAL, EMBEDDED PDV or CHARACTER STRING (tag numbers 8,
    11, 29), which DER allows and `wellFormed` refuses (see `wellFormed`).
- **The domain tables beyond the ledger.** The test files hold more rows than
  the ledger names; a row the ledger does not name passes, and is not claimed
  separately.
- **Interpreter and native agree for every test.** The `domain:` rows of the
  three reader test files and of `shared_test.mdk`, and `build_test.mdk` and
  `parse_error_test.mdk` whole, run under both engines and pass. The
  `vendored:`, `large:` and `scaling:` rows and `boundary_test.mdk` run
  natively only (see "Running the tests"), so nothing here states how the
  interpreter reads a 1 MiB input.
- **Python's `cryptography` as the reference for a Name value.** Observed once
  outside the tree, and held by no test: it reads a value tagged UTCTime or
  GeneralizedTime as a string, so it accepts `17 01 41` and `18 04 32303233`,
  which `wellFormed` refuses. Whether a certificate that a CA issued holds
  such a value is not known here.
- **The stdlib's `Debug` of `Bytes`.** It is quadratic, and `expectEqual`
  renders both operands even when they are equal, so a 1 MiB `Bytes` compared
  with `expectEqual` did not finish in 200 s (one run, held by no test). The tests of 1 MiB
  values compare `digest`, a length and a hash, which is weaker than comparing
  the bytes.
- **Wall times, ratios and seconds.** Every figure of that kind in this README
  was measured once; no test holds one except the bound of 10 times of the
  scaling rows.
