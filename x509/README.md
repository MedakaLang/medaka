# x509/

A strict reader for X.509 v3 certificates and public keys, the five extensions
a TLS client needs, GeneralName, PEM certificate bundles, host-name matching
and name constraints; one entry that verifies a signature; a validator of a
server's certificate path; and the trust store that gives it anchors, for the
TLS 1.3 client of [tls/](../tls/README.md). It is a separate project, outside
the stdlib. The design, and the reasons for each
decision, are in [docs/design/TLS-DESIGN.md](../docs/design/TLS-DESIGN.md);
the sibling project whose verifiers this one calls is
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
  does not process;
- signature verification: one entry, `lib/signature.mdk`, over
  `xcrypto/vartime`, for RSA PKCS #1 v1.5 and PSS and ECDSA on P-256 and P-384,
  with a key policy;
- path validation: `lib/chain.mdk` builds a path from a server's leaf through
  the intermediates it presents to anchors it is given, and validates it at a
  time the caller passes, for a name;
- trust stores: `lib/trust.mdk` makes a `TrustStore` of the anchors of PEM text
  and says where they came from by the `Trust` label (`"custom"` for text the
  caller chose, `"system"` for the machine's bundle), and `shell/roots.mdk`
  reads the machine's bundle (`systemRoots`) or a named file
  (`rootsFromFile`).

Every in-scope case of x509-limbo, vendored whole, gets limbo's verdict, from
the validator or, for the few cases whose certificate or name the reader
refuses, from the reader; the cases outside scope are in classes with their
reasons (see `testkit/limbo.mdk`, below).

Not built: revocation and client certificates. The validator takes its anchors
as a `List Certificate`; a `TrustStore` gives it the list (`storeAnchors`).

Nothing here is a security claim. The reader is variable time, and every byte
it reads is public data. No claim of constant time is made for anything in
`x509/` (see "Not claimed"). `x509/lib/` does no IO; `lib/signature.mdk` is the
one module of it that imports `xcrypto` (`xcrypto.vartime.{digest, ec, ecdsa,
rsa}` and `xcrypto.lib.refusal`). `x509/shell/` is the one directory that
reads a file, and it may perform `FileRead` and `Trust` only.

None of the tests below is enrolled in a CI gate, and `x509/` has no row in
`test/gates.toml` and no preflight mapping, so nothing runs them unless you
do. Each test file prints its own count of tests with `medaka test <file>`.
This README states no totals that command gives and no run time, bar what
"Running the tests" says of `test/limbo_test.mdk`. The two counts it writes are
the data's, and no test types them:

```sh
cat xcrypto/test/vectors/wycheproof/rsa_*.json xcrypto/test/vectors/wycheproof/ecdsa_*.json | grep -c '"publicKeyDer"'   # 238 vendored keys
grep -c 'BEGIN CERTIFICATE' x509/test/vectors/ca-certificates.crt                                                       # 145 vendored roots
```

## Layout

| Path | Holds |
|---|---|
| `x509/medaka.toml` | the package `x509`, with dependencies on `../xcrypto` (`lib/signature.mdk` and the tests) and `../gzip` (the test kit's corpus loader) |
| `x509/lib/parse_error.mdk` | `ParseError`, the one error type of the readers, its `Display` and `errorOffset` |
| `x509/lib/der.mdk` | strict DER: windows over one input, tags, lengths, the content of BOOLEAN, INTEGER, BIT STRING, NULL, OBJECT IDENTIFIER, UTCTime and GeneralizedTime, and `wellFormed`, which checks a value of any type against the rules this module has |
| `x509/lib/algorithms.mdk` | AlgorithmIdentifier and SubjectPublicKeyInfo, and the meaning of the algorithms this client knows: RSA and EC public keys, nine signature schemes (six a certificate can name, three RSASSA-PSS for a handshake) |
| `x509/lib/certificate.mdk` | the certificate envelope: the TBSCertificate bytes, the fields in order, the extensions as identified raw values, and `readName` |
| `x509/lib/general_name.mdk` | GeneralName in its nine forms, and the IP address and range types the standard library lacks |
| `x509/lib/extensions.mdk` | the five extension values decoded, `extensionsOf` over a certificate, and the five extension ids |
| `x509/lib/names.mdk` | reference identities, matching against a subjectAltName, and name constraints |
| `x509/lib/pem.mdk` | PEM text to blocks of bytes, and to DER certificates |
| `x509/lib/signature.mdk` | a public key to a verifying key under the key policy, and a signature verified under a scheme, through `xcrypto/vartime` |
| `x509/lib/chain.mdk` | path building and validation of a server's chain: `verifyServerPath`, `checkAnchor`, `Limits` and `PathRefusal` |
| `x509/lib/trust.mdk` | the `Trust` label, `TrustStore` and the ways to make one from PEM text (`rootsFromPem`, `systemStoreFromPem`), `storeAnchors`, `skippedRoots`, and the refusals `TrustRefusal` and `SkippedRoot` |
| `x509/shell/roots.mdk` | `systemRoots`, which reads the machine's CA bundle from the first of six literal paths, `rootsFromFile`, and `RootsError` |
| `x509/testkit/build.mdk` | the tests' DER and OID builder: writes the bytes a reader is graded against, from parts a test chose |
| `x509/testkit/build_test.mdk` | one row group per builder function |
| `x509/testkit/shared.mdk` | what the test files share: `mebibyte`, `digest`, `dt`, `firstGroup`, `firstPublicKey` over the vendored suites, `recordedJson`, `recordedArray`, `stringAt`, `recordedRead`, `rowOf` and `Edge` with `edgeName` over the recorded files, and `expectLinear`, the one scaling check |
| `x509/testkit/shared_test.mdk` | the shared helpers, each against the value it must give; `expectLinear` also against a quadratic reader and a wrong answer, which it must fail |
| `x509/testkit/fixtures.mdk` | the vendored bundle's path (`bundlePath`), its DER certificates (`dersAt`, `bundleDers`) and a recorded chain (`recordedChain`), for the tests of the trust store and of `tls/` |
| `x509/testkit/limbo.mdk` | x509-limbo as data: the corpus loader, the skip table and the adapter from a case to a validator's inputs |
| `x509/testkit/limbo_test.mdk` | the loader's time reader, the skip table and the adapter, each against the value it must give |
| `x509/testkit/gen/roots_expected.py` | the generator of `x509/test/recorded/roots.json` |
| `x509/testkit/gen/names_vectors.py` | the generator of `x509/test/recorded/names.json` |
| `x509/testkit/gen/signature_vectors.py` | the generator of `x509/test/recorded/signatures.json` |
| `x509/testkit/gen/vector_support.py` | what `names_vectors.py` and `signature_vectors.py` share: the fixed-key prime search, the DER element writer and the rule a row's verdict has to meet |
| `x509/test/*_test.mdk` | a file per module of `lib/` (`parse_error`, `der`, `algorithms`, `certificate`, `extensions`, `names`, `pem`, `signature`, `chain`), `general_name` excepted, whose rows are in `extensions_test.mdk`; `roots_test.mdk` (the vendored roots), `limbo_test.mdk` (the validator against the corpus), `trust_test.mdk` (the trust store), `system_roots_test.mdk` (`shell/roots.mdk`), `vector_provenance_test.mdk` (the ledgers) and `boundary_test.mdk` (the `x509` instance of the boundary checker of `xcrypto.testkit.boundary`) |
| `x509/test/vectors/`, `x509/test/VECTORS.toml` | the vendored system bundle `ca-certificates.crt` and the MPL-2.0 text `LICENSE`, and their ledger |
| `x509/test/limbo/`, `x509/test/LIMBO.toml` | the vendored x509-limbo corpus `limbo.json.gz` and its Apache-2.0 text `LICENSE`, and their ledger |
| `x509/test/recorded/`, `x509/test/RECORDED.toml` | the generated `roots.json`, `names.json` and `signatures.json`, and their ledger |

`x509/lib/` imports the stdlib, `x509/lib/` itself and, in `lib/signature.mdk`
alone, `xcrypto`. `x509/shell/roots.mdk` imports the stdlib and `lib/trust.mdk`. The tests and the test kit import `xcrypto`: its test kit
(`xcrypto.testkit.wycheproof` in the test files and `testkit/`, `.timing` in
`testkit/shared.mdk`, `.boundary`, `.scratch` and `.provenance` in the boundary,
ledger and `limbo_test.mdk` tests) and, in `algorithms_test.mdk`,
`xcrypto.vartime.rsa`, `xcrypto.vartime.ec` and `xcrypto.lib.refusal`, to show
that each key `lib/algorithms.mdk` reads is one `xcrypto` accepts, and, in
`signature_test.mdk`, `xcrypto.vartime.ec` and `xcrypto.lib.refusal`. `gzip` is imported by
`testkit/limbo.mdk` and `test/limbo_test.mdk` and by no module of `lib/`.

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
| `"vendored:"` | rows over vendored data: Wycheproof keys (`der`, `algorithms`, `certificate` and `shared` tests), the system roots (`roots_test.mdk`, `trust_test.mdk`); native only |
| `"wycheproof:"` | the vendored signature suites (`signature_test.mdk`); native only |
| `"recorded:"` | rows over a recorded file (`names_test.mdk`, `signature_test.mdk`, `chain_test.mdk`); native only |
| `"limbo:"` | rows over the vendored x509-limbo corpus (`limbo_test.mdk`, `signature_test.mdk`, `chain_test.mdk`); native only |
| `"policy:"`, `"cost:"` | `trust_test.mdk`: the refusals of a bundle, and the allocation of a call over a real store; native only |
| `"host:"`, `"order:"`, `"file:"` | `system_roots_test.mdk`: the machine's bundle, the order of the six paths and a named file; native only |
| `"large:"` | 1 MiB and 10^5-element inputs, and 2^12 names against 2^12 subtrees; native only |
| `"scaling:"` | the timing rows: the min of five runs at two sizes against a bound of 10 times; native only |
| `"real tree"`, `"module list"`, `"scratch:"` | `boundary_test.mdk`: the real-tree test and its controls; native only |
| `"real tree"`, `"control:"` | `vector_provenance_test.mdk`: the ledgers and their controls; native only |

`boundary_test.mdk` also runs `xcrypto`'s check over its tree; the boundary
files' walls are in `xcrypto/README.md`, "Running the boundary tests".

`test/limbo_test.mdk` takes minutes and about 1.6 GB of memory, as seen on one
box: a guide and not a bound. Run it alone. A test file that imports
`testkit/limbo` lists its `lib.*` imports before any import that carries `gzip`
(`testkit.limbo`, `gzip.*`): with `lib.names`, or a module that imports it,
listed after them, the native build fails.

The three generators are run by hand from the repository root and no test
runs any (see "Not claimed"): `python3 -I x509/testkit/gen/roots_expected.py`
needs Python 3 with `cryptography`; `python3 -I x509/testkit/gen/names_vectors.py`
and `python3 -I x509/testkit/gen/signature_vectors.py` need the same and the
`openssl` binary. The versions that wrote the committed files are in
`x509/test/RECORDED.toml`. The corpus file is made from the upstream
`limbo.json` at the commit `x509/test/LIMBO.toml` names, by the command in a
comment of that file.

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
SHA-1, RSASSA-PSS and Ed25519 among them. `SignatureAlgorithm` has three more
constructors, `RsaPssSha256`, `RsaPssSha384` and `RsaPssSha512`, for a
handshake's `rsa_pss_rsae_*` schemes: `signatureAlgorithmOf` never returns
them, so a certificate signed with RSASSA-PSS is refused. Key size, exponent,
point form and whether a point is on the curve are `xcrypto`'s checks, made by
`lib/signature.mdk`.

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
nameConstraints with neither list are refused. The ids of the five extensions
and `isDecodedExtension`, which says whether an OID is one of them, are
exported for `lib/chain.mdk`.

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

### `x509/lib/signature.mdk`

`verifyingKeyOf` turns a `PublicKey` into a `VerifyingKey`, an abstract type,
under the key policy, and `verifySignature key scheme message signature`
verifies a signature over a message under one of the nine schemes of
`lib/algorithms.mdk`, through `xcrypto/vartime`. Every refusal is a
`SignatureRefusal`, and each has its text pinned.

The key policy applies to every key a validator meets, a leaf's included. An RSA
key is taken as `xcrypto.vartime.rsa.publicKeyFromParts` admits it (2048 to 8192
bits, an odd modulus, an odd exponent from 3 below 2^33) and its modulus must be
a whole number of bytes, else `ModulusNotWholeBytes`. An EC key is a point of
P-256 or P-384 that `pointFromSec1` admits (uncompressed, on the curve). What
`xcrypto` refuses is `KeyRefused` with its own refusal. Every other key is
refused when `publicKeyOf` reads it.

An RSA scheme (PKCS #1 v1.5, or RSASSA-PSS with MGF1 over the scheme's hash and a
salt of the hash's length) needs an RSA key and takes the `k` bytes of the
signature. An ECDSA scheme needs an EC key and takes a DER `ECDSA-Sig-Value`,
and is verified with the curve's own hash only: SHA-256 on P-256, SHA-384 on
P-384, SHA-512 on neither. A scheme that does not fit its key is refused as
`RsaSchemeOnEcKey`, `EcdsaSchemeOnRsaKey` or `HashNotOfCurve`, never reported
as a signature that failed, which is `SignatureInvalid`.

### `x509/lib/chain.mdk`

`verifyServerPath limits time anchors presented leaf identity` builds a path
from `leaf` through the `presented` certificates to one of the `anchors`, judges
it at `time` for the reference `identity`, and gives a `ValidPath` or a
`PathRefusal`. `pathCertificates` lists a `ValidPath`'s certificates, the leaf
first and the anchor last; `ValidPath` is abstract. An issuer of a certificate
is an anchor or a presented certificate whose subject is, byte for byte, the
certificate's issuer. Anchors are tried first, then the presented certificates,
depth first with backtracking past a candidate that dead-ends; a path ends at
the first anchor it reaches; no two certificates of a path share subject and
public key. The profile is in the module doc: both validity bounds included,
the key policy on every key, basicConstraints, keyUsage, extendedKeyUsage and
pathLenConstraint of each CA, the leaf's rules, any other critical extension
refusing the path, and each CA's nameConstraints applied to every certificate
below it, a self-issued intermediate excepted; the leaf is always judged (RFC
5280 § 6.1.3). A pathLenConstraint counts the intermediates below it that are not
self-issued (§ 6.1.4). The name is matched by `verifyServerName`.

The anchor rule is `checkAnchor`: an anchor is judged by the checks of one
certificate and as a CA, and its own signature and signature algorithm are never
read. Its own pathLenConstraint and nameConstraints are applied when a path
reaches it. An anchor `checkAnchor` refuses is not used, and its refusal is
returned only when no path is found.

`Limits` has four bounds: the intermediates of a path that are not
self-issued, its self-issued intermediates, the signature verifications of one
call and its search steps, a step being one candidate issuer scanned. The
defaults, `defaultLimits`, are six, one, a hundred and two hundred thousand; a
negative bound is read as zero; a spent budget ends the search with its
refusal.

A `PathRefusal` has a class for each rule: an extension refused by its decoder
or not one DER element; no issuer; a signature algorithm refused; a key not
read, or a key or signature refused (a `SignatureRefusal`); outside validity;
not a CA; path length exceeded; keyCertSign absent on a CA or asserted without
cA; a CA with an empty subject; a CA as the leaf; a leaf keyUsage without
digitalSignature; an extendedKeyUsage without serverAuth; an unknown critical
extension, with its OID; nameConstraints in the leaf; an empty subject with a
non-critical subjectAltName; a `NameRefusal`; too many intermediates of either
kind; and a budget spent. A `Position` (the leaf, the intermediate `n` above
it, the anchor) in the payload says which certificate, except for the classes
of the leaf alone and those of the whole path (the limits, the budgets). The refusal returned when no path is found is
chosen by a rule that can mislead (see "Not claimed").

### `x509/lib/trust.mdk`

`rootsFromPem text` reads the PEM text of a bundle into a `TrustStore` and
performs `Trust "custom"`; `systemStoreFromPem` does the same under
`Trust "system"` and is for `shell/roots.mdk` alone. `storeAnchors` gives the
store's certificates in the order of the bundle, and `skippedRoots` the blocks
it could not read. `TrustStore` is abstract: it has no constructor outside the
module and no `impl`.

The policy: text that is not PEM, or holds a block of a label other than
`CERTIFICATE`, is refused as a whole (`PemUnreadable`, with the `PemError`). A
block that is PEM but not a certificate `lib/certificate.mdk` reads is skipped
and listed (`SkippedRoot`: its index from 0 and its `ParseError`), and the other
blocks stay, so one root a platform ships and this library cannot read does not
stop every connection and shows in the list. A bundle none of whose blocks is
readable is refused (`NoUsableAnchor`, with what was skipped). Whether an anchor
is acceptable is judged by `lib/chain.mdk` at each call, so an expired root
stays in the store and goes unused there (see "Not claimed").
`TrustRefusal` has a `Display` that says what is wrong and what to do, and
`SkippedRoot` one that says which block was skipped.

### `x509/shell/roots.mdk`

`systemRoots` tries the six bundle paths of a Linux system in the order this
module lists them: `/etc/ssl/certs/ca-certificates.crt`,
`/etc/pki/tls/certs/ca-bundle.crt`, `/etc/ssl/ca-bundle.pem`,
`/etc/pki/tls/cacert.pem`, `/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem`
and `/etc/ssl/cert.pem`. Each is a literal in its row (`FileRead` names every
path the function may read), the first that reads is the store, and a bundle
there that `lib/trust.mdk` refuses is the error: a later path is not tried. When
none reads, `NoSystemBundle` lists each path with the host's message. The
environment is not consulted (`SSL_CERT_FILE` is not read). `rootsFromFile path`
performs `FileRead path` and `Trust "custom"`. A failed read is `Unread`, with
the path and the host's message; a file `lib/trust.mdk` refuses is `Refused`,
with the path. The `Display` of `Unread` and `Refused` names the path.

### `x509/test/vectors/`, `x509/test/limbo/`, `x509/test/recorded/`

`vectors/ca-certificates.crt` is the Debian `ca-certificates` bundle, vendored
whole so that no test reads `/etc/ssl`, with `vectors/LICENSE` the MPL-2.0 text;
`VECTORS.toml` holds the SHA-256 and size of both, and the package version.
`limbo/limbo.json.gz` is the corpus of x509-limbo, `limbo.json` at the commit
`LIMBO.toml` names, vendored whole and gzipped, with `limbo/LICENSE` the
Apache-2.0 text; `LIMBO.toml` holds the SHA-256 and size of both and, for the
corpus, the SHA-256 and size of what it inflates to, and a comment gives the
command that made the file.
`recorded/roots.json` is what Python `cryptography` decodes from each root of
that bundle, and `recorded/names.json` is signed certificates with the verdicts
of Python `cryptography`'s server verifier and of OpenSSL on them and the
verdict `lib/names.mdk` must give. `recorded/signatures.json` is an anchor and a
leaf it signed per row, as DER, with the verdicts of the same two checkers on the
chain, and what `lib/signature.mdk` and `lib/chain.mdk` must give: whether the
chain is accepted, and the edge at which the leaf's signature stops. The
SHA-1 signatures in it are made by the `openssl` binary. `RECORDED.toml` holds
the SHA-256 and size of the three files and names the generator, the tool
versions and the licence.
`x509/test/vector_provenance_test.mdk` reads the three ledgers through
`xcrypto.testkit.provenance.checkLedger`. In `names.json` a row whose expected
verdict differs from either checker carries an `rfc` field naming the rule that
decides it, and in `signatures.json` a `reason` does; derive the `names.json`
figures with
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
`stringAt` reads the string at a path of a JSON row, and `recordedRead` the hex
member of a row through a reader the test passes; `rowOf` labels a row with its
id; `Edge` and `edgeName` are the words `signatures.json` writes for where a
signature stops.

### `x509/testkit/limbo.mdk`

x509-limbo as data. It imports the stdlib and `gzip.lib.inflate` and no module
of `x509/lib`, so a certificate stays PEM text and the test chooses the readers.
`loadCorpus ledger gz` inflates the gzip file, holds the inflated bytes to the
SHA-256 and size the ledger records for them, and reads every case into a
`Case`, or is an `Err` that says which differs or names the case and the member
of the wrong shape; `loadLimbo ()` is that for the tree's two paths.
`limboTime` reads limbo's `YYYY-MM-DDTHH:MM:SS`, an optional fraction and
`+00:00`, flooring the fraction, and refuses `Z` and any other offset;
`unsetTimeInstant`, 2026-01-01 at midnight, is the time of a case that sets
none.

`scopeOf` gives a case `InScope` or `Skipped` with a `SkipClass`, by the first
row of the skip table that applies. A feature the table does not know is an
`Err`, and so is an in-scope case with a keyUsage other than none or
digitalSignature, an extendedKeyUsage other than none or serverAuth, signature
algorithms, a CRL, or no name to validate for; a corpus that grows fails the
test instead of passing unjudged. A class that matches no case fails the
classification test. The classes, each with its reason in the module:

- a client certificate; revocation by CRL; an ML-DSA signature;
- a directoryName or rfc822Name constraint, a form not processed; a wildcard
  over a public suffix, which no list is consulted for;
- the CA/Browser Forum rule that a subject common name copies a subjectAltName
  entry (BR 7.1.4.3), which the validator never checks because it never reads
  the common name;
- the side of limbo's three conflicting pairs that the validator does not take:
  an absent extendedKeyUsage is accepted, name constraints are held whatever
  their criticality, and a CA in the leaf position is refused;
- policyConstraints, since certificate policies are not processed;
- a serial number the profile does not read (RFC 5280 § 4.1.2.2);
- the presence and form of authority and subject key identifiers;
- CA/B Forum rules RFC 5280 does not make: an extendedKeyUsage in a root, a
  critical one in a leaf, anyExtendedKeyUsage beside serverAuth in a leaf, a
  critical subjectAltName beside a subject;
- a root whose basicConstraints is not critical, which vendored roots omit;
- a CA in the leaf position, in the one case that tests pathLenConstraint.

`inputsWith limitsFor pemBlocks readCert readName case` turns a case into what
the validator takes (anchors, presented certificates, leaf, reference identity,
time and limits, the case's chain depth being its limit on intermediates), with
the readers the test passes in; a certificate or a name that does not read
leaves the case with no inputs, and `Unread` says which. The in-scope cases with
no inputs are those whose certificate or name the reader refuses; the test names
each in `readerRefusals` by the class its reader refuses by, and fails any other.

### `x509/test/boundary_test.mdk`

The test imports `x509Boundary`, the registered instance of the checker for this
project, from `xcrypto/testkit/boundary.mdk`: `lib` is a pure directory that
may load the stdlib, `x509/lib`, `xcrypto/lib` and `xcrypto/vartime`, and is
fenced off from `testkit`; it may name the `Trust` label, and `shell` is a
directory that may name `FileRead` and `Trust`. Its real-tree test holds that
`x509/lib` and `x509/shell` hold exactly the modules the test lists, that the
checker scans that many, and that it finds nothing. A second real-tree test
reads the compiler's parse of both directories and holds that only
`lib/trust.mdk` defines `systemStoreFromPem` and only `shell/roots.mdk` imports
it, each import form of `lib.trust` judged, with scratch controls. What the checker judges (the closed import world, the
host labels a pure module may name, the interfaces it may implement, no `test`
or `prop` in it) is described in `xcrypto/README.md`, "What the checker is".
It is judged for `x509/lib` by the same code as for `xcrypto/lib`.

## The project boundary

`x509/lib/` may load the stdlib, `x509/lib/`, `xcrypto/lib/` and
`xcrypto/vartime/`, and may spell an import of the last two as
`xcrypto.lib.<module>` and `xcrypto.vartime.<module>`. It may not load
`xcrypto/testkit/` or any `x509/testkit/` file. `x509/shell/` is the one
directory that may perform `FileRead`, and the checker finds a module of it
that names `FileWrite`. `lib/signature.mdk` is the one
module that imports `xcrypto`: `xcrypto.vartime.{digest, ec, ecdsa, rsa}` and
`xcrypto.lib.refusal`. The keys leave `lib/algorithms.mdk` as bytes (`RsaKey`,
`EcKey`) and become `xcrypto`'s types only in `lib/signature.mdk`.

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

Because `lib/signature.mdk` imports `xcrypto`, the real tree exercises the deps
row, as the scratch tests and the matrix of
`xcrypto/test/boundary_deps_test.mdk` do.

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
| `lib/algorithms.mdk`: identifiers | An AlgorithmIdentifier is a SEQUENCE of an OID and at most one more element, nothing after; an SPKI is a SEQUENCE of an identifier and a BIT STRING with no unused bits, nothing after; each of the six signature schemes a certificate can name is read with its parameter rule and every other identifier refused with its OID named, RSASSA-PSS among them, whatever its parameters, so that the three PSS constructors of `SignatureAlgorithm` come from no certificate; a refusal is at the identifier's offset in the input. | `algorithms_test.mdk`: "domain: an AlgorithmIdentifier is a SEQUENCE", "domain: an SPKI is one SEQUENCE", "domain: each signature identifier is read", "domain: an RSASSA-PSS identifier is refused whatever its parameters", "domain: a refused signature identifier is refused at its own offset" |
| `lib/algorithms.mdk`: cost | A modulus 4 times as long is read in under 10 times the time. | `algorithms_test.mdk`: "scaling: a modulus 4 times as long" |
| `lib/certificate.mdk`: fields | `tbs` is the whole TBSCertificate encoding; only v3 is read; unique identifiers are refused; the outer signature algorithm is byte for byte the TBS's, else `Mismatch`; the signatureValue is a BIT STRING with no unused bits; nothing follows the Certificate, the TBS's last field or a Validity's second time; a Name is read as encoded, an RDN is a non-empty SET and a value is read by `wellFormed`; a serial is kept as encoded and a non-minimal one refused; a key of an algorithm `lib/algorithms.mdk` does not take is read; two AlgorithmIdentifiers with the same parts are equal wherever read. | `certificate_test.mdk`: "domain: the base certificate parses to every part", "domain: the version is exactly INTEGER 2", "domain: unique identifiers", "domain: the outer signature algorithm is byte for byte", "domain: the signatureValue is a BIT STRING", "domain: nothing follows the TBS's last field", "domain: a Name is read as encoded", "domain: validity is two times", "domain: the serial is read as encoded", "domain: a key of an unknown algorithm is read" |
| `lib/certificate.mdk`: extensions | An absent `[3]` is no extensions; an empty SEQUENCE is refused; two extensions of one OID are `Duplicate`; `critical` absent or encoded `00` is FALSE, `ff` is TRUE and any other byte is refused; an extension is exactly an OID, an optional BOOLEAN and an OCTET STRING; `extensionNamed` finds an extension by OID; the duplicate check is linear. | `certificate_test.mdk`: "domain: extensions are distinct", "domain: extensionNamed finds an extension by OID", "scaling: 4 times the extensions with distinct OIDs" |
| `lib/general_name.mdk` | Each of the nine forms is read by its tag with the form's constructed bit, else `UnexpectedTag`; the IA5String forms refuse a byte of 0x80 or more; an iPAddress is 4 or 16 octets; an otherName, x400Address and ediPartyName whose `ANY` value is not DER are refused, to 16 levels; `generalNames` is non-empty and reads to the end of its window; an `IpRange` is a prefix mask with no host bit, of 8 or 32 octets. | `extensions_test.mdk`: "domain: subjectAltName and every GeneralName form", "domain: the builder's nine GeneralName forms read back", "domain: generalName and generalNames on a window", "domain: IP addresses of 4 and 16 octets, ranges of 8 and 32" |
| `lib/extensions.mdk`: basicConstraints | `cA` byte `01` is `BadContent`; a path length without `cA` TRUE is `BadContent`; a negative one, and one of more than seven bytes, are `Unsupported`; a byte or element after is `TrailingBytes`; a `cA` encoded FALSE is `NotCa`. | `extensions_test.mdk`: "domain: basicConstraints and the pathLenConstraint's size" |
| `lib/extensions.mdk`: keyUsage | The nine bits are read in RFC 5280's order; no bit set is `BadContent`; an unused bit set is `BadContent`; a bit past `decipherOnly` is `Unsupported`; trailing zero bits and `decipherOnly` without `keyAgreement` are read as encoded. | `extensions_test.mdk`: "domain: keyUsage and the bits past the ninth" |
| `lib/extensions.mdk`: extendedKeyUsage, subjectAltName | Each is a non-empty SEQUENCE, of OIDs and of GeneralNames; a non-OID in the first is `UnexpectedTag`; a repeated purpose is read. | `extensions_test.mdk`: "domain: extendedKeyUsage and the purposes", "domain: subjectAltName and every GeneralName form" |
| `lib/extensions.mdk`: nameConstraints | Neither list present, and an empty list, are `BadContent`; a `minimum` of 1 and any `maximum` are `BadContent`, a `minimum` of 0 is read as the default; an iPAddress subtree is an `IpRange` of 8 or 32 octets with a prefix mask and no host bit; the permitted list comes before the excluded; a directoryName and an IPv6 subtree are read. | `extensions_test.mdk`: "domain: nameConstraints and the subtree rules" |
| `lib/extensions.mdk`: `extensionsOf` | The wrong outer tag of any of the five is `UnexpectedTag`; `extensionsOf` decodes the five by OID, gives none for a certificate with none, ignores the rest whatever their value, and numbers a refusal in the value's bytes; the three subjectAltName shapes of the system roots, rebuilt by the builder, decode as the roots do; reading a SAN of 4 times the names takes under 10 times the time. | `extensions_test.mdk`: "domain: every value's outer tag", "domain: extensionsOf decodes the five by OID and numbers a refusal in the value", "domain: the three subjectAltName shapes of the system roots, rebuilt", "scaling: 4 times the names of a subjectAltName" |
| `lib/extensions.mdk`: ids | The five extension ids and `isDecodedExtension` are the extensions the path validator understands: a critical extension outside them refuses a path, and a critical certificatePolicies is one. | `chain_test.mdk`: "limbo: named cases reach each refusal class at its certificate" |
| `lib/pem.mdk`: blocks | Each of an unterminated block, an END of another label, a BEGIN inside a block, a line that is not base64 (a header among them), base64 that does not decode and a block with no base64 line is refused with its line, beside the accepted text that differs by that rule; several blocks, any line width, a missing final line end and text outside a block are read; the lines of a block are joined whatever their width; every refusal has its text pinned (`NoCertificateBlock`'s in the row below). | `pem_test.mdk`: "domain: what the grammar reads", "domain: an unterminated block", "domain: an END whose label differs", "domain: a BEGIN inside a block", "domain: a line that is not base64", "domain: base64 that does not decode", "domain: a block with no base64", "domain: every refusal is described with its line", "domain: the bytes base64 encodes are the bytes of the block" |
| `lib/pem.mdk`: boundary lines and line ends | Spaces and tabs around a BEGIN or END line are read and anything else on the line is not; CR, LF and CRLF each end a line, CRLF as one. | `pem_test.mdk`: "domain: spaces and tabs around a boundary line are read, anything else is not", "domain: CR, LF and CRLF each end a line" |
| `lib/pem.mdk`: `certificatesFromPem` | A block of another label is `WrongLabel` and a text with no block is `NoCertificateBlock`, while `pemBlocks` of such a text is `Ok []`. | `pem_test.mdk`: "domain: certificatesFromPem refuses a block that is not a certificate", "domain: a text with no block is not a certificate" |
| `lib/pem.mdk`: cost | Reading 4 times the blocks, or the lines of one block, takes under 10 times as long. | `pem_test.mdk`: "scaling: 4 times the blocks and the lines of a block" |
| `lib/signature.mdk`: key policy | An RSA key of 2048 to 8192 bits with an odd modulus and an odd exponent is admitted only when its modulus is a whole number of bytes, a P-256 or P-384 point only when `xcrypto` admits it, each refusal typed and each beside an accepted neighbour; the weak keys of the limbo corpus are refused at their class and the keys beside them accepted. | `signature_test.mdk`: "domain: the key policy, each refusal beside an accepted neighbour", "limbo: the weak keys of the corpus are refused at their class, and the keys beside them are accepted" |
| `lib/signature.mdk`: schemes | A scheme that does not fit its key (an RSA scheme on an EC key, an ECDSA scheme on an RSA key, an ECDSA hash that is not the curve's) is refused as such and not as a failed signature, and the schemes that fit refuse a signature no key made. | `signature_test.mdk`: "domain: a scheme that does not fit its key is refused as such, and the schemes that fit refuse a signature no key made" |
| `lib/signature.mdk`: vendored Wycheproof | Over every vendored RSASSA-PKCS1-v1_5, RSASSA-PSS and ECDSA suite, every group and case, a `valid` case verifies and an `invalid` or `acceptable` one is refused. | `signature_test.mdk`: "wycheproof: every RSASSA-PKCS1-v1_5 case verifies exactly when it is valid", "wycheproof: every RSASSA-PSS case verifies exactly when it is valid", "wycheproof: every ECDSA case verifies exactly when it is valid" |
| `lib/signature.mdk`: limbo certificates | Every certificate that an `online::*` case of the corpus presents verifies under an issuer of its case, and under none once a byte of its TBSCertificate changes. | `signature_test.mdk`: "limbo: every certificate an online case presents verifies under an issuer of its case, and under none once a byte of it changes" |
| `lib/signature.mdk`: recorded chains | In every row of `signatures.json` the leaf's signature stops at the edge the row names, a chain is accepted exactly when it verifies, a row whose verdict differs from either checker cites its rule, and a row exists at each edge. | `signature_test.mdk`: "recorded: the leaf of every row stops at the edge the row names", "recorded: a chain is accepted exactly when its signature verifies, and a verdict that differs from a checker's cites its rule", "recorded: the file holds a row at each edge a certificate can stop at" |
| `lib/signature.mdk`: refusal texts | Each `SignatureRefusal` has its text pinned. | `signature_test.mdk`: "domain: every refusal's text names what it refuses" |
| `lib/chain.mdk`: limits | `defaultLimits` is six intermediates that are not self-issued, one self-issued, a hundred signature verifications and two hundred thousand search steps; a negative `maxIntermediates`, `signatureBudget` or `searchBudget` is read as zero and the refusal's payload is the bound as read (no row sets a negative `maxSelfIssued`). | `chain_test.mdk`: "domain: the default limits are six intermediates", "limbo: named cases reach each refusal class at its certificate" |
| `lib/chain.mdk`: refusals | Each class of `PathRefusal` is reached at the certificate it names, by a named limbo case or by one with a single field changed, beside cases of the same rule that are accepted: the bounds at their edges, the search steps, backtracking past a candidate that dead-ends, the self-issued exemptions, a critical extension that is not decoded (a critical certificatePolicies among them) and the anchor rule; each text names the certificate or the value at fault. | `chain_test.mdk`: "limbo: named cases reach each refusal class at its certificate, the bounds at their edges, the search's steps, backtracking, the self-issued exemptions, an unprocessed critical extension and the anchor rule", "domain: every refusal's text names the certificate or the value at fault" |
| `lib/chain.mdk`: recorded chains | Each chain of `signatures.json` is accepted or refused as its row says, a refusal at the edge the row names: a SHA-1-signed leaf is refused and a SHA-1-signed anchor accepted. | `chain_test.mdk`: "recorded: every recorded chain is accepted or refused as expected, a refusal at the edge the row names" |
| `lib/chain.mdk`: x509-limbo | Every in-scope case of the corpus gets limbo's verdict, from `verifyServerPath` or, for the cases named in `readerRefusals`, whose certificate or name a reader of `lib` refuses, from that reader; in three groups: the name-constraint cases of bettertls, its path-building cases and the rest. | `limbo_test.mdk`: "limbo: the name-constraint cases of bettertls get limbo's verdict", "limbo: the path-building cases of bettertls get limbo's verdict", "limbo: every other in-scope case gets limbo's verdict" |
| the vendored roots | The bundle gives as many DER certificates as `roots.json` has roots, each with its recorded SHA-256; every root is read by `certificateFromDer` and `extensionsOf`, its extension OIDs and criticality in encoded order are the recorded ones, and its basicConstraints, keyUsage (with the limit under "Not claimed") and subjectAltName equal what Python decoded; no vendored root holds an extendedKeyUsage or a nameConstraints, so those two decoders meet no real certificate. | `roots_test.mdk`: "vendored: the bundle gives as many certificates as roots.json has roots", "vendored: every root is read, and its extensions are the recorded OIDs", "vendored: every root's basicConstraints is the recorded one", "vendored: every root's keyUsage bits are the recorded ones", "vendored: every root's extendedKeyUsage and subjectAltName are the recorded ones" |
| `lib/chain.mdk`: `checkAnchor` | Every vendored root passes the anchor rule at 2025-01-01; at 2026-01-01 exactly the roots whose notAfter is before that day are refused, each with the validity refusal at the anchor; an anchor signed with SHA-1 passes the rule, and its validity is still checked. | `roots_test.mdk`: "vendored: every root passes the anchor rule at 2025-01-01, and at 2026-01-01 exactly the roots whose notAfter is before it are refused"; `chain_test.mdk`: "recorded: an anchor signed with SHA-1 passes the anchor rule, whose time is checked" |
| `lib/trust.mdk`: the store | The store of the vendored bundle holds exactly the certificates `lib/pem.mdk` and `lib/certificate.mdk` read from it, from either constructor, and skips none; a block that is PEM but not a certificate between good ones is skipped, listed by its index from 0 and the other blocks stay; text that is not PEM is refused as a whole, and a bundle none of whose blocks is a certificate is refused with what was skipped; the text of a refusal says what is wrong and what to do, and that of a skipped root which block was skipped. A call of `verifyServerPath` over the anchors of the vendored bundle and the chain's root allocates under the bound of the `cost:` row times what the call over that root alone allocates; the row counts allocation and no wall time. | `trust_test.mdk`: "vendored: the store of the bundle holds exactly the certificates", "vendored: a bad block between good ones is skipped and listed by its index", "policy: text that is not PEM is refused as a whole", "domain: a refusal and a skipped root each say what is wrong and what to do", "cost: a call over the bundle's anchors and the chain's root allocates" |
| `lib/trust.mdk`: the label | No module of `x509/lib` or `x509/shell` but `lib/trust.mdk` and `shell/roots.mdk` imports `systemStoreFromPem`, `shell/roots.mdk` does, and `lib/trust.mdk` defines it; a group import of `lib.trust` that leaves it out is accepted and each other form of importing it is refused. | `boundary_test.mdk`: "real tree: no module of x509/lib or x509/shell but trust.mdk and roots.mdk imports systemStoreFromPem", "system-store fence: a group import that leaves systemStoreFromPem out is accepted" |
| `shell/roots.mdk` | The system store holds the certificates of the first of the six paths that exists, and, on a host where none exists, its error names the six in order; it holds the anchors `rootsFromFile` of that file holds; the module reads the six paths each once, in the order of its list (a scan of its source); `rootsFromFile` reads the vendored bundle as a store, a path with no file is `Unread` and names the path and the host's message, and a file that is not PEM is `Refused` and names the path and the refusal. | `system_roots_test.mdk`: "host: the system store holds the certificates of the first of the six paths that exists", "host: the system store and the store of rootsFromFile over the same file hold the same anchors", "order: shell/roots.mdk reads the six paths each once, in the order of the list", "file: the vendored bundle is read as a store", "file: a path with no file is the unread error", "file: a file that is not PEM is the refused error" |
| the roots' renderer | The renderer of `roots_test.mdk` writes a dNSName, a URI, an iPAddress (4 and 16 octets) and a registeredID as the generator's schema has them, from one built certificate (see "Not claimed"). | `roots_test.mdk`: "domain: the forms no vendored root holds are rendered as the generator writes them" |
| `lib/names.mdk`: reference identities | A reference text is an IPv4 address, an IPv6 address or a DNS name as the module doc says, and each refusal (`NotAscii`, `TrailingDot`, `NameTooLong`, `EmptyLabel`, `LabelTooLong`, `BadCharacter`, `HyphenAtEdge`, `NumericLastLabel`, `NotIpv6`) is pinned beside its accepted neighbour; folding is after the ASCII check. | `names_test.mdk`: "domain: reference identities, each refusal beside its accepted neighbour" |
| `lib/names.mdk`: matching | Matching is over the subjectAltName only, ASCII case-insensitive; a wildcard is the whole leftmost label, stands for one non-empty label and needs two labels after it; a partial wildcard, a wildcard not leftmost, a presented name of bad syntax and a trailing dot never match; a DNS reference meets dNSNames only and an IP reference iPAddresses only; no subjectAltName is `NoSubjectAltName` and no matching entry `NoMatchingName`. | `names_test.mdk`: "domain: matching against a subjectAltName", "domain: verifyServerName reads the subjectAltName only" |
| `lib/names.mdk`: dNSName constraints | A name is within a constraint when the constraint's labels end its own, so `badexample.com` is `NotPermitted` under `example.com`; case is ignored; the empty constraint holds every name; a constraint that is not a DNS name (a leading dot, an empty label, a wildcard, an underscore, a trailing dot, a name over 253 octets, non-ASCII text, an all-digit last label) is `MalformedConstraint` when a dNSName is present; a dNSName of bad syntax under a dNSName constraint is `MalformedDnsName`; a wildcard name is judged by every name it stands for; the common name is never checked. | `names_test.mdk`: "domain: dNSName constraints" |
| `lib/names.mdk`: iPAddress constraints | An address is within a range of its own family sharing its prefix bits, at the edge of a /0, /25 and /32; an IPv6 address under only IPv4 ranges is `NotPermitted`; an IPv4 range excludes no IPv6 address. | `names_test.mdk`: "domain: iPAddress constraints" |
| `lib/names.mdk`: forms not processed | A constraint of another form refuses a certificate that holds a name of that form (a SAN entry; the subject, when non-empty, for directoryName; the subject's emailAddress for rfc822Name), as `UnprocessedConstraint`, and passes one that holds none; a hand-built iPAddress general-name subtree is `MalformedConstraint`. | `names_test.mdk`: "domain: name constraints of the forms not processed", "domain: a general-name subtree of the iPAddress form is refused" |
| `lib/names.mdk`: budget | 512 names against 512 subtrees are judged and 513 against 512 are `BudgetSpent`, the subject counting as a name; 2^12 names against 2^12 subtrees are refused. | `names_test.mdk`: "domain: the comparison budget", "large: 2^12 names against 2^12 subtrees are refused by the budget" |
| `lib/names.mdk`: refusal texts | Each `NameRefusal` and `ReferenceFault` has its text pinned. | `names_test.mdk`: "domain: every refusal's text" |
| generated certificates | Over every row of `names.json`, our verdict, from `certificateFromDer`, `extensionsOf` and then `verifyServerName`, `serverIdentity` or `withinConstraints`, is the row's `expected`; a row whose `expected` differs from either checker names its rule in `rfc`; the file holds rows of each kind. | `names_test.mdk`: "recorded: every row's certificates are read and our verdict is the expected one", "recorded: a row whose expected verdict differs from either checker cites its decision", "recorded: the file holds rows of each kind" |
| the ledgers | Each vendored file is its `VECTORS.toml` row, the corpus and its licence are their `LIMBO.toml` rows, and each generated file, `signatures.json` among them, is its `RECORDED.toml` row (SHA-256, bytes); a changed byte of the bundle, or of the corpus, is found as one finding. | `vector_provenance_test.mdk`: "real tree: every vendored file is its VECTORS.toml row", "real tree: the vendored x509-limbo corpus and its licence are their LIMBO.toml rows", "real tree: every generated file is its RECORDED.toml row", "control: one byte changed in the copy of the bundle is found"; `limbo_test.mdk`: "limbo: control: a copy of the gzip file with a byte changed is the ledger's one finding" |
| `testkit/build.mdk` | Each builder function writes the bytes X.690 and RFC 5280 give. | `testkit/build_test.mdk`: one test per function group, for example "the nine GeneralName forms are each a tag" |
| `testkit/shared.mdk` | `digest` is the length and a hash; `dt` is its six fields in order; `mebibyte` is 2^20; `firstPublicKey` is the first group's key; `recordedJson` and `recordedArray` read a recorded file and a missing file or key is an error; `stringAt` reads the string at a path and an error names the path that has none; `recordedRead` reads a hex member through the reader it is given; `rowOf` labels a row and a row that cannot be graded fails; `edgeName` is the word `signatures.json` writes for each edge; `expectLinear` fails a reader whose cost grows with the square and one that answers wrongly, and passes a linear one. | `testkit/shared_test.mdk`: "domain: digest is the length and a hash", "domain: dt is the date and time", "domain: mebibyte is 2^20", "domain: stringAt reads the string at a path", "domain: recordedRead reads the hex member through the reader", "domain: rowOf labels a row with its id", "domain: edgeName is the word signatures.json writes for each edge", "vendored: firstPublicKey", "vendored: recordedJson", "vendored: recordedArray", "scaling: expectLinear fails a reader whose cost grows with the square", "scaling: expectLinear fails a reader that answers wrongly" |
| `testkit/limbo.mdk`: corpus | `loadCorpus` inflates the gzip file, holds the bytes to the ledger's digest and size, and reads every case or is an `Err` that names it; a ledger with another inflated digest, a corpus the ledger does not describe and a case of the wrong shape are each an `Err`. | `limbo_test.mdk`: "limbo: control: a corpus whose ledger agrees loads, as the cases it holds", "limbo: control: a corpus the ledger does not describe, or that does not read, is an Err", "limbo: control: a case of the wrong shape is an Err that names the case and the member", "limbo: control: the real file under a ledger with another inflated sha256 is an Err" |
| `testkit/limbo.mdk`: times | `limboTime` reads a whole second and floors a fraction, and refuses `Z`, another offset, a fraction that is not digits and a field out of range; `unsetTimeInstant` is 2026-01-01 at midnight. | `testkit/limbo_test.mdk`: "domain: limboTime reads a whole second and floors a fraction", "domain: limboTime refuses Z, another offset", "domain: unsetTimeInstant is 2026-01-01 at midnight" |
| `testkit/limbo.mdk`: skip table | `scopeOf` gives each skip row's case its class, the first matching row wins, a case no row applies to is in scope, a feature the table does not know and an in-scope parameter the harness does not carry are each an `Err`, a skipped case is not held to those parameters, and `scopeWithout` moves a case to the next row that applies or into scope; each class has a reason of its own. | `testkit/limbo_test.mdk`: "domain: scopeOf gives each skip row's case its class", "domain: the cases above reach every row of the table, in its order", "domain: a case no row applies to is in scope", "domain: the first matching row wins", "domain: scopeOf refuses what the table does not know", "domain: a skipped case is not held to the parameters of an in-scope one", "domain: scopeWithout moves a case to the next row that applies", "domain: every skip class has a reason of its own" |
| `testkit/limbo.mdk`: the corpus sorted | Over the vendored corpus every case is placed, every skip class is used by a case, every conflict partner is in scope, and the in-scope cases with no inputs are exactly the named refusals of a reader, each by its class. | `limbo_test.mdk`: "limbo: every case is classified, every skip class is used, every conflict partner is in scope, and the cases with no inputs are the named refusals of a reader" |
| `testkit/limbo.mdk`: adapter | `inputsWith` reads a case in full, its depth as the limits and its time or the unset instant; a certificate or a name that does not read leaves a case with no inputs, whichever it is; `certificatesWith` reads the blocks of every text in order and the first that does not read is the `Err`; each reason a case has no inputs has a text that names it. | `testkit/limbo_test.mdk`: "domain: inputsWith reads a case in full", "domain: inputsWith gives no inputs to a case with a certificate or a name that does not read", "domain: certificatesWith reads the blocks of every text in order", "domain: every reason a case has no inputs has a text that names it" |
| the boundary | `x509/lib` and `x509/shell` hold exactly the modules the test lists, all scanned, and the `x509` instance finds nothing, `lib/signature.mdk`'s imports of `xcrypto` and `lib/trust.mdk`'s `Trust` among them; a lib module importing `xcrypto.vartime.nat` or `xcrypto.lib.hkdf` is clean; one importing an `xcrypto` test kit or printing is found; a shell module that reads a file is clean and one that writes a file is found. | `boundary_test.mdk`: "real tree: x509/lib and x509/shell hold exactly the named modules", "module list: an unlisted module added to lib", "scratch: lib modules importing xcrypto.vartime.nat and xcrypto.lib.hkdf are clean", "scratch: a lib module importing xcrypto's test kit", "scratch: a shell module that reads a file is clean" |

## Not claimed

- **Constant time, or any timing property.** Everything the reader reads is
  public data, and every function is variable time. The scaling rows hold a
  ratio between two sizes of one input, which is a bound on growth on one box,
  not a bound on any time.
- **Security, or audit by anyone else.** The validator judges a chain by the
  profile in `lib/chain.mdk` and the tests above. That a chain it accepts is
  one to trust is not claimed, and no one outside the project has audited it.
- **Which refusal comes back.** When no path is found, the refusal returned is
  the one met furthest from the leaf, the first among equals. It may name a
  certificate on a branch other than the one the caller expected, such as a
  decoy that shares the real issuer's subject, and it depends on the order the
  certificates are presented in.
- **Why a limbo case is refused.** `test/limbo_test.mdk` compares only accepted
  or refused with limbo's `expected_result`, never the reason. A case limbo
  expects to fail passes when the validator refuses it by another rule:
  `rfc5280::intermediate-ca-missing-basic-constraints` and
  `rfc5280::ica-ku-keycertsign` present no intermediate, so they are refused as
  `NoIssuer` at the leaf and hold neither rule they are named for. The class of
  a refusal is pinned for the named cases of `test/chain_test.mdk` only.
- **Cost under a hostile list.** The four `Limits` are the only defence against
  a presented list built to waste the search, and no test holds the cost of a
  call. It was measured once, outside the tree, on self-issued
  certificates that share one subject: 8 to 9 times the wall for 10 times the
  presented certificates, from 1,000 to 10,000, at the defaults. The name-constraint pass at each completed path has
  no bound of its own beyond the search budget and the comparison budget of
  `withinConstraints`, and was not measured. A call judges every anchor of the
  list it is given, so the cost of a store grows with its size: the `cost:` row
  of `trust_test.mdk` holds the allocation of a call over the vendored bundle,
  as a ratio, and no wall time of a call is claimed.
- **The common name.** It is never read as an identity: a certificate with no
  subjectAltName is `NoSubjectAltName` whatever its subject says, and the
  subject's common name is not judged against a dNSName constraint. A subject
  common name that does not copy a subjectAltName entry (the CA/Browser Forum
  rule, BR 7.1.4.3) is accepted.
- **A public-suffix list.** None is consulted, so a wildcard needs two labels
  after it and nothing more, and `*.co.uk` matches `a.co.uk`.
- **IDNA.** A U-label is refused as not ASCII. A name is given as its A-labels,
  which are read as ordinary labels; their Punycode is neither decoded nor
  validated.
- **Name constraints of forms other than dNSName and iPAddress.** They are not
  evaluated: an rfc822Name, URI, directoryName, otherName, x400Address,
  ediPartyName or registeredID constraint refuses a certificate that holds a
  name of that form, which fails closed, so a certificate that satisfies a
  directoryName or an email constraint is refused all the same. The
  criticality of a nameConstraints is not judged: it is applied whether or not
  it is critical.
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
- **The roots as test data.** The bundle is the Debian `ca-certificates`
  package, 20250419+deb13u1, vendored whole under the MPL-2.0 (`vectors/LICENSE`),
  frozen at that version; `roots_test.mdk` holds what the decoders read from
  each root and that each passes the anchor rule on two dates. Whether the
  bundle may be vendored whole under that licence is the project's open
  question, and nothing here claims it.
- **Where a store's anchors came from.** `Trust "system"` is a claim any module
  that imports `systemStoreFromPem` can make about its own text: the language
  has no module-private export, so the scan of the parse holds `x509/lib` and
  `x509/shell` to `shell/roots.mdk`, and nothing holds a module of another
  project to it. The label's arithmetic (a row that names `Trust "system"` is
  what a program's manifest lists) is the compiler's; its provenance is
  self-declared.
- **Which machines `systemRoots` fits.** Its six paths are those of a Linux
  system. A host usually holds one of them, so the order of the six is held by a
  scan of the module's source, not by a host that has two; macOS and the Debian-only bundle are not claimed.
- **A skipped block.** A block the library cannot read is skipped and listed,
  and the store is used without it: a bundle that holds one root this library
  cannot read still gives a store. A caller that cares reads `skippedRoots`.
- **An expired root.** It stays in `storeAnchors` and goes unused when a path is
  judged, as the anchor rule of `lib/chain.mdk` says; no row builds a store with
  an expired root.
- **That the generators run, or give the same bytes again.** No test runs
  `roots_expected.py`, `names_vectors.py` or `signature_vectors.py`. The ledger
  holds the files, not how they were made, and the verdicts of Python and
  OpenSSL in `names.json` and `signatures.json` are what those two tools said
  when the file was written.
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
  `xcrypto`'s to refuse, and `lib/signature.mdk` does. The validator judges the
  criticality of no extension but an unknown one and the leaf's subjectAltName
  when its subject is empty: a basicConstraints that is not critical is
  accepted.
- **Identifiers `publicKeyOf` and `signatureAlgorithmOf` refuse**, by name:
  RSASSA-PSS (its parameter encodings are not decoded), Ed25519, DSA, P-192,
  P-521, secp256k1, SHA-1 and MD5. They are `Unsupported`, with the OID named,
  and `certificateFromDer` itself does not refuse them. So the validator
  refuses a certificate signed with RSASSA-PSS, with SHA-1 (an anchor's own
  signature is not read) or with a curve's other hash (P-256 with SHA-384,
  P-384 with SHA-256, either with SHA-512), and a certificate whose key is
  P-521, Ed25519 or any other it does not read, although another validator
  accepts some of these.
- **The anchor's own signature.** It is never read, so an anchor signed with
  SHA-1 is usable, and a corrupt self-signature on an anchor is not noticed.
- **Self-issued intermediates beyond `maxSelfIssued`.** They are refused,
  although RFC 5280 allows them.
- **A server certificate that is itself an anchor.** No two certificates of a
  path share a subject and a public key, so a leaf that is also one of the
  anchors has no issuer and is refused as `NoIssuer` at the leaf: a pinned
  self-signed server certificate is not accepted.
- **Policies, revocation and the leaf's purposes.** Certificate policies are
  not processed: a critical certificatePolicies refuses a path, and one that is
  not critical is not read, though its value, like that of every extension, has
  to be one DER element. Revocation is not read. A certificate with no
  extendedKeyUsage is accepted for server authentication, and so is a leaf that
  lists anyExtendedKeyUsage beside serverAuth, a leaf whose extendedKeyUsage is
  critical, a root whose extendedKeyUsage lists serverAuth and a leaf whose
  subjectAltName is critical beside a subject that is not empty.
- **The key identifiers, authorityInfoAccess, CRL distribution points and
  certificatePolicies.** They stay raw bytes in `Certificate.extensions`. The
  presence and form of an authority or subject key identifier are not checked.
- **SET OF order.** The elements of an RDN are read in the order they are
  encoded, and DER's sorted order is not checked.
- **The `critical` FALSE relaxation.** An extension that encodes `critical` as
  FALSE is read as FALSE, although DER omits a default value. That this is the
  right call for a certificate in use is a judgment, not a test.
- **That a unique identifier is a defect.** `[1]` and `[2]` are refused; RFC
  5280 § 4.1.2.8 says a CA must not generate them and that an application
  should be able to parse them.
- **A real-world certificate corpus beyond the roots.** The certificates a CA
  issued that the tree holds are the vendored roots and the chains of the
  `online::*` cases of x509-limbo, a few servers' at one commit. The rest of
  that corpus is limbo's own, and its skipped classes are not held. The other
  tests use the vendored Wycheproof SPKIs and certificates the builder or the
  generators make.
- **The interpreter.** The tests are run natively and no claim is made about
  how the interpreter runs them. The `domain:` rows can be run under it with
  `--engines eval,native`; no gate does, and the `vendored:`, `recorded:`,
  `wycheproof:`, `limbo:`, `large:` and `scaling:` rows and the boundary and
  ledger tests are native only, so nothing here states how the interpreter
  reads a 1 MiB input or a file, or runs the validator over a corpus.
- **The stdlib's `Debug` of `Bytes`.** It is quadratic, and `expectEqual`
  renders both operands even when they are equal, so a 1 MiB `Bytes` compared
  with `expectEqual` did not finish (one run, held by no test). The
  tests of 1 MiB values compare `digest`, a length and a hash, which is weaker
  than comparing the bytes.
- **That a test is turned red by a change to the code.** A row says its test
  passes, and no control that turns it red is recorded here.
- **Wall times, ratios and seconds.** Apart from the bound of 10 times that the
  scaling rows hold, no figure of that kind is claimed. What "Running the
  tests" says of `limbo_test.mdk` (minutes, about 1.6 GB) is what one run on one
  box showed.
