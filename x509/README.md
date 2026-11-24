# x509/

A strict reader for X.509 v3 certificates and public keys, the five extensions
a TLS client needs, GeneralName, PEM certificate bundles, host-name matching
and name constraints, for a future TLS 1.3 client written in Medaka. It is a
separate project, outside the stdlib. The design, and the reasons for each
decision, are in [docs/design/TLS-DESIGN.md](../docs/design/TLS-DESIGN.md);
the sibling project whose verifiers will consume what this one reads is
[xcrypto/](../xcrypto/README.md).

## Status

Built, in `x509/lib/`:

- the DER envelope: a certificate (RFC 5280 § 4.1), a SubjectPublicKeyInfo and
  the algorithm identifiers, each input that breaks a rule named below refused
  with a typed `ParseError` that carries the byte offset where the rule broke;
- the extension decoders: basicConstraints, keyUsage, extendedKeyUsage,
  subjectAltName and nameConstraints, and GeneralName in all nine forms;
- PEM: RFC 7468 text read into DER certificates;
- host-name matching: a DNS name or an IP address, as text, matched against a
  certificate's subjectAltName under RFC 9525;
- name constraints: one certificate's names judged against one
  NameConstraints under RFC 5280 § 4.2.1.10, failing closed on the forms it
  does not process.

Not built: path building and validation, a validity check against a clock,
signature verification (`signatureAlgorithmOf` names a scheme and nothing
verifies one), and trust stores. These are the later parts of the design's
phase 3; the integration with TLS is phases 4 and 5.

Nothing here is a security claim. The reader is variable time, and every byte
it reads is public data. No claim of constant time is made for anything in
`x509/` (see "Not claimed"). `x509/lib/` does no IO and imports no `xcrypto`
module.

None of the tests below is enrolled in a CI gate, and `x509/` has no row in
`test/gates.toml` and no preflight mapping, so nothing runs them unless you
do. Each test file prints its own count of tests with `medaka test <file>`.
This README states no totals that command gives and no run time. The two
counts it writes are the data's, and no test types them:

```sh
cat xcrypto/test/vectors/wycheproof/rsa_*.json xcrypto/test/vectors/wycheproof/ecdsa_*.json | grep -c '"publicKeyDer"'   # 238 vendored keys
grep -c 'BEGIN CERTIFICATE' x509/test/vectors/ca-certificates.crt                                                       # 145 vendored roots
```

## Layout

| Path | Holds |
|---|---|
| `x509/medaka.toml` | the package `x509`, with a dependency on `../xcrypto` for the tests |
| `x509/lib/parse_error.mdk` | `ParseError`, the one error type of the readers, its `Display` and `errorOffset` |
| `x509/lib/der.mdk` | strict DER: windows over one input, tags, lengths, the content of BOOLEAN, INTEGER, BIT STRING, NULL, OBJECT IDENTIFIER, UTCTime and GeneralizedTime, and `wellFormed`, which checks a value of any type against the rules this module has |
| `x509/lib/algorithms.mdk` | AlgorithmIdentifier and SubjectPublicKeyInfo, and the meaning of the algorithms this client knows: RSA and EC public keys, six signature schemes |
| `x509/lib/certificate.mdk` | the certificate envelope: the TBSCertificate bytes, the fields in order, the extensions as identified raw values, and `readName` |
| `x509/lib/general_name.mdk` | GeneralName in its nine forms, and the IP address and range types the standard library lacks |
| `x509/lib/extensions.mdk` | the five extension values decoded, and `extensionsOf` over a certificate |
| `x509/lib/names.mdk` | reference identities, matching against a subjectAltName, and name constraints |
| `x509/lib/pem.mdk` | PEM text to blocks of bytes, and to DER certificates |
| `x509/testkit/build.mdk` | the tests' DER and OID builder: writes the bytes a reader is graded against, from parts a test chose |
| `x509/testkit/build_test.mdk` | one row group per builder function |
| `x509/testkit/shared.mdk` | what the test files share: `mebibyte`, `digest`, `dt`, `firstGroup`, `firstPublicKey` over the vendored suites, `recordedJson` and `recordedArray` over the recorded files, and `expectLinear`, the one scaling check |
| `x509/testkit/shared_test.mdk` | the shared helpers, each against the value it must give; `expectLinear` also against a quadratic reader and a wrong answer, which it must fail |
| `x509/testkit/gen/roots_expected.py` | the generator of `x509/test/recorded/roots.json` |
| `x509/testkit/gen/names_vectors.py` | the generator of `x509/test/recorded/names.json` |
| `x509/test/*_test.mdk` | a file per module of `lib/` (`parse_error`, `der`, `algorithms`, `certificate`, `extensions`, `names`, `pem`), `general_name` excepted, whose rows are in `extensions_test.mdk`; `roots_test.mdk` (the vendored roots), `vector_provenance_test.mdk` (the ledgers) and `boundary_test.mdk` (the `x509` instance of the boundary checker of `xcrypto.testkit.boundary`) |
| `x509/test/vectors/`, `x509/test/VECTORS.toml` | the vendored system bundle `ca-certificates.crt` and the MPL-2.0 text `LICENSE`, and their ledger |
| `x509/test/recorded/`, `x509/test/RECORDED.toml` | the generated `roots.json` and `names.json`, and their ledger |

`x509/lib/` imports only the stdlib and `x509/lib/` itself. The tests and the
test kit import `xcrypto`: its test kit (`xcrypto.testkit.wycheproof` in the
test files and `testkit/`, `.timing` in `testkit/shared.mdk`, `.boundary`,
`.scratch` and `.provenance` in the boundary and ledger tests) and, in
`algorithms_test.mdk`, `xcrypto.vartime.rsa`, `xcrypto.vartime.ec` and
`xcrypto.lib.refusal`, to show that each key `lib/algorithms.mdk` reads is one
`xcrypto` accepts.

## Running the tests

Run one by hand from the repository root, with `MEDAKA_ROOT` set to it:

```sh
MEDAKA_ROOT="$PWD" ./medaka test x509/test/der_test.mdk
```

The same form runs each test file in the layout. A test that reads a vendored
or recorded file, spawns `medaka` or times a run is native only: `medaka test`
binds no `readFile` under the interpreter, and the interpreter has no tail
calls. The rows that run under the interpreter are the ones whose title starts
`domain:`, and `--filter "domain:"` selects them. Those are the rows to run under the
interpreter too, by hand:

```sh
MEDAKA_ROOT="$PWD" ./medaka test --engines eval,native --filter "domain:" x509/test/names_test.mdk
```

The title prefixes are a convention of these files, and each `--filter` takes
the tests whose title contains it:

| `--filter` | Selects |
|---|---|
| `"domain:"` | the pure rows |
| `"vendored:"` | rows over vendored data: Wycheproof keys (`der`, `algorithms`, `certificate` and `shared` tests), the system roots (`roots_test.mdk`); native only |
| `"recorded:"` | rows over a recorded file (`names_test.mdk`); native only |
| `"large:"` | 1 MiB and 10^5-element inputs, and 2^12 names against 2^12 subtrees; native only |
| `"scaling:"` | the timing rows: the min of five runs at two sizes against a bound of 10 times; native only |
| `"real tree"`, `"module list"`, `"scratch:"` | `boundary_test.mdk`: the real-tree test and its controls; native only |
| `"real tree"`, `"control:"` | `vector_provenance_test.mdk`: the ledgers and their controls; native only |

`boundary_test.mdk` also runs `xcrypto`'s check over its tree, which is why it
is the slowest file; the boundary files' walls are in `xcrypto/README.md`,
"Running the boundary tests".

The two generators are run by hand from the repository root and no test runs
either one (see "Not claimed"): `python3 -I x509/testkit/gen/roots_expected.py`
needs Python 3 with `cryptography`; `python3 -I x509/testkit/gen/names_vectors.py`
needs the same and the `openssl` binary. The versions that wrote the committed
files are in `x509/test/RECORDED.toml`.

## The modules

### `x509/lib/parse_error.mdk`

`ParseError` has nine constructors, one per class of refusal, so a caller or a
test branches on the constructor and never on the text. The first payload of
each is the byte offset where the rule broke, into the bytes the reader was
given; `errorOffset` returns it. Two refusals are numbered in other bytes: a
refused `RSAPublicKey` (any refusal in reading the key's bytes: a tag, a
negative INTEGER, a third INTEGER, bytes after the SEQUENCE) is at an offset
into the key's own bytes, which `SubjectPublicKeyInfo` keeps as `Bytes` (see
`lib/algorithms.mdk`, below), and a refused extension value is at an offset
into the value's bytes, which `Extension` keeps as `Bytes` (see
`lib/extensions.mdk`, below). The classes are `Truncated` (the input, or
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
`windowBytes` a copy of a window, the one way bytes leave a `Der`. `tagByte`
gives a tag's identifier byte and `tagHex` that byte as two hex digits.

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
by OID. Offsets are into the bytes passed to `certificateFromDer`. `readName`
reads one `Name` from a window, and is the one reader of a Name: the
directoryName of `lib/general_name.mdk` is read through it.

### `x509/lib/general_name.mdk`

`generalName` reads one GeneralName (RFC 5280 § 4.2.1.6) from a window, by its
context tag and with the tag's constructed bit the form's, and returns it with
the rest of the window; `generalNames` reads the names of a SEQUENCE's content window, which must hold at least one, to its end.
`GeneralName` has one constructor per form: `OtherName`, `Rfc822Name`,
`DnsName`, `X400Address`, `DirectoryName`, `EdiPartyName`, `Uri`, `IpName` and
`RegisteredId`. The three IA5String forms are checked to be ASCII and no other
syntax is read here. The values of the `ANY` positions (an otherName's value,
an x400Address, an ediPartyName) are checked by `wellFormed` and kept as
encoded; an `OtherName` keeps the encoding of its value, and the other two the
encoding of the whole GeneralName. `IpAddress` is 4 or 16 octets and `IpRange`
an address with a prefix length, read from the 8 or 32 octets of an iPAddress
in a name constraint: the address and then a mask that is a run of one bits and
then zero bits, with no address bit set under a zero mask bit. Both are
abstract, built only by `ipAddressOf` and `ipRangeOf`, because no type of the
standard library holds an IP address.

### `x509/lib/extensions.mdk`

Each of `basicConstraintsOf`, `keyUsageOf`, `extendedKeyUsageOf`,
`subjectAltNameOf` and `nameConstraintsOf` takes the bytes of one extension's
value, reads exactly one element of the type the extension defines, and refuses
anything after it. `extensionsOf` reads the five from a certificate, each at
most once, and leaves every other extension raw. `BasicConstraints` is `NotCa`
or `Ca` with an optional path length, so a path length without `cA` cannot be
written; `KeyUsage` is nine `Bool`s; `NameConstraints` is a permitted and an
excluded list of `Subtree`, which is an `IpSubtree` of an `IpRange` or a
`NameSubtree` of any other form. The rules, each with its RFC 5280 section, are
in the module doc. Where the standard leaves a choice, the reader reads what is
encoded: a `cA` encoded as FALSE, a subtree `minimum` encoded as 0, trailing
zero bits of a keyUsage and a keyUsage combination the standard leaves
undefined are read as encoded; a `maximum`, a keyUsage with no bit set, a bit
past `decipherOnly`, an empty SEQUENCE where SIZE (1..MAX) holds and a
nameConstraints with neither list are refused.

### `x509/lib/names.mdk`

`serverIdentity` reads the text a client was asked to reach as an IPv4 address
(four decimal octets, no leading zero), an IPv6 address (RFC 4291 § 2.2 text,
no zone, no brackets) or a DNS name (ASCII letters, digits and hyphens, labels
of 1 to 63 octets, at most 253 octets, no trailing dot, no underscore, a last
label that is not all digits), folded to lower case after the ASCII check, or
refuses it as `MalformedReference` with a `ReferenceFault`. `matchesIdentity` and `verifyServerName`
match it against a subjectAltName under RFC 9525 § 6.3: ASCII case-insensitive,
a wildcard only as the whole leftmost label, standing for one non-empty label
and needing two labels after it, a DNS reference meeting dNSNames only and an
IP reference iPAddresses only. `withinConstraints` judges one certificate's
names (its subjectAltName entries, its subject when that is not empty and the
emailAddress attributes of the subject) against one `NameConstraints`. A
dNSName is within a constraint when the constraint's labels end its own, and
the empty constraint holds every name; an iPAddress is within a range of its
own family; a wildcard name is judged by every name it can stand for. Every
refusal is a `NameRefusal`; its payload names the name, constraint, form or
count at fault, and `NoSubjectAltName` carries none. The rules, each with its RFC clause, are in the module doc.

### `x509/lib/pem.mdk`

`pemBlocks` reads every block of a PEM text, whatever its label, as a
`PemBlock` of its label, the 1-based line of its BEGIN and its decoded bytes;
`certificatesFromPem` returns the bytes of each block, refusing a block of a
label other than `CERTIFICATE` and a text with no block. Text outside a block
is ignored. Inside a block every line holds only the base64 alphabet, the lines
are joined and decoded as one base64 text, and a block holds at least one line.
A refusal is a `PemError`, and every one but `NoCertificateBlock` carries the
line. The module reads text only and parses no certificate.

### `x509/test/vectors/`, `x509/test/recorded/`

`vectors/ca-certificates.crt` is the Debian `ca-certificates` bundle, vendored
whole so that no test reads `/etc/ssl`, with `vectors/LICENSE` the MPL-2.0 text;
`VECTORS.toml` holds the SHA-256 and size of both, and the package version.
`recorded/roots.json` is what Python `cryptography` decodes from each root of
that bundle, and `recorded/names.json` is signed certificates with the verdicts
of Python `cryptography`'s server verifier and of OpenSSL on them and the
verdict `lib/names.mdk` must give. `RECORDED.toml` holds the SHA-256 and size of
both files and names the generator, the tool versions and the licence.
`x509/test/vector_provenance_test.mdk` reads both ledgers through
`xcrypto.testkit.provenance.checkLedger`. In `names.json` a row whose expected
verdict differs from either checker carries an `rfc` field naming the rule that
decides it; derive the figures with
`python3 -I -c "import json; r=json.load(open('x509/test/recorded/names.json'))['rows']; print(len(r), sum(1 for x in r if x['rfc']))"`.

### `x509/testkit/build.mdk`

The builder writes the bytes a reader is graded against, so it imports no
module of `x509/lib`: it takes the stdlib and, for the minimal length field and
the bytes of a list, `xcrypto.testkit.wycheproof`. It builds one TLV or one
structure of RFC 5280 from parts the caller chose (lengths, INTEGERs, BIT
STRINGs, OIDs from their arcs by its own base-128 encoder, names, times,
extensions, the nine GeneralName forms, a subtree, the five extension values,
a `TbsParts` record, a whole certificate, `plainCertificateOf` for a v3
certificate of fixed fields holding the extensions given, a nesting of
SEQUENCEs), and builds no signature: a test starts from a vendored key's parts
or from a public byte pattern and rebuilds the structure with one part
changed. `oidChecked` answers `Err` for arcs that no OID has; `oidElement`
stops on them, because arcs a test types that no OID has are a fault of the
test.

### `x509/testkit/shared.mdk`

What the test files of the project share. It imports no module of `x509/lib`
either: the stdlib, `xcrypto.testkit.wycheproof` and `.timing`.
`expectLinear build read answer smallN` builds an input of `smallN` and one of
`4 * smallN`, reads each, the fastest of five runs, checks both answers, and
holds the large input to under 10 times the time of the small one; every
`scaling:` row calls it. `digest` is a length and a hash, for comparing a 1 MiB
`Bytes` without `Debug`, which is quadratic. `recordedJson` and `recordedArray`
read a file of `x509/test/recorded/` as parsed JSON and one array member of it.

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
`xcrypto` yet: they import only the stdlib and `x509/lib/`, so the keys leave
`x509` as bytes (`RsaKey`, `EcKey`) and `algorithms_test.mdk` shows that
`xcrypto` accepts them.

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

Because no real `lib/` module imports a dependency, only the scratch tests and
the matrix of `xcrypto/test/boundary_deps_test.mdk` exercise the deps row.

## Claims

One row per export group. The test is where it is checked: a file and words
from a test's title, which `--filter` takes. A row says its test passes over the
claim; the mutation controls that were run are not recorded in this file. A claim with no row is not made. Rows at the grain of an export
group state the rules the group's tests pin; the rules themselves are in each
module's doc.

| Group | Claim | Test |
|---|---|---|
| `lib/parse_error.mdk` | Every constructor has its text pinned; `errorOffset` is each constructor's first payload; `byteHex` writes two lowercase hex digits. | `parse_error_test.mdk`: "every constructor's text is pinned", "errorOffset is each constructor's first payload", "byteHex is two lowercase hex digits of a byte" |
| `lib/der.mdk`: elements | A tag in the high-tag-number form is `HighTagNumber`; a tag compares class, constructed bit and number; the indefinite form, a long form with a leading zero byte and a long form below 128 are `ForbiddenLength`; more than four length bytes are refused before any is accumulated, so length fields of 2^63 - 1, 2^64 - 1 and 2^64, and one of 127 length bytes, are errors, not a panic; a length or content past its window is `Truncated`; a child is read inside its parent's window; `windowOffset` is the window's start; `optional` reads only under a matching tag and `finish` refuses a byte left. | `der_test.mdk`: "domain: element refuses a truncated input", "domain: element refuses length fields of 2^63 - 1", "domain: element refuses a content that runs one byte past the window", "domain: an element's encoding and content are windows", "domain: expect compares the whole tag" |
| `lib/der.mdk`: content readers | BOOLEAN is `00` or `ff`; INTEGER is non-empty and minimal; `unsigned` refuses a negative INTEGER and drops the sign byte; `smallInteger` reads at most seven content bytes; NULL is empty; an OID has no leading `80` subidentifier and ends at a subidentifier's end; a BIT STRING has 0 to 7 unused bits, zero, and `octets` takes none. | `der_test.mdk`: "domain: boolean takes one byte", "domain: integer is non-empty and minimal", "domain: null is empty", "domain: oid takes minimal subidentifiers", "domain: bitString takes 0 to 7 unused bits" |
| `lib/der.mdk`: OIDs | `oidOf` encodes arcs as X.690 § 8.19 does and refuses what no OID has; `oidText` renders an arc in decimal while it fits an `Int` and in hex past that, with no overflow; the first subidentifier is 40 times the first arc plus the second, and `oidOf` and `oidText` agree at each boundary. | `der_test.mdk`: "domain: oidOf encodes arcs", "domain: oidText renders an arc in decimal", "domain: the first subidentifier holds 40 times", "vendored: oidOf of rsaEncryption's arcs" |
| `lib/der.mdk`: times | UTCTime is `YYMMDDHHMMSSZ` with 50 to 99 in the 1900s; GeneralizedTime is `YYYYMMDDHHMMSSZ`; both are held to the Gregorian calendar, a `Z` and a second below 60; `time` reads either by the element's tag and refuses another. | `der_test.mdk`: "domain: utcTime reads", "domain: generalizedTime reads", "domain: time reads either type" |
| `lib/der.mdk`: `wellFormed` | It refuses end-of-contents, a constructed universal type other than SEQUENCE and SET, a primitive universal type that is always constructed, a malformed BOOLEAN, INTEGER, BIT STRING, NULL, OID or UTCTime, and a constructed element whose content is not elements; it reads 16 levels and refuses the 17th as `Unsupported`, also for a value 10^5 deep. | `der_test.mdk`: "domain: wellFormed takes the values listed here", "domain: wellFormed refuses what BER allows", "domain: wellFormed reads 16 nested levels", "large: wellFormed refuses a 10^5-deep value" |
| `lib/der.mdk`: cost | Reading a SEQUENCE of 2^k INTEGERs element by element, and `wellFormed` over it, take under 10 times as long at 4 times the size. | `der_test.mdk`: "scaling: a SEQUENCE of 2^k INTEGERs read element by element", "scaling: wellFormed over a SEQUENCE of 2^k INTEGERs" |
| `lib/algorithms.mdk`: keys | An RSA key is `rsaEncryption` with parameters exactly `05 00` and one `RSAPublicKey` of two non-negative INTEGERs, read as unsigned bytes; an EC key has exactly one OID parameter, `secp256r1` or `secp384r1`, and its point is passed through; any other curve, parameter shape or key algorithm is refused, Ed25519 with its OID named. Every vendored SPKI is read as its group's own fields, accepted by `xcrypto`, and rebuilt byte for byte. | `algorithms_test.mdk`: "domain: an RSA key is read as unsigned bytes", "domain: an EC key is read as its curve and point", "vendored: every SPKI of the RSA, P-256 and P-384 groups" |
| `lib/algorithms.mdk`: identifiers | An AlgorithmIdentifier is a SEQUENCE of an OID and at most one more element, nothing after; an SPKI is a SEQUENCE of an identifier and a BIT STRING with no unused bits, nothing after; each of the six signature schemes is read with its parameter rule and every other identifier refused with its OID named; a refusal is at the identifier's offset in the input. | `algorithms_test.mdk`: "domain: an AlgorithmIdentifier is a SEQUENCE", "domain: an SPKI is one SEQUENCE", "domain: each signature identifier is read", "domain: a refused signature identifier is refused at its own offset" |
| `lib/algorithms.mdk`: cost | A modulus 4 times as long is read in under 10 times the time. | `algorithms_test.mdk`: "scaling: a modulus 4 times as long" |
| `lib/certificate.mdk`: fields | `tbs` is the whole TBSCertificate encoding; only v3 is read; unique identifiers are refused; the outer signature algorithm is byte for byte the TBS's, else `Mismatch`; the signatureValue is a BIT STRING with no unused bits; nothing follows the Certificate, the TBS's last field or a Validity's second time; a Name is read as encoded, an RDN is a non-empty SET and a value is read by `wellFormed`; a serial is kept as encoded and a non-minimal one refused; a key of an algorithm `lib/algorithms.mdk` does not take is read; two AlgorithmIdentifiers with the same parts are equal wherever read. | `certificate_test.mdk`: "domain: the base certificate parses to every part", "domain: the version is exactly INTEGER 2", "domain: unique identifiers", "domain: the outer signature algorithm is byte for byte", "domain: the signatureValue is a BIT STRING", "domain: nothing follows the TBS's last field", "domain: a Name is read as encoded", "domain: validity is two times", "domain: the serial is read as encoded", "domain: a key of an unknown algorithm is read" |
| `lib/certificate.mdk`: extensions | An absent `[3]` is no extensions; an empty SEQUENCE is refused; two extensions of one OID are `Duplicate`; `critical` absent or encoded `00` is FALSE, `ff` is TRUE and any other byte is refused; an extension is exactly an OID, an optional BOOLEAN and an OCTET STRING; `extensionNamed` finds an extension by OID; the duplicate check is linear. | `certificate_test.mdk`: "domain: extensions are distinct", "domain: extensionNamed finds an extension by OID", "scaling: 4 times the extensions with distinct OIDs" |
| `lib/general_name.mdk` | Each of the nine forms is read by its tag with the form's constructed bit, else `UnexpectedTag`; the IA5String forms refuse a byte of 0x80 or more; an iPAddress is 4 or 16 octets; an otherName, x400Address and ediPartyName whose `ANY` value is not DER are refused, to 16 levels; `generalNames` is non-empty and reads to the end of its window; an `IpRange` is a prefix mask with no host bit, of 8 or 32 octets. | `extensions_test.mdk`: "domain: subjectAltName and every GeneralName form", "domain: the builder's nine GeneralName forms read back", "domain: generalName and generalNames on a window", "domain: IP addresses of 4 and 16 octets, ranges of 8 and 32" |
| `lib/extensions.mdk`: basicConstraints | `cA` byte `01` is `BadContent`; a path length without `cA` TRUE is `BadContent`; a negative one, and one of more than seven bytes, are `Unsupported`; a byte or element after is `TrailingBytes`; a `cA` encoded FALSE is `NotCa`. | `extensions_test.mdk`: "domain: basicConstraints and the pathLenConstraint's size" |
| `lib/extensions.mdk`: keyUsage | The nine bits are read in RFC 5280's order; no bit set is `BadContent`; an unused bit set is `BadContent`; a bit past `decipherOnly` is `Unsupported`; trailing zero bits and `decipherOnly` without `keyAgreement` are read as encoded. | `extensions_test.mdk`: "domain: keyUsage and the bits past the ninth" |
| `lib/extensions.mdk`: extendedKeyUsage, subjectAltName | Each is a non-empty SEQUENCE, of OIDs and of GeneralNames; a non-OID in the first is `UnexpectedTag`; a repeated purpose is read. | `extensions_test.mdk`: "domain: extendedKeyUsage and the purposes", "domain: subjectAltName and every GeneralName form" |
| `lib/extensions.mdk`: nameConstraints | Neither list present, and an empty list, are `BadContent`; a `minimum` of 1 and any `maximum` are `BadContent`, a `minimum` of 0 is read as the default; an iPAddress subtree is an `IpRange` of 8 or 32 octets with a prefix mask and no host bit; the permitted list comes before the excluded; a directoryName and an IPv6 subtree are read. | `extensions_test.mdk`: "domain: nameConstraints and the subtree rules" |
| `lib/extensions.mdk`: `extensionsOf` | The wrong outer tag of any of the five is `UnexpectedTag`; `extensionsOf` decodes the five by OID, gives none for a certificate with none, ignores the rest whatever their value, and numbers a refusal in the value's bytes; the three subjectAltName shapes of the system roots, rebuilt by the builder, decode as the roots do; reading a SAN of 4 times the names takes under 10 times the time. | `extensions_test.mdk`: "domain: every value's outer tag", "domain: extensionsOf decodes the five by OID and numbers a refusal in the value", "domain: the three subjectAltName shapes of the system roots, rebuilt", "scaling: 4 times the names of a subjectAltName" |
| `lib/pem.mdk`: blocks | Each of an unterminated block, an END of another label, a BEGIN inside a block, a line that is not base64 (a header among them), base64 that does not decode and a block with no base64 line is refused with its line, beside the accepted text that differs by that rule; several blocks, any line width, a missing final line end and text outside a block are read; the lines of a block are joined whatever their width; every refusal has its text pinned (`NoCertificateBlock`'s in the row below). | `pem_test.mdk`: "domain: what the grammar reads", "domain: an unterminated block", "domain: an END whose label differs", "domain: a BEGIN inside a block", "domain: a line that is not base64", "domain: base64 that does not decode", "domain: a block with no base64", "domain: every refusal is described with its line", "domain: the bytes base64 encodes are the bytes of the block" |
| `lib/pem.mdk`: boundary lines and line ends | Spaces and tabs around a BEGIN or END line are read and anything else on the line is not; CR, LF and CRLF each end a line, CRLF as one. | `pem_test.mdk`: "domain: spaces and tabs around a boundary line are read, anything else is not", "domain: CR, LF and CRLF each end a line" |
| `lib/pem.mdk`: `certificatesFromPem` | A block of another label is `WrongLabel` and a text with no block is `NoCertificateBlock`, while `pemBlocks` of such a text is `Ok []`. | `pem_test.mdk`: "domain: certificatesFromPem refuses a block that is not a certificate", "domain: a text with no block is not a certificate" |
| `lib/pem.mdk`: cost | Reading 4 times the blocks, or the lines of one block, takes under 10 times as long. | `pem_test.mdk`: "scaling: 4 times the blocks and the lines of a block" |
| the vendored roots | The bundle gives as many DER certificates as `roots.json` has roots, each with its recorded SHA-256; every root is read by `certificateFromDer` and `extensionsOf`, its extension OIDs and criticality in encoded order are the recorded ones, and its basicConstraints, keyUsage (with the limit under "Not claimed") and subjectAltName equal what Python decoded; no vendored root holds an extendedKeyUsage or a nameConstraints, so those two decoders meet no real certificate. | `roots_test.mdk`: "vendored: the bundle gives as many certificates as roots.json has roots", "vendored: every root is read, and its extensions are the recorded OIDs", "vendored: every root's basicConstraints is the recorded one", "vendored: every root's keyUsage bits are the recorded ones", "vendored: every root's extendedKeyUsage and subjectAltName are the recorded ones" |
| the roots' renderer | The renderer of `roots_test.mdk` writes a dNSName, a URI, an iPAddress (4 and 16 octets) and a registeredID as the generator's schema has them, from one built certificate (see "Not claimed"). | `roots_test.mdk`: "domain: the forms no vendored root holds are rendered as the generator writes them" |
| `lib/names.mdk`: reference identities | A reference text is an IPv4 address, an IPv6 address or a DNS name as the module doc says, and each refusal (`NotAscii`, `TrailingDot`, `NameTooLong`, `EmptyLabel`, `LabelTooLong`, `BadCharacter`, `HyphenAtEdge`, `NumericLastLabel`, `NotIpv6`) is pinned beside its accepted neighbour; folding is after the ASCII check. | `names_test.mdk`: "domain: reference identities, each refusal beside its accepted neighbour" |
| `lib/names.mdk`: matching | Matching is over the subjectAltName only, ASCII case-insensitive; a wildcard is the whole leftmost label, stands for one non-empty label and needs two labels after it; a partial wildcard, a wildcard not leftmost, a presented name of bad syntax and a trailing dot never match; a DNS reference meets dNSNames only and an IP reference iPAddresses only; no subjectAltName is `NoSubjectAltName` and no matching entry `NoMatchingName`. | `names_test.mdk`: "domain: matching against a subjectAltName", "domain: verifyServerName reads the subjectAltName only" |
| `lib/names.mdk`: dNSName constraints | A name is within a constraint when the constraint's labels end its own, so `badexample.com` is `NotPermitted` under `example.com`; case is ignored; the empty constraint holds every name; a constraint that is not a DNS name (a leading dot, an empty label, a wildcard, an underscore, a trailing dot, a name over 253 octets, non-ASCII text, an all-digit last label) is `MalformedConstraint` when a dNSName is present; a dNSName of bad syntax under a dNSName constraint is `MalformedDnsName`; a wildcard name is judged by every name it stands for; the common name is never checked. | `names_test.mdk`: "domain: dNSName constraints" |
| `lib/names.mdk`: iPAddress constraints | An address is within a range of its own family sharing its prefix bits, at the edge of a /0, /25 and /32; an IPv6 address under only IPv4 ranges is `NotPermitted`; an IPv4 range excludes no IPv6 address. | `names_test.mdk`: "domain: iPAddress constraints" |
| `lib/names.mdk`: forms not processed | A constraint of another form refuses a certificate that holds a name of that form (a SAN entry; the subject, when non-empty, for directoryName; the subject's emailAddress for rfc822Name), as `UnprocessedConstraint`, and passes one that holds none; a hand-built iPAddress general-name subtree is `MalformedConstraint`. | `names_test.mdk`: "domain: name constraints of the forms not processed", "domain: a general-name subtree of the iPAddress form is refused" |
| `lib/names.mdk`: budget | 512 names against 512 subtrees are judged and 513 against 512 are `BudgetSpent`, the subject counting as a name; 2^12 names against 2^12 subtrees are refused. | `names_test.mdk`: "domain: the comparison budget", "large: 2^12 names against 2^12 subtrees are refused by the budget" |
| `lib/names.mdk`: refusal texts | Each `NameRefusal` and `ReferenceFault` has its text pinned. | `names_test.mdk`: "domain: every refusal's text" |
| generated certificates | Over every row of `names.json`, our verdict, from `certificateFromDer`, `extensionsOf` and then `verifyServerName`, `serverIdentity` or `withinConstraints`, is the row's `expected`; a row whose `expected` differs from either checker names its rule in `rfc`; the file holds rows of each kind. | `names_test.mdk`: "recorded: every row's certificates are read and our verdict is the expected one", "recorded: a row whose expected verdict differs from either checker cites its decision", "recorded: the file holds rows of each kind" |
| the ledgers | Each vendored file is its `VECTORS.toml` row and each generated file its `RECORDED.toml` row (SHA-256, bytes); a changed byte of the bundle is found as one finding. | `vector_provenance_test.mdk`: "real tree: every vendored file is its VECTORS.toml row", "real tree: every generated file is its RECORDED.toml row", "control: one byte changed in the copy of the bundle is found" |
| `testkit/build.mdk` | Each builder function writes the bytes X.690 and RFC 5280 give. | `testkit/build_test.mdk`: one test per function group, for example "the nine GeneralName forms are each a tag" |
| `testkit/shared.mdk` | `digest` is the length and a hash; `dt` is its six fields in order; `mebibyte` is 2^20; `firstPublicKey` is the first group's key; `recordedJson` and `recordedArray` read a recorded file and a missing file or key is an error; `expectLinear` fails a reader whose cost grows with the square and one that answers wrongly, and passes a linear one. | `testkit/shared_test.mdk`: "domain: digest is the length and a hash", "domain: dt is the date and time", "domain: mebibyte is 2^20", "vendored: firstPublicKey", "vendored: recordedJson", "vendored: recordedArray", "scaling: expectLinear fails a reader whose cost grows with the square", "scaling: expectLinear fails a reader that answers wrongly" |
| the boundary | `x509/lib` holds exactly the modules the test lists, all scanned, and the `x509` instance finds nothing; a lib module importing `xcrypto.vartime.nat` or `xcrypto.lib.hkdf` is clean; one importing an `xcrypto` test kit or printing is found. | `boundary_test.mdk`: "real tree: x509/lib holds exactly the named modules", "module list: an unlisted module added to lib", "scratch: lib modules importing xcrypto.vartime.nat and xcrypto.lib.hkdf are clean", "scratch: a lib module importing xcrypto's test kit" |

## Not claimed

- **Constant time, or any timing property.** Everything the reader reads is
  public data, and every function is variable time. The scaling rows hold a
  ratio between two sizes of one input, which is a bound on growth on one box,
  not a bound on any time.
- **Security, validation, or audit by anyone else.** The code judges the
  syntax of a certificate and the names in it. It does not verify a signature,
  build a chain, check a validity period against a clock or decide whether a
  certificate may be trusted. No one outside the project has audited it.
- **The common name.** It is never read as an identity: a certificate with no
  subjectAltName is `NoSubjectAltName` whatever its subject says, and the
  subject's common name is not judged against a dNSName constraint.
- **A public-suffix list.** None is consulted, so a wildcard needs two labels
  after it and nothing more, and `*.co.uk` matches `a.co.uk`.
- **IDNA.** A U-label is refused as not ASCII. A name is given as its A-labels,
  which are read as ordinary labels; their Punycode is neither decoded nor
  validated.
- **Name constraints of forms other than dNSName and iPAddress.** They are not
  evaluated: an rfc822Name, URI, directoryName, otherName, x400Address,
  ediPartyName or registeredID constraint refuses a certificate that holds a
  name of that form, which fails closed, so a certificate that satisfies a
  directoryName or an email constraint is refused all the same. Chain-wide
  accumulation of constraints, the self-issued exemption and the criticality
  of an extension are not judged here.
- **The comparison budget.** A call whose names times subtrees pass 2^18 is
  refused before any comparison, the product counted over every form, so a
  call can be refused that would make fewer comparisons than the budget.
- **A path length that needs eight bytes.** A pathLenConstraint of more than
  seven content bytes is `Unsupported`, and a basicConstraints holding one is
  refused.
- **The two keyUsage bits that Python does not answer.** `x509/testkit/gen/roots_expected.py`
  records `encipherOnly` and `decipherOnly` as null when `keyAgreement` is not
  set, because Python raises there, and `roots_test.mdk` reads null as clear. So
  for every root with a keyUsage those two bits are held to clear and to no
  independent decode: the comparison is weakened to that.
- **keyUsage trailing zero bits.** They are kept, as encoded, although DER
  drops them; the decoded `KeyUsage` does not tell the two encodings apart.
- **The four GeneralName forms the roots do not hold.** No vendored root holds a
  dNSName, a URI, an iPAddress or a registeredID. The decoders for them are
  held by the builder's rows (agreement with the builder's input, not an
  oracle), and the roots test's renderer by literal entries in
  `roots_test.mdk`; no committed file reproduces the Python run those entries
  came from.
- **PEM leniencies and strictness.** Spaces and tabs around a BEGIN or END
  line are read, and so are leading ones on an END line, which RFC 7468 does
  not allow; a lone CR ends a line; text outside a block is ignored. A line
  that is not exactly a boundary line after spaces and tabs is text outside a
  block, so a BEGIN line with other text after its dashes loses its block and
  everything in it without an error from `pemBlocks`. Labels are compared as
  written. A header, a blank line or a space inside a block is refused;
  `certificatesFromPem` refuses any label but `CERTIFICATE` and a text with no
  block. Base64 whose last quantum has non-zero padding bits is read (the
  stdlib decoder drops them; OpenSSL agrees, Python refuses).
- **A DNS identity that a resolver reads as an address.** A reference such as
  `1.2.3.0x4` is a DNS name here (only an all-digit last label is refused), and
  an `inet_aton`-style resolver reads that text as `1.2.3.4`.
- **The roots as a trust store.** The bundle is the Debian `ca-certificates`
  package, 20250419+deb13u1, vendored whole under the MPL-2.0 (`vectors/LICENSE`),
  frozen at that version; it is test data. No trust-store API exists, and
  `roots_test.mdk` holds only what the decoders read from each root.
- **That the generators run, or give the same bytes again.** No test runs
  `roots_expected.py` or `names_vectors.py`. The ledger holds the files, not
  how they were made, and the verdicts of Python and OpenSSL in `names.json`
  are what those two tools said when the file was written.
- **Distinguished names.** A `Name` is its encoding and its RDNs; a value is
  checked as DER by `wellFormed` and kept as its tag and its content bytes, its
  string types' characters are not validated, and no RFC 5280 § 7.1 comparison of two
  names is defined (`Name` has byte equality). `lib/names.mdk` reads a subject only to see whether it is empty
  and which emailAddress attributes it holds.
- **The profile rules that are policy, not syntax.** The reader keeps what the
  bytes say: a zero or negative serial, a serial of any length, an empty issuer
  or subject, a notBefore after a notAfter, UTCTime and GeneralizedTime in any
  year, any signature algorithm identifier inside the certificate (SHA-1 and
  MD5 included), and a SubjectPublicKeyInfo of any algorithm. RFC 5280's rule
  that UTCTime is used through 2049 is not enforced. The size of an RSA key is
  `xcrypto`'s to refuse. Which extensions must be present or critical, and
  keyUsage and extendedKeyUsage policy for server authentication, are not
  checked.
- **Identifiers `publicKeyOf` and `signatureAlgorithmOf` refuse**, by name:
  RSASSA-PSS (its parameter encodings are not decoded), Ed25519, DSA, P-192,
  P-521, secp256k1, SHA-1 and MD5. They are `Unsupported`, with the OID named,
  and `certificateFromDer` itself does not refuse them.
- **The key identifiers, authorityInfoAccess, CRL distribution points and
  certificatePolicies.** They stay raw bytes in `Certificate.extensions`.
- **SET OF order.** The elements of an RDN are read in the order they are
  encoded, and DER's sorted order is not checked.
- **The `critical` FALSE relaxation.** An extension that encodes `critical` as
  FALSE is read as FALSE, although DER omits a default value. That this is the
  right call for a certificate in use is a judgment, not a test.
- **That a unique identifier is a defect.** `[1]` and `[2]` are refused; RFC
  5280 § 4.1.2.8 says a CA must not generate them and that an application
  should be able to parse them.
- **A real-world certificate corpus beyond the roots.** The only certificates a
  CA issued in the tree are the vendored roots. x509-limbo is not vendored.
  The other tests use the vendored Wycheproof SPKIs and certificates the
  builder or the generators make.
- **The interpreter.** The tests are run natively and no claim is made about
  how the interpreter runs them. The `domain:` rows can be run under it with
  `--engines eval,native`; no gate does, and the `vendored:`, `recorded:`,
  `large:` and `scaling:` rows and the boundary and ledger tests are native
  only, so nothing here states how the interpreter reads a 1 MiB input or a
  file.
- **The stdlib's `Debug` of `Bytes`.** It is quadratic, and `expectEqual`
  renders both operands even when they are equal, so a 1 MiB `Bytes` compared
  with `expectEqual` did not finish (one run, held by no test). The
  tests of 1 MiB values compare `digest`, a length and a hash, which is weaker
  than comparing the bytes.
- **That a test is turned red by a change to the code.** A row says its test
  passes, and no control that turns it red is recorded here.
- **Wall times, ratios and seconds.** Apart from the bound of 10 times that the
  scaling rows hold, no figure of that kind is claimed.
