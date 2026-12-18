# xcrypto/

The cryptographic primitives the stdlib does not carry, for the TLS client of
`tls/`, written in Medaka. It is a separate project, outside the stdlib, so
nothing here reads as a recommendation to depend on it. The design, and the
reasons for each decision, are in [docs/design/TLS-DESIGN.md](../docs/design/TLS-DESIGN.md).

## Status: the constant-time set, and RSA and ECDSA signature verification on variable-time arithmetic

Two directories hold code. `xcrypto/lib/` holds the constant-time set: HKDF-SHA-256,
ChaCha20, Poly1305, the ChaCha20-Poly1305 AEAD, bitsliced AES-128, GHASH and the
AES-128-GCM AEAD, one record key type over the two AEADs, X25519, ECDH over P-256
and the key exchange of both groups, and the typed derivations over them, those
of the TLS 1.2 PRF among them (see "AES-128-GCM", "P-256", "The key share",
"Derivations" and "The TLS 1.2 PRF"). `xcrypto/vartime/`
holds the modules that may only ever be given public data: natural numbers,
SHA-384 and SHA-512, RSA signature verification, and ECDSA signature
verification over P-256 with SHA-256 and over P-384 with SHA-384 (see
"Variable time").

`xcrypto/lib/` holds these modules: `hkdf.mdk`, HKDF-SHA-256 (RFC 5869) over the
stdlib's HMAC; `derive.mdk`, the typed outputs of HKDF-Expand, the per-record
nonce, the shared secret of a key exchange into extract, and the HMAC tag and its verdict;
`prf.mdk`, the TLS 1.2 PRF (RFC 5246 § 5) over the stdlib's HMAC and the master
secret, key block and verify data it makes, the key block cut for the AEAD of
the suite (the two ChaCha20-Poly1305 suites of RFC 7905, the two AES-128-GCM
suites of RFC 5289, whose clauses are cited from memory), as opaque values;
`chacha20.mdk`, ChaCha20 (RFC 8439 § 2.3 and § 2.4);
`poly1305.mdk`, Poly1305 (RFC 8439 § 2.5); `words.mdk`, the word-to-bytes
serialization `chacha20.mdk`, `poly1305.mdk`, `aes.mdk`, `ghash.mdk` and
`field25519.mdk` use, and the byte-equality bit the verdicts of `hkdf.mdk` and
`derive.mdk` end in;
`chacha20_poly1305.mdk`, the AEAD of RFC 8439 § 2.8 that composes the two
ciphers; `aes.mdk`, AES-128 encryption (FIPS 197) bitsliced, with the counter-mode
keystream GCM uses; `ghash.mdk`, GHASH (SP 800-38D § 6.4) by multiplication
with holes; `aes_gcm.mdk`, the AES-128-GCM AEAD (RFC 5116 § 5.1) over the two
(FIPS 197, SP 800-38D and RFC 5116 are cited from memory; see "AES-128-GCM");
`aead.mdk`, one record key, `TrafficKey`, over ChaCha20-Poly1305 and
AES-128-GCM, with the `Aead` it was made for; `field25519.mdk`, arithmetic modulo 2^255 - 19; `x25519.mdk`, X25519
(RFC 7748 § 5) over that field and the key-agreement step TLS 1.3 calls;
`field_p256.mdk`, arithmetic modulo the prime of P-256; `p256.mdk`, ECDH over
P-256 and the validation of a peer's point (RFC 8446 § 4.2.8.2); `key_share.mdk`,
a `Group`, our key share of it, the peer's checked share and the shared secret,
with `agree`, the one place the exchange is declassified; and
`refusal.mdk`, the `Refusal` type that the entry points of `hkdf`, `chacha20`,
`poly1305`, `chacha20_poly1305`, `aes`, `ghash`, `aes_gcm`, `aead`, `x25519`,
`p256` and `key_share` return, that `vartime/rsa.mdk`,
`vartime/ec.mdk` and `vartime/ecdsa_der.mdk` return, and the length check the
`lib/` entry points share. `xcrypto/vartime/` holds `nat.mdk`, natural numbers of
any size; `sha512.mdk`, SHA-512 and SHA-384; `digest.mdk`, the selector of the
hash a signature names; `rsa.mdk`, RSA public keys and PKCS #1 v1.5 and
PSS verification; `ec.mdk`, the curves P-256 and P-384, SEC 1 public keys and
the group law; `ecdsa_der.mdk`, the strict DER reader of an `ECDSA-Sig-Value`;
and `ecdsa.mdk`, ECDSA verification (FIPS 186-5 § 6.4.2). `vartime/` reaches
`lib/` only through `lib/refusal.mdk`.
Beside them is phase 0 (design § 8):
the boundary checker that judges `lib/` and `vartime/`, the vendored Wycheproof
vectors with their loader, and the constant-time audit harness (design § 6) with its
controls, among them a generated matrix that checks the harness's `-O0`
attribution rule. The audit has been run over `lib/hkdf.mdk`, `lib/chacha20.mdk`,
`lib/poly1305.mdk`, `lib/words.mdk`, `lib/chacha20_poly1305.mdk`,
`lib/field25519.mdk`, `lib/x25519.mdk`, `lib/aes.mdk`, `lib/ghash.mdk`,
`lib/aes_gcm.mdk`, `lib/aead.mdk`, `lib/field_p256.mdk`, `lib/p256.mdk`,
`lib/derive.mdk` and `lib/prf.mdk`
(their audited entries; see "AES-128-GCM", "P-256", "Derivations" and "The TLS 1.2 PRF"),
and over no other primitive. `lib/aead.mdk` and `lib/key_share.mdk` are audited
as members of the `Derive` and `Prf` rows and have no row of their own, and the audit does not
enter `u64`, whose operations it judges as callees; so that a `U64 *` takes a
time independent of its operands, which every module that multiplies secret words
(`lib/ghash.mdk`, `lib/poly1305.mdk`, `lib/field25519.mdk`, `lib/field_p256.mdk`) relies on, is said and
not proved (see "What is not claimed").
`lib/refusal.mdk` is not an audited module: it is in the closure of the `lib/`
modules that import it, so each of their probes runs it, and every value it handles is
a public length, size or counter. No module of `vartime/` is audited, and the
audit makes no claim about any of them.

Each test file below prints its own count of tests with `medaka test <file>`.
Apart from the failing lines quoted in the control column of the ledger, only
the boundary files' counts are written down here, in one table under "Running
the boundary tests", measured once and held by no test.

| Path | Holds |
|---|---|
| `xcrypto/lib/hkdf.mdk` | HKDF-SHA-256: `extract`, `expand`, `prkFromBytes`, the opaque `Prk`, and `extractWith`, `prkCheck` and `prkMatches` (see "HKDF-SHA-256", "Derivations") |
| `xcrypto/lib/derive.mdk` | the opaque `Iv` and `MacKey`; `expandPrk`, `expandTrafficKey` (a `TrafficKey` of an `Aead`, at its key length), `expandIv`, `expandMacKey`, `recordNonce`, `explicitNonce` (the nonce of a TLS 1.2 AES-128-GCM record from a salt held as an `Iv` and 8 explicit bytes), `extractShared` (over a `Prk` and a `SharedSecret`, with no `Result`), `mac`, `macCheck`, `macVerify`, `ivCheck`, `ivMatches` and `ivFromBytes`, the one constructor of an `Iv` from bytes (see "Derivations") |
| `xcrypto/lib/prf.mdk` | the TLS 1.2 PRF and what it derives: the opaque `MasterSecret`, `masterSecret` (over a `SharedSecret`, with no `Result`), `masterOfShared` (over bytes, for the known-answer rows), `KeyBlock` and `keyBlock` (cut for an `Aead`: 88 bytes for ChaCha20-Poly1305, 40 for AES-128-GCM), `clientVerifyData`, `serverFinishedCheck`, `serverFinishedMatches`, `masterCheck` and `masterMatches` (see "The TLS 1.2 PRF") |
| `xcrypto/lib/chacha20.mdk` | ChaCha20: `keyFromBytes`, `nonceFromBytes`, `block`, `encrypt` and the opaque `Key` and `Nonce` (see "ChaCha20") |
| `xcrypto/lib/poly1305.mdk` | Poly1305: `oneTimeKeyFromBytes`, `mac` and the opaque `OneTimeKey`; the bounds table is in its module doc, section "Bounds" (see "Poly1305") |
| `xcrypto/lib/chacha20_poly1305.mdk` | the AEAD: `aeadKeyFromBytes`, `aeadNonceFromBytes`, `aeadNonceBytes` (the 12 public bytes of a nonce), `seal`, `open`, `tagCheck` and the opaque `AeadKey` and `AeadNonce` (see "ChaCha20-Poly1305") |
| `xcrypto/lib/aes.mdk` | AES-128 encryption, bitsliced: `aesKeyFromBytes`, `encryptBlock`, `ctr32`, `zeroBytes` and the opaque `AesKey` (see "AES-128-GCM") |
| `xcrypto/lib/ghash.mdk` | GHASH: `hashKeyFromBytes`, `ghash` and the opaque `HashKey` (see "AES-128-GCM") |
| `xcrypto/lib/aes_gcm.mdk` | the AEAD: `gcmKeyFromBytes`, `gcmNonceFromBytes`, `seal`, `open`, `tagCheck` and the opaque `GcmKey` and `GcmNonce` (see "AES-128-GCM") |
| `xcrypto/lib/aead.mdk` | one record key over the two AEADs: the public `Aead` (`ChaCha20Poly1305`, `Aes128Gcm`), the opaque `TrafficKey`, `keyLength`, `trafficKeyFromBytes`, `aeadOf`, `seal` and `open` (see "AES-128-GCM") |
| `xcrypto/lib/x25519.mdk` | X25519: `privateKeyFromBytes`, `publicKeyFromBytes`, `publicKeyBytes`, `publicKey`, `scalarMult`, `zeroCheck`, `sharedSecret` and the opaque `PrivateKey` and `PublicKey` (see "X25519") |
| `xcrypto/lib/field25519.mdk` | arithmetic modulo 2^255 - 19 on ten limbs: `fromBytes`, `toBytes`, `add`, `sub`, `mul`, `square`, `mulSmall`, `invert`, `cswap` and the opaque `Fe`; the bounds table is in its module doc, section "Bounds" (see "Field arithmetic modulo 2^255 - 19") |
| `xcrypto/lib/field_p256.mdk` | arithmetic modulo the prime of P-256 on nine 29-bit limbs, Montgomery form: `fromBytes`, `toBytes`, `zero`, `one`, `add`, `sub`, `mul`, `square`, `invert`, `select`, `isZero` and the opaque `Fe256`; the bounds table is in its module doc (see "P-256") |
| `xcrypto/lib/p256.mdk` | ECDH over P-256: `privateKeyFromBytes`, `scalarCheck`, `publicKey`, `publicKeyBytes`, `publicKeyFromBytes` (the validation of a peer's point), `scalarMult`, `infinityCheck`, `sharedPointX`, `sharedSecret` and the opaque `PrivateKey`, `PublicKey` and `SharedPoint` (see "P-256") |
| `xcrypto/lib/key_share.mdk` | the key exchange of a handshake over X25519 or P-256: the public `Group`, the opaque `KeyShare`, `PeerShare` and `SharedSecret`, `keyShareOf`, `candidatesRefused`, `shareGroup`, `publicShare`, `peerShareOf`, `shared`, `sharedCheck`, `agree` and `sharedSecretBytes` (see "The key share") |
| `xcrypto/lib/words.mdk` | little-endian `U32` words to and from bytes with every byte masked: `loadLE`, `storeLE` (see "ChaCha20"); and `isZero`, the bit that is 1 exactly when a `U32` accumulator is 0, which `tagCheck` and `zeroCheck` end in (see "ChaCha20-Poly1305", "X25519"); and `equalBit`, the bit that is 1 when two byte strings of equal length are equal, which `prkCheck`, `macCheck` and `ivCheck` end in (see "Derivations") |
| `xcrypto/lib/refusal.mdk` | `Refusal` (`WrongLength`, `TooShort`, `OutOfRange`, `NotOdd`, `CounterExhausted`, `ZeroSharedSecret`, `WrongByte`, `NotBelow`, `NotOnCurve`, `NotDer`, `SharedPointAtInfinity`, `GroupMismatch`), its `Display`, and `exactLength`, the one length check of the key, nonce and one-time-key constructors. `WrongByte`, `NotBelow` and `NotOnCurve` are raised in `vartime/` and in `lib/p256.mdk`, `NotOdd` and `NotDer` only in `vartime/`, `SharedPointAtInfinity` by `lib/p256.mdk` and `GroupMismatch` by `lib/key_share.mdk`. The one `lib/` file `vartime/` loads |
| `xcrypto/vartime/nat.mdk` | natural numbers of any size on public data: the opaque `Nat`, `zero`, `one`, `ofInt`, `fromBytesBE`, `toBytesBE`, `bitLength`, `isOdd`, `add`, `sub`, `mul`, `divMod`, `modPow` and `impl Ord Nat`; the bounds table is in its module doc, section "Bounds" (see "Natural numbers") |
| `xcrypto/vartime/sha512.mdk` | `sha512` and `sha384` (FIPS 180-4 § 6.4 and § 6.5) (see "SHA-384 and SHA-512") |
| `xcrypto/vartime/digest.mdk` | `HashAlg` (`Sha256`, `Sha384`, `Sha512`), `digest` and `digestLength`: the hash a signature names; SHA-256 is the stdlib's `crypto.sha256` |
| `xcrypto/vartime/rsa.mdk` | RSA public keys and verification: the opaque `RsaPublicKey`, `publicKeyFromParts`, `modulusBits`, `verifyPkcs1v15` and `verifyPss` (see "RSA verification") |
| `xcrypto/vartime/ec.mdk` | the curves P-256 and P-384 and their group law on public points: `Curve` (`P256`, `P384`), the opaque `Point`, `pointFromSec1`, `pointToSec1`, `pointCurve`, `coordinateLength`, `generator`, `order`, `negate`, `add` and `mulAdd`; the module doc states the formulas' sources, the special cases and the cofactor argument (see "Elliptic curves") |
| `xcrypto/vartime/ecdsa_der.mdk` | the strict DER reader of an `ECDSA-Sig-Value`: `signatureFromDer`; the module doc lists the X.690 rule behind each refusal (see "ECDSA signatures") |
| `xcrypto/vartime/ecdsa.mdk` | ECDSA verification, FIPS 186-5 § 6.4.2: `curveHash` and `verifyEcdsa`; the module doc lists the steps in order and the checks no input holds (see "ECDSA signatures") |
| `xcrypto/testkit/boundary.mdk` | the boundary checker: decides whether a project's pure directories are pure, and the three registered instances (`xcryptoBoundary`, `x509Boundary`, `tlsBoundary`) |
| `xcrypto/testkit/compiler_view.mdk` | what the checker and the audit read: runs `medaka check`, `medaka check --json` and `medaka snapshot` on a module, reads their output, and reads a parse's `DUse` node (`Use`, `useModule`, `strOf`) |
| `xcrypto/testkit/provenance.mdk` | the ledger check: decides whether vendored vector files are the files their ledger rows name |
| `xcrypto/testkit/wycheproof.mdk` | the loader: reads a Wycheproof suite into typed cases; and what the vector tests share: where the vendored suites live (`suiteDir`, `suitePath`, `vendoredSuites`, the file names that start with a prefix), grading, counting by verdict (`valid`, `acceptable`, `invalid`) and flag (`Counts`, `countsOf`, `sumCounts`), the `SuiteRow` a test grades a suite by (`gradeSuite`, `rowsCases`, `expectSuitesTogether`, which holds that a family's rows are all its vendored suites and sum to the loaded cases), the rows of the two ECDSA suites (`ecdsaP256Row`, `ecdsaP384Row`) and the flag names they count (`ecdsaFlagNames`), classing a hex field by length, naming a case by its `tcId` (`caseAt`), the RSA group reader (`rsaKeyParts`, `groupSha`), the EC group reader (`ecKeyParts`: a group's curve name and its `uncompressed` point), labelled rows with a non-empty guard (`expectRows`), the small DER builder the ECDSA signature tests share (`bytesOf`, `lenField`, `tlv`, `integerOf`, `seqOf`, `sigOf`, `asBytes`) and the public byte patterns (`pattern`, `strided`, `zeros`, and `patternBits`, a number of an exact bit length). It imports no verifier and no module of `vartime/`: a vector test of `lib/` that imports it loads none |
| `xcrypto/testkit/rsa_grading.mdk` | what the two RSA vector tests share and that needs a verifier: the Wycheproof hash name as a `HashAlg` (`hashOf`), a group's `RsaPublicKey` (`keyOf`), the grading of one case under a verifier (`Verifier`, `gradeRsaCase`), one valid case of a vendored suite with its key, message and signature (`Sample`, `sampleOf`), and the domain rows both tests state once: `answers`, `asK` and `expectLengthRows`, `expectValueRows`, `expectMessageRows` and `expectHashMatrix`. It imports `vartime.digest`, `vartime.nat` and `vartime.rsa`, so only the two RSA vector tests and its own sibling load them through it |
| `xcrypto/testkit/refnum.mdk` | the one test-only whole-number reference: little-endian digit lists in base 1024, which shares no width with any limb of `lib/` or `vartime/`; `Whole`, `ofInt`, `fromBytesLE`, `toBytesLE`, `fromBytesBE`, `toBytesBE`, `plus`, `minus`, `times`, `timesSmall`, `divMod` (general quotient and remainder, shift and subtract), `pow2`, `reduceMersenne` (modulo `2^k - c`), `power`, `powerNum` and `inverse`, and for `2^255 - 19` the names `p25519`, `modP25519`, `inverseP25519` and `decodeLE255` (32 bytes with bit 255 masked, not reduced); equality is the derived `Eq` of `Whole`. The Poly1305, field and X25519 tests, `nat_test.mdk` and `ec_test.mdk` compare against it |
| `xcrypto/testkit/timing.mdk` | the seconds a computation takes, for the tests that compare two runs: `timed` (a thunk's result with the time it took), `faster` (the run with fewer seconds, the first on a tie) and `bestOf n run` (the fastest of `n` runs, with that run's result). It imports only the stdlib's `time`. The scaling rows of `sha512_vectors_test.mdk`, `ec_test.mdk`, `ecdsa_der_test.mdk` and `ecdsa_vectors_test.mdk` and the order row of the last call it (see "Variable time") |
| `xcrypto/testkit/scratch.mdk` | test support: builds scratch trees, grades a `Report`, writes a project manifest, and holds `mustRefuse`, the fixture of a secret type. It shows the type has none of the interfaces a list names (`forbiddenInterfaces`: `Eq`, `Debug`, `Display`, `Hashable`; `arithmeticInterfaces`: `Num`, `Ord`), the list being a parameter, and that no module under any pure directory (`lib/` and `vartime/`) has an `impl` of any interface or a `deriving` for the type or for an alias of it (`implFreeIn`, which takes the list of directories and reads the compiler's parse of every `.mdk` there); imported by the tests only |
| `xcrypto/testkit/derive_fixtures.mdk` | the public inputs `derive_test.mdk` and `constant_time_derive_test.mdk` share: the byte pattern, the PRK, the `info` of each length, the sequence numbers, the peer's public value and a `seal` that turns a nonce into bytes a row can compare (see "Derivations") |
| `xcrypto/testkit/aes_reference.mdk` | the test-local oracles of AES-128 and GCM, over public data only and sharing no code with `lib/aes.mdk` or `lib/ghash.mdk`: `sbox` (computed from the GF(2^8) inverse and the affine map, never typed in), `tableEncrypt`, `tableCtr`, `counterBlock`, `bitGhash` (one bit at a time), `tableGcmSeal`, the four GCM test cases `gcmTestCases`, and `tableFree`, the parse-level rule that a module declares no table, with the helpers its tests share (see "AES-128-GCM") |
| `xcrypto/testkit/ct_rows.mdk` | test support for the audit rows: reads an `Audit` (`findingsOf`, `clean`, `redAudit`, `stdoutLines`), grades the row of one audited primitive (`primitiveRow`, `primitiveRowWith`) and a mutant of a real module in a scratch copy (`mutantAudit`); imported by `constant_time_test.mdk` and `constant_time_x25519_test.mdk` |
| `xcrypto/testkit/ct_audit.mdk` | the constant-time audit: builds a probe program against the taint shim, runs it under memcheck, reads its kept IR, and reports which findings the probe's secrets raise |
| `xcrypto/testkit/ct_shim.c` | the taint shim the audit links into the probe's runtime object: five C functions a probe declares as externs (see "Constant time") |
| `xcrypto/testkit/boundary_test.mdk`, `compiler_view_test.mdk`, `provenance_test.mdk`, `wycheproof_test.mdk`, `rsa_grading_test.mdk`, `refnum_test.mdk`, `timing_test.mdk`, `scratch_test.mdk`, `ct_audit_test.mdk` | each module's tests, over synthetic input and over the real vectors; `refnum_test.mdk` checks each operation, `divMod` and the big-endian conversions included, against `Int` arithmetic below 2^30 and against identities above it; `timing_test.mdk` holds `faster`, `bestOf` and `timed` over thunks whose work differs by a factor of a million; `wycheproof_test.mdk` also holds the RSA and EC group readers, `expectRows`, the DER builder, `patternBits` and `expectSuitesTogether`, and the helpers that count and find vendored suites; `rsa_grading_test.mdk` holds the tests of `hashOf`, `keyOf`, `gradeRsaCase` and `sampleOf` over groups built in the test, and the domain rows are exercised by the two RSA vector tests that call them; `scratch_test.mdk` holds the no-impl check of `scratch.mdk` over synthetic libs, in one pure directory and in a second; `ct_audit_test.mdk` holds the harness's arms one by one, over synthetic memcheck logs, IR and stacks |
| `xcrypto/test/boundary_test.mdk`, `xcrypto/test/vector_provenance_test.mdk` | the tests that apply the checkers to scratch trees and to the real tree; `boundary_test.mdk` also holds the real-tree test of what each `vartime/` module loads of `lib/` and its control (see "Variable time") |
| `xcrypto/test/boundary_deps_test.mdk` | the dependency rule over a generated matrix of scratch trees, and `manifestProbes` over one (see "The matrix") |
| `xcrypto/test/refusal_test.mdk` | `exactLength` over every length, and the one place the text of each `Refusal` constructor is pinned, `WrongLength` and `TooShort` for one byte included |
| `xcrypto/test/constant_time_test.mdk` | the audit's controls: scratch subjects C1 to C19, each built and run under memcheck, each seen to raise (or not raise) the finding it exists for; the `HKDF`, `Words`, `ChaCha20`, `Poly1305` and `AEAD` rows, the audit over the five audited `lib/` modules; and two mutants of the real modules, `ChaCha20 mutant` and `HKDF mutant` |
| `xcrypto/test/constant_time_x25519_test.mdk` | the audit over the two modules of the X25519 family, in a file of its own so the ladder's cost stays out of the one above: the `Field25519` and `X25519` rows, and two mutants of each real module (see "Field arithmetic modulo 2^255 - 19" and "X25519") |
| `xcrypto/test/ct_matrix_test.mdk` | the attribution matrix: a generated scratch project with one audited module per cell of function kind, call position and inline depth, built once per level and graded cell by cell against the expected outcome of its kind and position, and the same matrix with a mask blend in place of the secret `if` (see "The attribution matrix") |
| `xcrypto/test/aes_test.mdk` | `lib/aes.mdk` against FIPS 197 Appendices B and C.1, the table-driven reference, Python's `cryptography`, its counter and length limits, linear time, and the table-free rule green on the module and red on three mutants (see "AES-128-GCM") |
| `xcrypto/test/aes_gcm_test.mdk` | `lib/ghash.mdk`, `lib/aes_gcm.mdk` against the GCM test cases 1 to 4, the bit-serial and table-driven references, Python's `cryptography`, tamper rows for `open` and `tagCheck`, linear time, the must-refuse fixtures for `HashKey`, `GcmKey` and `GcmNonce`, and the table-free rule over both modules with two GHASH mutants (see "AES-128-GCM") |
| `xcrypto/test/aead_test.mdk` | `lib/aead.mdk`: each arm agrees with its module, `keyLength`, `aeadOf`, lengths refused, a sealed input of one AEAD opens under no key of the other, and the must-refuse fixture for `TrafficKey` (see "AES-128-GCM") |
| `xcrypto/test/constant_time_aes_test.mdk` | the `AES` row, the audit over `lib/aes.mdk`, and two mutants of the real module; a file of its own (see "AES-128-GCM") |
| `xcrypto/test/constant_time_gcm_test.mdk` | the `AES-GCM` row, the audit over `lib/aes_gcm.mdk` and `lib/ghash.mdk`, and three mutants of the real modules; a file of its own (see "AES-128-GCM") |
| `xcrypto/test/derive_test.mdk` | the agreement of each `lib/derive.mdk` export with the primitives it is made of, the verdicts, `equalBit`, and the must-refuse fixture for `Iv` and `MacKey` (see "Derivations") |
| `xcrypto/test/constant_time_derive_test.mdk` | the `Derive` row, the audit over `lib/derive.mdk` and its dependencies, and four mutants of the real modules; a file of its own, like X25519's (see "Derivations") |
| `xcrypto/test/prf_test.mdk` | `lib/prf.mdk` against two independent PRFs, a test-local reference PRF over the stdlib's HMAC, the verdicts, and the must-refuse fixture for `MasterSecret` and `KeyBlock` (see "The TLS 1.2 PRF") |
| `xcrypto/test/constant_time_prf_test.mdk` | the `Prf` row, the audit over `lib/prf.mdk` and its dependencies, and two mutants of the real module; a file of its own, like the `Derive` row's |
| `xcrypto/test/ct/derive_probe.mdk` | the probe of the `Derive` row: a tainted PRK, salt and private key, and every audited entry of `lib/derive.mdk`, with `lib.aead.seal` under the `TrafficKey` of each `Aead` |
| `xcrypto/test/ct/prf_probe.mdk` | the probe of the `Prf` row: a tainted X25519 key into `shared` and `masterSecret` (the P-256 arm over public bytes), and every audited entry of `lib/prf.mdk` over the master secret it makes, the key block of each `Aead` with `lib.aead.seal` under its write keys |
| `xcrypto/test/ct/aes_probe.mdk` | the probe of the `AES` row: a tainted key and tainted plaintext through `encryptBlock` and `ctr32` |
| `xcrypto/test/ct/aes_gcm_probe.mdk` | the probe of the `AES-GCM` row: a tainted key, plaintext and GHASH input through `seal`, `ghash` and `tagCheck` |
| `xcrypto/test/ct/hkdf_probe.mdk` | the probe of the `HKDF` row: tainted salts, input keying material and PRK, the length classes of "HKDF-SHA-256", and the rows that reach SHA-256's two-block padding |
| `xcrypto/test/ct/words_probe.mdk` | the probe of the `Words` row: 16 tainted bytes loaded as four words and stored back in three shapes |
| `xcrypto/test/ct/chacha20_probe.mdk` | the probe of the `ChaCha20` row: a tainted key and tainted messages of 0, 1, 63, 64, 65 and 130 bytes |
| `xcrypto/test/ct/poly1305_probe.mdk` | the probe of the `Poly1305` row: a tainted one-time key and tainted messages of 0, 1, 15, 16, 17 and 64 bytes |
| `xcrypto/test/ct/aead_probe.mdk` | the probe of the `AEAD` row: `seal` over a tainted key and plaintext, and `tagCheck` over a tainted key, for plaintexts of 0, 1, 63, 64, 65 and 130 bytes and `aad` of 0, 1, 16 and 17 |
| `xcrypto/test/ct/field25519_probe.mdk` | the probe of the `Field25519` row: tainted encodings below `p`, in `[p, 2^255)`, with bit 255 set and zero, through every export, and `cswap` under a tainted mask of 0 and of all ones |
| `xcrypto/test/ct/x25519_probe.mdk` | the probe of the `X25519` row: a tainted private key, `publicKey`, and `scalarMult` and `zeroCheck` over five classes of public `u` |
| `xcrypto/test/field_p256_test.mdk` | `lib/field_p256.mdk` against `testkit.refnum` over the edges, values past p and a grid, against pure-Python values, `select` and `isZero`, the table-free rule green on the module and red on a mutant, and the must-refuse fixture for `Fe256` (see "P-256") |
| `xcrypto/test/p256_test.mdk` | `lib/p256.mdk` against `vartime/ec.mdk` over a grid, against pure-Python values, every refusal class of `publicKeyFromBytes` beside its accepted counterpart, `ecdh_secp256r1_ecpoint_test.json` and the plain-prefix cases of `ecdh_secp256r1_test.json`, the cost against X25519's, the table-free rule, and the must-refuse fixture for `PrivateKey`, `PublicKey` and `SharedPoint` (see "P-256") |
| `xcrypto/test/key_share_test.mdk` | `lib/key_share.mdk`: `agree` against each group's own shared secret, the candidate rule, every refusal beside its counterpart, a key share and a peer share of two groups, the table-free rule, and the must-refuse fixture for `KeyShare`, `PeerShare` and `SharedSecret` (see "The key share") |
| `xcrypto/test/constant_time_p256_test.mdk` | the `FieldP256` and `P256` rows, the audit over `lib/field_p256.mdk` and `lib/p256.mdk`, and three mutants of each real module; a file of its own (see "P-256") |
| `xcrypto/test/ct/field_p256_probe.mdk`, `xcrypto/test/ct/p256_probe.mdk` | the probes of those rows: tainted elements and masks through every export of `lib/field_p256.mdk`, and tainted keys through `publicKey`, `scalarMult`, `sharedPointX`, `infinityCheck` and `scalarCheck` |
| `xcrypto/test/aes_gcm_wycheproof_test.mdk` | grades every case of `aes_gcm_test.json` through the loader, in one of three classes by key and nonce length (see "The vendored suites") |
| `xcrypto/test/hkdf_vectors_test.mdk` | grades every case of `hkdf_sha256_test.json` through the loader, and holds the must-refuse fixture for `Prk` |
| `xcrypto/test/chacha20_vectors_test.mdk` | grades the valid cases of `chacha20_poly1305_test.json` through the loader (the invalid ones are counted, not graded), and holds the must-refuse fixture for `Key` and `Nonce` |
| `xcrypto/test/poly1305_vectors_test.mdk` | grades the valid cases of `chacha20_poly1305_test.json` through the loader against `mac` over the RFC 8439 § 2.8 input (the invalid ones are counted, not graded); holds a test-local reference Poly1305 over `testkit.refnum`, the constructed inputs that reach the final carries and subtraction, and the must-refuse fixture for `OneTimeKey` |
| `xcrypto/test/aead_vectors_test.mdk` | grades every case of `chacha20_poly1305_test.json` through the loader: the valid ones `seal` to `ct ++ tag` and `open` back to `msg`, the `InvalidNonceSize` ones are refused by `aeadNonceFromBytes`, the rest by `open`; holds the hostile-input tests and the must-refuse fixture for `AeadKey` and `AeadNonce` |
| `xcrypto/test/field25519_test.mdk` | grades `lib/field25519.mdk` against `testkit.refnum`: every operation over public patterns and over the extreme elements the bounds table admits, `toBytes . fromBytes` for every encoding class, `invert`, `cswap` under masks 0 and all ones and under masks that mix limbs when read whole; holds the must-refuse fixture for `Fe` |
| `xcrypto/test/x25519_vectors_test.mdk` | grades every case of `x25519_test.json` through the loader under the verdict mapping of "X25519", an independent X25519 over `testkit.refnum` on a stride of the cases and on constructed keys, the hostile-input tests, `zeroCheck` over each single non-zero byte, and the must-refuse fixture for `PrivateKey` and `PublicKey` |
| `xcrypto/test/nat_test.mdk` | grades `vartime/nat.mdk` against `testkit.refnum` over public patterns of 0 to 8192 bits and all-ones values, every operation over every pair; holds the constructed divisions that reach algorithm D's add-back and double correction, `modPow` at 2048 bits, and the domain table of every export (see "Natural numbers") |
| `xcrypto/test/sha512_vectors_test.mdk` | grades `vartime/sha512.mdk` through a test-local HMAC against every case of `hmac_sha384_test.json` and `hmac_sha512_test.json`, holds that `vartime/digest.mdk` selects the hash it names, and holds that `sha512` takes linear time (see "SHA-384 and SHA-512") |
| `xcrypto/test/rsa_pkcs1_vectors_test.mdk` | grades `verifyPkcs1v15` against the nine `rsa_signature_*` suites, and holds the domain table of `publicKeyFromParts` and `verifyPkcs1v15`, whose signature, message and hash rows are the shared ones of `testkit/rsa_grading.mdk` (see "RSA verification") |
| `xcrypto/test/rsa_pss_vectors_test.mdk` | grades `verifyPss` against the six `rsa_pss_*` suites, asserts every group's `sLen` and `mgfSha`, and holds the PSS domain rows, the same shared rows as the PKCS #1 file (see "RSA verification") |
| `xcrypto/test/ec_test.mdk` | grades `vartime/ec.mdk` against a test-local affine reference over `testkit.refnum` (single additions and multiplications by short scalars), by group identities for full-size scalars, and by derivation for the constants; holds the domain table of `pointFromSec1`, `add` and `mulAdd` with each `Refusal` pinned, and the scaling row of `mulAdd`'s scalar reduction (see "Elliptic curves") |
| `xcrypto/test/ecdsa_der_test.mdk` | grades `vartime/ecdsa_der.mdk` over encodings built in the test, one row for each rule of its module doc, and over the signatures of both vendored ECDSA suites (the refusals by class, and each suite's counts by verdict and by each of the 17 flags); pins the text of the two refusals whose words come from a template; holds the scaling row of the reader (see "ECDSA signatures") |
| `xcrypto/test/ecdsa_vectors_test.mdk` | grades `verifyEcdsa` against every case of both vendored ECDSA suites, with the counts by verdict and flag per suite, and holds the domain rows built from one valid case of each suite, the scaling row of the range checks and the time row that an `r` of 512 KiB is refused faster than an in-range verify (see "ECDSA signatures") |
| `xcrypto/test/VECTORS.toml` | the ledger of the vendored vectors |
| `xcrypto/test/vectors/wycheproof/` | the vendored Wycheproof suites and their `LICENSE`; the table under "The vendored suites" names what reads each |

The Wycheproof vectors are at upstream commit
`65ca494727a52944c204441c860b039e6786b99b` of `C2SP/wycheproof`, directory
`testvectors_v1`, under Apache 2.0. The licence is vendored beside them, as
`xcrypto/test/vectors/wycheproof/LICENSE`.

### The vendored suites

Each file's case count is its `numberOfTests`, which
`xcrypto/testkit/wycheproof_test.mdk` holds equal to the cases the loader
reads:

```sh
grep -H '"numberOfTests"' xcrypto/test/vectors/wycheproof/*.json
```

The ledger, `xcrypto/test/VECTORS.toml`, has a row for each file and for the
`LICENSE`. The table gives, for each family of files, what reads it and the sum of
its files' `numberOfTests` lines; no total over the families is stated.

No test types a count of files or of suites: they derive both from the directory
and the ledger. This README does write the counts of the vendored suites it
describes ("the nine `rsa_signature_*` suites", "the six `rsa_pss_*` suites"),
and those are census figures read off the data, which no assertion types. The number of
vendored files is the length of the directory walk of
`xcrypto/test/vector_provenance_test.mdk`, which the ledger's rows must equal;
the number of `.json` suites is the loader's, compared with the directory's; and
for each RSA family, and for the ECDSA family, the number of suite rows and the
sum of the rows' counts by verdict are compared with the directory and with the
loaded cases (see "RSA verification" and "ECDSA signatures"). What is typed is each suite's own split of its cases by verdict
and flag: the vendored data's, in one `SuiteRow` per suite.

| Files | Cases | Read by |
|---|---|---|
| `hkdf_sha256_test.json` | 86 | `hkdf_vectors_test.mdk` |
| `chacha20_poly1305_test.json` | 325 | `chacha20_vectors_test.mdk`, `poly1305_vectors_test.mdk`, `aead_vectors_test.mdk` |
| `x25519_test.json` | 518 | `x25519_vectors_test.mdk` |
| `hmac_sha384_test.json`, `hmac_sha512_test.json` | 174 each | `sha512_vectors_test.mdk` |
| the nine `rsa_signature_{2048,3072,4096}_sha{256,384,512}_test.json` | 2330 | `rsa_pkcs1_vectors_test.mdk` |
| the six `rsa_pss_*_test.json` | 785 | `rsa_pss_vectors_test.mdk` |
| `ecdsa_secp256r1_sha256_test.json`, `ecdsa_secp384r1_sha384_test.json` | 484 and 504 | `ecdsa_der_test.mdk` (the signatures), `ecdsa_vectors_test.mdk` (every case) |
| `aes_gcm_test.json` | 316 | `aes_gcm_wycheproof_test.mdk` |
| `ecdh_secp256r1_ecpoint_test.json` | 355 | `p256_test.mdk` |
| `ecdh_secp256r1_test.json` | 612 | `p256_test.mdk` (the cases with the plain named-curve prefix are graded, the rest counted) |

Both ECDSA suites carry DER signatures (schema `ecdsa_verify_schema_v1.json`).
The other ECDSA suites at the pinned commit (other hash pairs, and the P1363
signature forms) are not vendored.

## Running the tests

None of these tests is enrolled in a CI gate, so nothing runs them unless you
do. Run one by hand from the repository root, with `MEDAKA_ROOT` set to it:

```sh
MEDAKA_ROOT="$PWD" ./medaka test xcrypto/test/boundary_test.mdk
```

The same form runs each test file in the table above. The boundary tests spawn
`medaka check` and `medaka snapshot`, so they need the built `./medaka`.

`medaka test --engines eval,native` does not run any of these files under the
interpreter: a file whose `test` declarations reach `readFile` or `getEnv`, as
every file here does, is refused as a whole by the eval engine, which binds
neither (`compiler/tools/test_cmd.mdk`, the capability gate). Run them natively,
which is what plain `medaka test` does for them.

`xcrypto/test/constant_time_test.mdk`, `xcrypto/test/constant_time_x25519_test.mdk`,
`xcrypto/test/constant_time_derive_test.mdk`, `xcrypto/test/constant_time_prf_test.mdk`,
`xcrypto/test/constant_time_aes_test.mdk`, `xcrypto/test/constant_time_gcm_test.mdk`, `xcrypto/test/constant_time_p256_test.mdk`
and `xcrypto/test/ct_matrix_test.mdk` also spawn `medaka build`, clang, `ld`
and valgrind, and run on Linux only. They need `valgrind`, the header
`valgrind/memcheck.h`, `clang` and `ld` on the path. Without any of them their
tests fail, naming the tool, and do not skip, because a skipped test would
leave the ledger below citing a test that did not run. The one toolchain test
of `xcrypto/testkit/ct_audit_test.mdk` runs `valgrind --version` and
`clang --version` before it names a tool that does not exist, so it fails
without those two as well. No other test of that file spawns anything.

Some files are slow. `xcrypto/test/constant_time_test.mdk` builds its
toolchain once per test, so a single control runs alone with `--filter`, for
example `MEDAKA_ROOT="$PWD" ./medaka test --filter C8 xcrypto/test/constant_time_test.mdk`
or `--filter HKDF:`, `--filter Words`, `--filter ChaCha20:`, `--filter Poly1305`,
`--filter AEAD`. `xcrypto/test/constant_time_x25519_test.mdk` runs with
`--filter "Field25519:"`, `--filter "Field25519 mutant"`, `--filter "X25519:"`
and `--filter "X25519 mutant"`; `xcrypto/test/constant_time_aes_test.mdk` and
`xcrypto/test/constant_time_gcm_test.mdk` with `--filter "AES:"`,
`--filter "AES mutant"`, `--filter "AES-GCM:"` and `--filter "AES-GCM mutant"`;
`xcrypto/test/ct_matrix_test.mdk` with
`--filter "the matrix:"` and `--filter "the noise matrix"`;
`xcrypto/test/x25519_vectors_test.mdk` is slow because of its reference, and
`--filter "every case of x25519_test.json"` runs the 518 cases of the library
without it, `--filter "the reference reproduces"` the stride of 144 of the reference, and
`--filter must-refuse` the fixture. `xcrypto/test/nat_test.mdk` spends most of
its time in the reference's `modPow`, and `--filter "modPow at 2048"` runs those
five tests alone. `xcrypto/test/rsa_pkcs1_vectors_test.mdk` runs one suite with
`--filter rsa_signature_2048_sha256` and the key and signature rows with
`--filter publicKeyFromParts` and `--filter verifyPkcs1v15`;
`xcrypto/test/rsa_pss_vectors_test.mdk` one suite with `--filter rsa_pss_4096_sha512`.
`xcrypto/test/boundary_test.mdk` runs the two real-tree tests, the arm and the
closure test, with `--filter "real tree"` (20 s).
`xcrypto/test/ec_test.mdk` spends most of its time in the reference's Fermat
inversions; its key and domain rows run with `--filter pointFromSec1` (4 s), the
constants with `--filter "the constants"` (4 s) and the scalar-reduction row
with `--filter "mulAdd reduces"` (4 s). `xcrypto/test/ecdsa_der_test.mdk` runs
the two vendored suites with `--filter "counted classes"` (3 s) and its scaling
row with `--filter "linear time"` (3 s). `xcrypto/test/ecdsa_vectors_test.mdk`
runs one suite with `--filter ecdsa_secp256r1_sha256` (14 s) or
`--filter ecdsa_secp384r1_sha384` (30 s), and its scaling row and its order
row with `--filter "512 KiB"` (6 s). The wall times below were each measured once, one
file after another, under `nice`, on a 12-core box shared with other work (so
these are not quiet-box figures), including `medaka test`'s own compile of the
file; the `--filter` times above are of the same kind:

| File | Wall time |
|---|---|
| `xcrypto/test/constant_time_test.mdk`, the whole file | 287 s |
| `xcrypto/test/constant_time_x25519_test.mdk`, the whole file | 79 s |
| `xcrypto/test/ct_matrix_test.mdk`, the whole file | 36 s |
| `xcrypto/test/x25519_vectors_test.mdk`, the whole file | 51 s |
| `xcrypto/test/nat_test.mdk`, the whole file | 106 s |
| `xcrypto/test/rsa_pkcs1_vectors_test.mdk`, the whole file | 33 s |
| `xcrypto/test/rsa_pss_vectors_test.mdk`, the whole file | 14 s |
| `xcrypto/test/boundary_test.mdk`, the whole file | 61 s |
| `xcrypto/test/sha512_vectors_test.mdk`, the whole file | 4 s |
| `xcrypto/test/ec_test.mdk`, the whole file | 48 s |
| `xcrypto/test/ecdsa_der_test.mdk`, the whole file | 3 s |
| `xcrypto/test/ecdsa_vectors_test.mdk`, the whole file | 42 s |

Another box or another load moves those figures. The harness is the cost of
one more primitive, because each adds a row that builds and runs two probe
binaries; the X25519 family has its own file so that its ladder's cost stays
out of `constant_time_test.mdk`.

## What the checker is

`boundary.mdk` decides whether a project's pure directories are pure. A
directory is pure when no module under it performs or names a host effect. A
project is described by a `Boundary` value, and `registered` lists the three
instances, one per project:

- `xcryptoBoundary` makes `lib/` and `vartime/` pure and allows them no host
  label at all. It lets `lib/` load files from `lib/`, and `vartime/` from
  `lib/` and `vartime/`. It fences `lib/` off from `vartime/` and from
  `testkit/`, and `vartime/` off from `testkit/`. It has no dependency. The
  checker lets `vartime/` load any `lib/` module. The narrower rule that it
  loads only `lib/refusal.mdk` is not the checker's; a real-tree test holds it
  (see "Variable time").
- `x509Boundary` makes `x509/lib/` pure, fenced off from `x509/testkit/`. It may
  load `x509/lib/`, `xcrypto/lib/` and `xcrypto/vartime/`.
- `tlsBoundary` makes `tls/lib/` pure, fenced off from `tls/testkit/`. It may
  load `tls/lib/`, `xcrypto/lib/` and `x509/lib/`. It reaches `xcrypto/vartime/`
  only through `x509/lib/`, and a `tls/lib/` module that spells
  `xcrypto.vartime...` is a finding.

The checker reads the compiler's own view of each pure module, and has no lexer
for source of its own:

- the types `medaka check` prints for every top-level binding, exported or
  private, signed or inferred, with aliases expanded;
- the parse, as `medaka snapshot --stages parse,comments` renders it;
- the files the loader opened for the module, as `medaka check --json` lists
  them.

Three rules read more than one module. The spelling rule compares each import a
pure module writes with the stdlib's module paths. The root rule compares the
file each allowed-directory import names under the project root with the set of
files the loader opened for the module. The shadow rule compares every `.mdk` path of the project,
`test/` and `testkit/` included, with the stdlib's module paths.

The rules are numbered as in the module doc of `boundary.mdk`, which has no R4:

- **R0.** A module whose parse or loaded files the compiler cannot show is a
  finding. So is a module whose own file is not among the files `check --json`
  lists, because no rule over the loaded files could judge a list that omits it.
- **R1.** Every row written in the parse names only allowed labels.
- **R2.** An impl is of a vetted interface or of one a pure directory declares.
- **R3.** No `test` or `prop` declaration outside a `*_test.mdk` sibling.
- **R5.** Every file the loader opened is in the stdlib, in the module's own
  directory or in one its `imports` row names, and in no directory its fences
  name. The loader resolves a module's imports against its owning root first,
  then the roots it inherits (the entry's directory, the project root, the
  stdlib), so the checker's view of a module alone and a consumer's view of the
  same module differ. This holds for every importer only if three more things
  hold. Every import a pure module writes names a stdlib module or is spelled
  `dir.module`, with `dir` a directory its `imports` row allows. The file
  `<project>/dir/module.mdk` exists and is among the files the loader opened for
  the module. And no `.mdk` file of the project has the path of a stdlib module.
  `check --json` lists that set, not the file read for each import, so the
  second condition is a membership test, not a per-import one (see the limits).
- **R6.** A module that fails `medaka check` is a finding.
- **R7.** Every top-level binding's checked type names only allowed labels. This
  is the one rule that sees an inferred row.

A `*_test.mdk` sibling under a pure directory is not read.

### The dependency rule

A pure directory `d` of a project `P` may load a dependency's pure directory
when its `deps` row names the pair `(dependency, directory)`. For every pure
module `M` of `P` in `d`, R0 to R3 and R5 to R7 hold, and so does (S), with
`L(M)` the canonical files `medaka check --json M` lists:

- **(S)** Every import `M` writes is a stdlib module path, or `a.x...` with `a`
  an allowed directory, or `n.e.x...` with `(n, e)` in the deps row. The target
  file exists, its canonical path is under the spelled directory, and it is in
  `L(M)`.
- **(i)** Every file of `L(M)` is under the stdlib or a directory `d` may load,
  and under no directory `d`'s fences name. The directories `d` may load are its
  own `imports` directories, each `(n, e)` of its deps row, and, recursively,
  what the dependency's instance lets `e` load.
- **(ii)** For every file `D` of `L(M)` under a dependency's root, the
  dependency's own instance viewed `D`, and every file it loaded for `D` is in
  `L(M)`.
- **(iii)** Every deps-row name is declared in `P`'s manifest. In `P`'s manifest
  and in that of every project reached through a deps row, every dependency `n`
  resolves canonically to `root/n`, `root/n/medaka.toml` names the package `n`,
  `n` is not a stdlib module's first segment, a directory a registered instance
  names, `shell` or `test`, no name is repeated, and every line of the section
  is exactly `name = "path"`.
- **(iv)** Every deps-row dependency has a registered instance, each paired
  directory is pure there and holds a module, and that instance's check runs
  over `root/n` in the same call, once per project. Its findings are `P`'s, each
  prefixed `dependency <n>: `.
- **(v)** The vetted interfaces are `pureIfaces`, those `P`'s pure directories
  declare, and those the pure directories of each deps-row dependency declare.
- **(vi)** By name: no path under `P` but `P/medaka.toml` has the last segment
  `medaka.toml` in any ASCII letter case, or with U+212A for the `k`. By
  resolution: no directory under `P` has a `medaka.toml` that the loader's
  file-exists test finds, whatever its spelling on disk.

The refusal classes carry fixed phrases, and a finding carries its class's
phrase and no other class's. A class id names the rule that produced the
finding; it is not the `C<n>` title of a test in `constant_time_test.mdk`.

| Class | Rule | Function | Phrase |
|---|---|---|---|
| C1 | (S) spelling | `spellingFindings` | `nor spelled from one of` |
| C2 | (S) target | `targetFindings` | `import target` |
| C3 | (i) reach | `importFindings`, `fenceFindings` | `nor under one of`, or `fenced off by` |
| C4 | (ii) closure | `closureFindings` | `captured import` |
| C5 | (iii) manifest | `manifestFindings` | `dependency manifest` |
| C6 | (iv) instance | `instanceFindings`, `emptyRowFindings` | the finding starts `dependency <n>: ` |
| C7 | (v) interface | `implFindings` | `not a vetted interface` |
| C8 | (vi) nested manifest | `nestedManifestFindings`, `resolvedManifestFindings` | `nested manifest` |

The module doc of `boundary.mdk` states the rule in full.

### The nested manifest rule

The loader walks up from an entry's directory, by its path as written, to the
nearest path named `medaka.toml`, a link included, and reads that file's
dependencies and project root. So a `medaka.toml` below `P`, in a pure directory
or beside `test/`, governs every entry below it, the checker's own view of a
module and a consumer's entry alike, and nothing else reads it. Rule (vi)
walks every path under `P`, directories and links included, and refuses it in
two forms, except for `P/medaka.toml` itself. The name form refuses each path
whose last segment is `medaka.toml` once ASCII letters are lower-cased and the
Kelvin sign (U+212A) is read as `k`. The resolution form probes
`<directory>/medaka.toml` for each directory under `P` with the same file-exists
test the loader uses and refuses the directory when the probe finds a file,
whatever the file is called on disk. A dependency's own check holds (vi) over
its tree, under (iv). A module loaded through a dependency reads only that
dependency's root manifest.

The loader opens the manifest with `access(2)` on the ASCII path
`<directory>/medaka.toml`, so a directory named `medaka.toml` is found, and then
fails with `Is a directory`: the rule refuses it. On a case-insensitive
filesystem `Medaka.toml` is the same name, which is why the name form folds
case; the name form applies on every filesystem, so a `Medaka.toml` that a
case-sensitive filesystem would not read is refused too. A name that only
contains the manifest's name (`medaka.toml.bak`, `medaka.toml~`,
`notmedaka.toml`) is not the manifest name and is accepted. A dangling link
named `medaka.toml` is not a manifest to the loader, but the checker's walk
fails on it and the check ends in an `Err` (`could not walk`), never clean.

No list of spellings is complete, because a filesystem decides what it reads as
`medaka.toml`. The resolution form asks the filesystem instead: `manifestProbes`
calls `fileExists` on `<directory>/medaka.toml`, which is `access(2)` with
`F_OK`, the loader's own call, so it follows a link and finds a directory as the
loader does, and the form refuses any spelling the filesystem resolves. On an
ordinary filesystem every name the probe can find is already a path of the walk,
so there the name form refuses first and a directory it refuses is not refused
twice. A directory the process cannot list ends the walk in an `Err`.

Exercised once, on an ext4 filesystem with the casefold attribute (`chattr +F`),
as root on a loop mount; untested on macOS or on any other case-insensitive
filesystem. A tree holding `Medaka.toml` in `tls/lib/` and `MEDAKA.TOML` in
`tls/test/`, each declaring `lib = "../../xcrypto/vartime"`, was accepted by an
exact-case compare while `medaka check --json` listed different files for the
module alone and for an entry beside it, and is refused by the name form. That
filesystem also reads a name spelled with U+212A for the `k` as `medaka.toml`,
and the name form refuses it. It also reads names with a default-ignorable code
point as `medaka.toml`: `meda<U+200B>ka.toml`, `meda<U+00AD>ka.toml`,
`medaka<U+200C>.toml`, `medaka.to<U+2060>ml` and `medaka.toml<U+FE0F>`. The name
form does not list those; each such tree was accepted when the resolution form
was removed, with a different loaded set for an entry in `test/`, and is
refused with it. The control, a tree with the exact-case root manifest only, was
accepted with equal loaded sets. These were the spellings tried; the probe asks
the filesystem, so it follows whatever the filesystem folds. The script, tree
builder and driver are `casefold_repro.sh`, `nt.py` and `drv.mdk` in the sprint
record, outside the tree and run by no test. `nt.py` and
`casefold_repro.sh` show the case and Kelvin folds on `medaka.toml` itself.
The sprint record's `kelvin_fold_probe.sh` shows a Kelvin fold only for another
file name and is not cited as evidence.

### The matrix

`xcrypto/test/boundary_deps_test.mdk` builds a scratch tree of three small
projects (`xcrypto`, `x509`, `tls`, each with a manifest) and, for each cell,
adds the files of one target and a consumer module in each spelling form: a
group import, a wild import, an alias import used as `M.f`, and a member import.
The registered instances check the tree. Each group's verdict is written in the
test file beside the group, from the rule: the exact set of classes the cell's
findings carry (read from each finding's phrase), or `accepted`. Every
accepted cell is also compared with the compiler's own view: the files
`medaka check --json` lists for an entry at the consumer's root that imports the
cell's module, the entry left out, must equal the files it lists for the module
alone.

### Running the boundary tests

Each file runs alone, from the repository root, natively:

```sh
MEDAKA_ROOT="$PWD" MEDAKA_STRICT=1 ./medaka test xcrypto/test/boundary_deps_test.mdk
```

Counts and wall times, measured once, held by no test, one file after another,
under `nice`, on a shared 12-core box, including `medaka test`'s own compile.
The `x509/README.md` wall is one of these figures, and the `tls/test/boundary_test.mdk` row is from a later run (a load average of 5 to 20, so it moves by about 2x):

| File | Tests | Wall time |
|---|---|---|
| `xcrypto/testkit/boundary_test.mdk` | 58 | 2 s |
| `xcrypto/testkit/scratch_test.mdk` | 29 | 52 s |
| `xcrypto/testkit/wycheproof_test.mdk` | 31 | 3 s |
| `xcrypto/test/boundary_deps_test.mdk` | 13 | 69 s |
| `xcrypto/test/boundary_test.mdk` | 80 | 57 s |
| `x509/test/boundary_test.mdk` | 7 | 64 s |
| `tls/test/boundary_test.mdk` | 19 | 153 s |

`tls/test/boundary_test.mdk` and `x509/test/boundary_test.mdk` run the registered
instances over the real trees, so each also runs `xcrypto`'s check. The matrix
and the three project tests spawn `medaka check` and `medaka snapshot`, so they
need the built `./medaka`.

### The labels

`K<n>` is the title prefix of a test in `xcrypto/test/boundary_test.mdk`, and
`B-M<n>` names a change to a copy of the code or data that a row there cites.
The tests of `xcrypto/testkit/boundary_test.mdk`, `xcrypto/testkit/scratch_test.mdk`,
`xcrypto/test/boundary_deps_test.mdk`, `x509/test/boundary_test.mdk` and
`tls/test/boundary_test.mdk` are cited by their titles. `C1` to `C8` are the
refusal classes above.

## Constant time

Three primitives, the AEAD built on two of them, bitsliced AES-128 and GHASH
and the AES-128-GCM AEAD built on them, the field arithmetic and X25519 built
on `U64`, and the typed derivations over HKDF, the AEADs and X25519, exist, and
the only constant-time claims made about them are the `HKDF`, `Words`,
`ChaCha20`, `Poly1305`, `AEAD`, `AES`, `AES-GCM`, `Field25519`, `X25519`,
`Derive` and `Prf` rows of the ledger below, each for the inputs its probe
runs. This section
states the contract `lib/` modules are written to, what the audit harness
decides about a program, and what it does not decide. Each claim about the
harness is a row of the ledger below, with its test and a control that was seen
red. The contract is design § 6.

### The contract

The property is that, for every admitted input, the paths that carry a secret
take an input-independent number of steps and contain no branch, early exit or
address chosen by a secret. The rules are those of
[ATPROTO-PDS-CONSTANT-TIME.md](../docs/design/ATPROTO-PDS-CONSTANT-TIME.md)
§ 5 and § 5.1, applied to every value derived from a secret:

- Arithmetic on a secret is `U32` or `U64` arithmetic. `Int` `+`, `-` and `*`
  are not used on a secret: they check for overflow, and that check is a branch
  on the operands.
- A `U64` is narrowed only through a masking conversion: `U64.toIntTruncating`,
  `U64.truncate` or `U32.truncate`.
- A shift or rotate amount is a literal or a public counter.
- A condition is an `Int` or `U64` that is 0 or 1, combined with `bitAnd`,
  `bitOr` and `bitXor` and used to blend values arithmetically. A secret never
  reaches `if`, `match`, a guard, `&&`, `||` or a `Bool`.
- No index, length, allocation size or divisor is chosen by a secret, and no
  division or remainder has a secret dividend. The harness checks the divisor
  and not the dividend (see "What the harness does not prove").
- A loop or recursion bound is a public length. Record lengths and the shape of
  a handshake are public.
- A verdict a caller must branch on, such as the AEAD tag check or the
  all-zero test of an X25519 result, leaves an audited function as a bit. The
  one branch on it is in an exported wrapper that is not audited, and the
  module doc names that wrapper as the point where the verdict is
  declassified.
- A secret type is opaque and carries no `impl` and no `deriving`, so `==`,
  `debug`, string interpolation and `hash` do not reach it. `Prk` and `Key` are
  such types today, as are `OneTimeKey`, `AeadKey`, `AesKey`, `HashKey`,
  `GcmKey`, `TrafficKey`, `Iv`, `MacKey`, `Fe`, `PrivateKey`, `Fe256`, the
  `PrivateKey` and `SharedPoint` of `lib/p256.mdk`, `KeyShare`, `PeerShare` and
  `SharedSecret`, and the
  must-refuse fixtures of `hkdf_vectors_test.mdk`,
  `chacha20_vectors_test.mdk`, `poly1305_vectors_test.mdk`,
  `aead_vectors_test.mdk`, `aes_test.mdk`, `aes_gcm_test.mdk`, `aead_test.mdk`,
  `derive_test.mdk`, `field25519_test.mdk`, `field_p256_test.mdk`, `p256_test.mdk`,
  `key_share_test.mdk` and
  `x25519_vectors_test.mdk` hold the rule for them in two ways. Over the four interfaces `Eq`, `Debug`,
  `Display` and `Hashable` (and, for `Fe`, `Fe256`, `PrivateKey` and `PublicKey`, `Num`
  and `Ord`, so `+` and `<` on them fail too), a scratch project holding the
  real modules refuses each misuse and accepts it once the type is given the
  impl. And for every interface at all, the compiler's parse of each `.mdk`
  under `lib/` and `vartime/` has no `impl` whose head names the type, whether written
  qualified, nested in a tuple or a `List`, as a bare type variable or through
  a `type` alias of it (an alias of an alias, and an alias declared in another
  module included), and no `deriving` on its `data`. That check is the
  fixture's `implFreeIn`; its own unit tests are `xcrypto/testkit/scratch_test.mdk`.
  `Nonce` is public and is opaque only so that its length is checked; its
  fixture is held with `Key`'s, and `AeadNonce`'s with `AeadKey`'s. `PublicKey`
  is public and opaque only so that a length other than 32 cannot reach the
  ladder; its fixture is held with `PrivateKey`'s. `GcmNonce` is public and
  opaque only so that a length other than 12 cannot reach the cipher; its
  fixture is held with `GcmKey`'s. The state of `lib/aes.mdk` and the parts of
  `lib/ghash.mdk` are types those modules do not export, so no other module can
  name them, and the parse of each module is held to declare no `impl` and no
  `deriving`. An `impl` method that a
  probe applies itself is the one shape the audit cannot judge (see "What the
  harness does not prove"), and that is why `lib.field25519` and `lib.x25519`
  have none; the check above holds it per type, not for every type a `lib/`
  module might add (see "What is not claimed").
- `expand` returns its output keying material, and `scalarMult` and
  `sharedSecret` the shared secret, as `Bytes`. `Bytes` carries `Eq`, so a
  caller can compare it with `==`, which branches on its content, and nothing
  here stops that. The typed forms are in `lib/derive.mdk` and `lib/hkdf.mdk`:
  `expandPrk`, `expandTrafficKey`, `expandIv` and `expandMacKey` return the opaque
  `Prk`, `TrafficKey`, `Iv` and `MacKey`, `extractWith` takes and returns a `Prk` and
  `extractShared` takes a `Prk` and a `SharedSecret` and returns a `Prk`, and equality with known bytes is a verdict (`prkMatches`,
  `ivMatches`, `macVerify`). `mac` returns the tag as `Bytes`, to be sent; a
  tag received is checked with `macVerify`, not `==` (see "Derivations").

The harness does not read source. It reports a branch, an address or a division
that a probe's secret reaches, so a rule broken in a way that reaches none of
those, or on a path the probe does not run, is not seen.

No `lib/` module divides a secret. Every division and remainder in `lib/` is by
a named or literal constant, over a public length:

```sh
grep -nE ' (/|%) ' xcrypto/lib/*.mdk
```

finds the one in `hkdf.mdk` (`expand`: the block count, `(size + hashWidth - 1) / hashWidth`),
the one in `chacha20.mdk` (`encrypt`: `(length + blockLength - 1) / blockLength`),
the two lines in `poly1305.mdk` (`mac`: `size / blockLength` and
`size % blockLength`), the one line in `prf.mdk` (`prf`: the block count,
`(size + hashWidth - 1) / hashWidth`), the one line in `chacha20_poly1305.mdk`
(`padding`: the zeros to a multiple of 16, two remainders by 16), the three
lines in `aes.mdk` (`batchWords`: `batchLength / 4`, the words of a batch of
four blocks, a named constant by a literal; `ctr32`: the number of blocks and
the number of batches of the message, `(length + blockLength - 1) / blockLength`
and `(length + batchLength - 1) / batchLength`, named constants over the
public message length), the two lines in `ghash.mdk` (`absorb`: the number of
blocks, `length / blockLength`, over the public input length; `padding`: the
zeros to a multiple of 16, two remainders by `blockLength`) and the two lines
in `x25519.mdk` (`scalarBit`: the byte `t / 8` and the shift `t % 8` of the bit
`t` of the clamped scalar, divisors that are literals over the ladder's public
step counter), the two lines in `p256.mdk` (`byteAt`: the word `j / 4` and the
shift `j % 4` of the byte `j` of a point or a key, literal divisors over a
public index; `scalarBit`: the byte `t / 8` and the shift `t % 8` of the bit `t`
of the scalar, literal divisors over the ladder's public step counter), and the
rest are lines of module doc or comment. Each divisor of
`aes.mdk` and `ghash.mdk` is a literal or a named constant, over a length that
is public, as the rule asks; that is a reading of the grep and of the two
modules, held by no test (see "What is not claimed"). `lib/aes_gcm.mdk`,
`lib/aead.mdk`, `lib/derive.mdk`, `lib/field25519.mdk`, `lib/field_p256.mdk` and
`lib/key_share.mdk` have no division in
code. The same files hold no `div`,
`mod`, `quot`, `rem` or `divMod` in code (the only matches are the word `mod`
in module doc).

### HKDF-SHA-256

`lib/hkdf.mdk` has three entries: `extract salt ikm` gives a `Prk`,
`prkFromBytes secret` makes one from a secret of at least 32 bytes (a TLS
traffic secret, for the phase that needs it), and `expand prk info size` gives
`size` bytes; `extractWith`, `prkCheck` and `prkMatches` are added by
"Derivations". A `size` outside 0 to 8160 is `OutOfRange "hkdf output length" 0
8160 size` and a `secret` under 32 bytes is `TooShort "hkdf prk" 32 n`. The
salt, the input keying material and the PRK are secret. The lengths of all of
them, `info` and the block counter are public. The only branches are on public
lengths: the stdlib's `hmacSha256` hashes a salt of more than 64 bytes down to
its digest first, and `expand` bounds its loop by its `size`.

The audit probe, `xcrypto/test/ct/hkdf_probe.mdk`, taints every byte of the
salts, the input keying material and a PRK made by `prkFromBytes`. It prints 19
`out` lines and 38 `taint` lines (a first and a last byte of each output). It
runs outputs of 20, 32, 42 and 96 bytes (below, at, above one 32-byte block, and
three blocks), salts of 16, 64 and 65 bytes (65 is the hash-down branch) and a
32-byte PRK. It also runs SHA-256's two-block padding class, the messages whose
last block holds 56 to 63 bytes and so leaves no room for the `0x80` byte and
the length in one block (`padLength` in `stdlib/crypto/sha256.mdk` chooses 128
bytes of padded region, not 64). Under a key's 64-byte pad block, the message's
tail is its length mod 64, so the probe reaches the class with:

- `extract`, an `ikm` of 56 and of 63 bytes;
- `expand` block 1, an `info` of 55 and of 62 bytes;
- `expand` blocks 2 and after, an `info` of 23 and of 30 bytes (`T(i-1)`, `info`
  and the counter byte are 33 bytes more than `info`);
- a salt, and a PRK from `prkFromBytes`, of 120 and of 127 bytes, which
  `hmacSha256` hashes down on its own.

The outer hash is always 64 + 32 bytes, a tail of 32, so the probe does not
reach the class there. The audited modules are `lib.hkdf`, `crypto.hmac` and
`crypto.sha256`. On the receipt's toolchain the probe has no finding at `-O0`
or at `-O2`, every `taint` line is non-zero (255, all eight bits of the first
and of the last byte, measured once) and `gc 0`
holds. Its declassified outputs equal the library's over the same public inputs
in the test's own process. That is design § 8 measurement 1: the stdlib's
HMAC-SHA-256 and SHA-256 pass the audit as they stand, for these inputs. That
the probe's messages have a tail of 56 to 63 bytes is held by arithmetic on the
lengths (the `HKDF` row's second test), not by observing SHA-256's padding
branch.

At `-O0` memcheck also reports 13 errors that the harness does not judge: in
each, the walk stops in a lambda of the probe's own module: the range check on
the `Int` that `ctTaint` returns, in a lambda such as the probe's `B.map`. At `-O2` it reports
none.

`extract`, `prkFromBytes` and `expand` return no verdict computed from a
secret; `prkCheck` is the audited verdict entry of the `Derive` row and
`prkMatches` its declassification wrapper (see "Derivations").

### ChaCha20

`lib/chacha20.mdk` has four entries: `keyFromBytes` (exactly 32 bytes) and
`nonceFromBytes` (exactly 12) make the opaque `Key` and `Nonce`, `block key
nonce counter` gives the 64-byte keystream block for a `U32` counter, and
`encrypt key nonce counter message` xors the message with the keystream from
block `counter` on, which also decrypts. A wrong length is `WrongLength
"chacha20 key" 32 n` or `WrongLength "chacha20 nonce" 12 n`, and `encrypt` is
`CounterExhausted counter blocks` when the message needs a block past 2^32 - 1.
The key and the message are secret. The nonce, the counter and every length are
public. The state is a record of four `Quad` columns of `U32` fields, all the
arithmetic on it is `U32` `+`, `bitXor` and `rotateLeft` by literal amounts,
and the only branches are on public lengths and the block loop's public count.
The keystream and the ciphertext are plain `Bytes`, with `Eq`.

`encrypt` is an unauthenticated stream cipher. It is exported for the vector
tests and for the AEAD's use, and it returns plaintext or ciphertext with no
tag: a caller that decrypts with it has verified nothing. A record layer uses
`lib.chacha20_poly1305`, never `lib.chacha20`'s `encrypt`. Nothing here enforces
that.

`lib/words.mdk` is the serialization it uses: `loadLE` reads a little-endian
word and `storeLE` writes words, each byte masked with `U32.bitAnd` and a
literal. It also holds `isZero`, which the two verdict entries (`tagCheck` and
X25519's `zeroCheck`) end in (see "ChaCha20-Poly1305"). It exists because the stdlib's `U32.toBytesLE` and `U32.toBytesBE`, and
`U32.fromBytesLE` and `U32.fromBytesBE`, failed this audit on tainted input:
`toBytesLE` reaches `Bytes.fromArray`, whose range check branches on each
byte, and `fromBytesLE` matches `Option` values built from the bytes
(`U16.fromTwo`, `U32.fromHalves`). Both were measured by running the `ChaCha20`
and `Words` rows over a copy that called them, in a scratch tree. No committed
test holds that, because the committed code does not call them, and the BE
forms were not run: they share the same `bytesOf` and `Option` calls. The
module doc of `words.mdk` says so. The stdlib is unchanged. A draft of the
stdlib fix is written up as a followup that is not filed
(`u32-tobytes-range-check-on-secret`).

The probe, `xcrypto/test/ct/chacha20_probe.mdk`, taints the 32 key bytes and
every byte of messages of 0, 1, 63, 64, 65 and 130 bytes, and runs the
keystream block 0 and `encrypt` from counter 1. It prints 7 `out` lines and 12
`taint` lines (the empty message has no byte to carry taint). The audited
modules are `lib.chacha20`, `lib.words` and `u32`. On the receipt's toolchain it
has no finding at `-O0` or at `-O2`; every `taint` line is non-zero (255, measured
once); `gc 0` holds; and the declassified outputs
equal the library's over the same public inputs. At `-O0` memcheck also reports
6 errors that the harness does not judge, each stopping the walk in a lambda of
the probe's own module. `words_probe.mdk` does the same for `lib.words` over 16
tainted bytes (3 `out` lines, 6 `taint` lines, 1 unjudged `-O0` error).

`chacha20_vectors_test.mdk` holds that `encrypt key nonce 1 msg` equals `ct`
for all 256 valid cases of the Wycheproof ChaCha20-Poly1305 suite (RFC 8439
§ 2.8: the ciphertext is the message xored with the keystream from block 1).
The 69 invalid cases are counted and not graded: they are about the tag and
the nonce size, which belong to the AEAD. The 256 cross as follows, by `msg`
length: 0 bytes, 2; 1 to 63, 111; exactly 64, 29; over 64, 114. By flag:
`Pseudorandom` 120, `Ktv` 1, `EdgeCaseCiphertext` 24 (a case can carry
several flags). No test types a vector byte, so ChaCha20 is checked against
the suite and not against RFC 8439 § 2.3.2 directly; the `Ktv` case is the
RFC's own AEAD vector.

ChaCha20 returns no verdict computed from a secret, so it has no
declassification wrapper.

### Poly1305

`lib/poly1305.mdk` has two entries: `oneTimeKeyFromBytes` (exactly 32 bytes, `r`
then the pad `s`) makes the opaque `OneTimeKey`, and `mac key message` gives the
16-byte tag as `Bytes`. A key authenticates one message; nothing here can tell a
caller that it has used one twice. The tag comparison is not here: the AEAD owns
the verdict, and `lib/poly1305.mdk` returns no `Bool`. The key and the message are
secret; their lengths and the position of the pad bit are public. The arithmetic
is poly1305-donna-32's: five 26-bit limbs in `U64`, five sums of five products
per block with the `5 *` fold, a partial carry chain, and a final reduction that
computes `h` and `h - p` and blends them with a mask built from bit 63 of the top
limb of the difference. The clamp is `bitAnd` with public constants. Words are
read and written through `lib/words.mdk`. The bounds table, which holds each
intermediate's bit width and shows that no `U64` product or sum wraps (the one
intended wrap is the difference's top limb, whose sign bit is the mask), is in the
module doc of `lib/poly1305.mdk`, section "Bounds", and nowhere else.

The probe, `xcrypto/test/ct/poly1305_probe.mdk`, taints the 32 key bytes and every
byte of messages of 0, 1, 15, 16, 17 and 64 bytes, each under a freshly tainted
key. The audited modules are `lib.poly1305`, `lib.words` and `u32`. `u64` cannot
be in that list: the division arm takes every function of an audited module as
a root, and `u64.decimal`, which no `lib/` code calls, divides by a non-literal
radix, so the harness reports it as a finding once `u64` is listed (2 findings
at `-O0`, a `udiv` and a `urem` in `u64.decimal`, measured over this probe with
`u64` added, and 0 without; a followup that is not filed,
`ct-audit-division-roots-every-function-of-an-audited-module`). The `U64`
operations `lib/poly1305.mdk` calls are judged as callees, by the probe's
inputs, and not as an audited module. On the receipt's toolchain the probe has
no finding at `-O0` or at `-O2`; it prints 6 `out` lines and 12 `taint` lines
(the empty message included, since its tag is the key's pad), every `taint` line
non-zero (255, measured once); `gc 0` holds; and the
declassified tags equal the library's over the same public inputs. At `-O0`
memcheck also reports 2 errors that the harness does not judge, each stopping
the walk in a lambda of the probe's own module; at `-O2` it reports none.

`poly1305_vectors_test.mdk` holds that `mac` over `aad`, zeros to a multiple of 16,
`ct`, zeros to a multiple of 16 and the two 8-byte little-endian lengths, under
the first 32 bytes of the ChaCha20 block with counter 0, equals `tag` for all
256 valid cases (RFC 8439 § 2.8). The 69 invalid cases are counted, not graded:
they belong to the AEAD. The 256 cross as follows, by `ct` length: 0 bytes, 2;
1 to 15, 30; exactly 16, 32; over 16, 192 (167 of all are positive multiples of
16). By flag: `EdgeCasePoly1305` 84, `EdgeCasePolyKey` 20, `Ktv` 1. No test types a
vector byte.

The vectors do not hold the final reduction's subtraction or the final carry
into limb 1. With the subtraction removed (M-P2) all 256 cases still pass, so
the suite has no case whose accumulator reaches `p`. Two further tests of the
file reach both:

- "the final reduction subtracts p exactly when the accumulator is at least p"
  builds both sides from the arithmetic: under the key whose `r` is 2 and whose
  pad is zero, one full block of value `m` leaves `2 * (m + 2^128)`, and `m` of
  `2^128 - 1`, `2^128 - 2` and `2^128 - 3` give 3, 1 and `2^128 - 6`.
- "constructed inputs reach freeze's b0 carry and the final subtraction on
  other limbs" builds 12 keys from a public stride pattern and, for each, a
  block whose tag is a chosen `target` (the block is `target / r` modulo `p`,
  by Fermat inverse; no tag byte is typed). The first 8 triples were found, by
  a search over the library's limb schedule, to leave the accumulator in
  its upper representative before the final reduction and to carry out of limb 1
  (`b1 = low a1 + high b0`); the last 4 put the subtraction on other limbs than
  the suite's. The test asserts each tag against a reference
  Poly1305 written in the test over `testkit.refnum` (base-1024 digits) that
  shares no limb width, carry chain or mask with the library, and that
  reference reproduces the suite's own tag for all
  256 valid cases ("the reference tag is the suite's tag for every valid case").
  Whether a given triple reaches the carry is not asserted in the test, which
  would need the limb schedule written a second time: the mutation is the
  evidence.

Poly1305 returns no verdict computed from a secret, so it has no declassification
wrapper.

### ChaCha20-Poly1305

`lib/chacha20_poly1305.mdk` is the module TLS will call. It has five entries.
`aeadKeyFromBytes` (exactly 32 bytes) and `aeadNonceFromBytes` (exactly 12)
are the only constructors of the opaque `AeadKey` and `AeadNonce`, each of which
wraps the `lib.chacha20` type of the same size, so a cipher key is not an AEAD
key. They return the `Refusal` of the wrapped constructor, so a wrong-length key
is `WrongLength "chacha20 key" 32 n` and a wrong-length nonce `WrongLength
"chacha20 nonce" 12 n`: the label is the inner constructor's, not the AEAD's.
`seal key nonce aad plaintext` gives `ct ++ tag` (the plaintext's length plus 16
bytes) as a `Result Refusal Bytes`: the `Err` is `CounterExhausted`, only for a
plaintext of more than 2^32 - 1 blocks of 64 bytes. `open key nonce aad sealed`
gives `Some plaintext` or `None`, and `None` is the one failure value for every
reason: a sealed input shorter than 16 bytes, a wrong tag, a wrong `aad`, a
wrong key, a wrong nonce. No plaintext leaves the module before the tag is
verified, and nothing exported by this module returns unverified plaintext
(`lib.chacha20.encrypt` does, see "ChaCha20"). The one-time key is the first 32
bytes of ChaCha20 block 0, the cipher starts at block 1, and the tag is Poly1305
over `aad`, zeros to a multiple of 16, the ciphertext, zeros to a multiple of
16, and the 8-byte little-endian lengths of `aad` and of the ciphertext (RFC
8439 § 2.8).

The tag check is `tagCheck key nonce aad sealed`, an audited entry that returns
an `Int`, 1 for a verified tag and 0 for any other input (and 0 for a sealed
input under 16 bytes). It recomputes the tag, xors it with the received tag
into an accumulator over all 16 bytes, and reduces the accumulator to a bit with
`lib.words.isZero` (`U32` subtraction, a shift and a mask): no `if`, `match` or `&&` sees a byte of
either tag, and an early exit is not possible because the 16 bytes are always
all read. **The declassification point is `open`**: it is the one place that
branches on the bit, in an exported wrapper the audit does not enter, as
`pds/lib/sign.mdk` does for its validity bit. It decrypts only after the bit is
1. An attacker therefore learns whether a tag was valid, from `open`'s result,
and learns nothing earlier in the computation, for the probe's inputs.

What the AEAD does not protect:

- **Nonce reuse.** The caller owns the uniqueness of the nonce per key. Two
  `seal`s under one key and nonce leak the xor of their plaintexts and let a
  forger recover the Poly1305 key, and nothing here tells the caller it
  happened. There is no replay protection either.
- **The key before the constructor.** `aeadKeyFromBytes` takes plain `Bytes`,
  which carries `Eq`, `Debug` and `Hashable`, so the key is unprotected until
  the constructor has it.
- **The plaintext and the ciphertext.** Both are plain `Bytes` throughout. A
  caller can compare a tag or a plaintext with `==`, which branches on its
  content, and nothing here stops that.
- **`tagCheck` as a verdict.** It is exported so the audit can reach it. A
  caller that branches on its result is another declassification point, and
  nothing here stops that either.

The probe, `xcrypto/test/ct/aead_probe.mdk`, runs 24 classes: plaintexts of 0,
1, 63, 64, 65 and 130 bytes by `aad` of 0, 1, 16 and 17 bytes (the lengths the
block loop and the padding of § 2.8 branch on). In each, `seal` runs under a
tainted key over a tainted plaintext, and `tagCheck` runs under the same
tainted key over a public sealed input, once as `seal` made it and once with its
last byte changed. It calls `seal` and `tagCheck` and never `open`, whose
branch on the bit is the declassification point. The audited modules are
`lib.chacha20_poly1305`, `lib.chacha20`, `lib.poly1305`, `lib.words` and `u32`;
`u64` is not listed, for the reason given under "Poly1305". On the receipt's
toolchain the probe has no finding at `-O0` or at `-O2`; it prints 72 `out`
lines and 96 `taint` lines (the first and last byte of each sealed output, and
the two verdict bits), all non-zero (the bytes 255 and the bits 1, measured
once), so the secret reached each; `gc 0` holds; and the
`out` lines (each sealed output, then the bits 1 and 0) equal the library's over
the same public inputs. At `-O0` memcheck also reports 2 errors that the harness
does not judge, each stopping the walk in a lambda of the probe's own module;
at `-O2` it reports none.

`aead_vectors_test.mdk` grades all 325 cases of
`chacha20_poly1305_test.json`: 256 valid cases `seal` to exactly `ct ++ tag` and
`open` that back to `msg`; the 9 `InvalidNonceSize` cases, whose nonces are of
0, 64, 88, 104, 112, 128, 160, 192 and 256 bits, are refused by
`aeadNonceFromBytes`; the other 60 invalid cases, each flagged `ModifiedTag`,
are refused by `open`, so a `Some` for one would be the release of unverified
plaintext. The counts are asserted: 256, 9 and 60 by outcome; 256 valid and 69
invalid by result; and by flag `Pseudorandom` 120, `EdgeCasePoly1305` 84,
`ModifiedTag` 60, `EdgeCaseCiphertext` 24, `EdgeCasePolyKey` 20,
`InvalidNonceSize` 9, `EdgeCaseTag` 7 and `Ktv` 1, which sum to 325. The
hostile-input tests need no vector: a key of any length from 0 to 200 but 32 and
a nonce of any length from 0 to 200 but 12 are refused; a sealed input of 0 to 16
bytes under a wrong tag gives `None` from `open` and 0 from `tagCheck`; and a
sealed input of 87 bytes opens, while each of its 87 bytes changed in turn, a
changed `aad`, key or nonce, and the input with its last byte removed each give
`None`. Seal then open is the identity for twelve plaintext and `aad` length
classes. No test types a vector byte. Like the other vector suites, it is not
graded under the interpreter.

### AES-128-GCM

`lib/aes.mdk`, `lib/ghash.mdk`, `lib/aes_gcm.mdk` and `lib/aead.mdk` are the
second AEAD of the TLS client and the one record key over both. FIPS 197,
SP 800-38D and RFC 5116 are not on the machine that wrote this, so every clause
of them cited in these modules, their tests or this file is from memory; so are
the GCM test cases 1 to 4 of McGrew and Viega, which were written from memory
and equal Python `cryptography`'s output. RFC 8446 is the only RFC text on the
machine.

- **AES-128, bitsliced** (`lib/aes.mdk`). `aesKeyFromBytes` takes exactly 16
  bytes, `encryptBlock` one 16-byte block, and `ctr32 key counterBlock message`
  is the message xored with E(K, cb), E(K, inc32(cb)), ..., where inc32 adds 1
  to the last four bytes of the 16-byte counter block read big-endian (SP
  800-38D § 6.2, § 6.5); it is `Err (CounterExhausted first blocks)` for a
  message that needs a block past the one whose last four bytes are 2^32 - 1.
  It is the construction of BearSSL's `aes_ct64` (BearSSL is not on the machine:
  its structure and the Boyar-Peralta circuit are from memory, held by the
  vectors and the reference): four blocks at once, held as
  eight `U64` words of bit planes, with the S-box as the Boyar-Peralta circuit
  (the key schedule's SubWord goes through the same circuit), ShiftRows by
  masks and shifts and MixColumns by rotations and xors. It has no table and no
  index: the round keys are a list walked from its head, and bytes are read by
  `lib.words.loadLE` at public offsets. The state is a record of eight `U64`
  fields with no `impl`, because an `impl Num` over words is the shape the audit
  cannot judge ("What the harness does not prove"), and no secret is an `Int`.
- **GHASH** (`lib/ghash.mdk`) is BearSSL's `ghash_ctmul64`: a 64-bit
  carry-less product is made from integer products of operands whose bits sit
  four apart, so that no carry reaches a bit that is kept; a 128-bit product is
  three of them by Karatsuba, the high half comes from the same products over
  bit-reversed words, and the reduction modulo x^128 + x^7 + x^2 + x + 1 is
  shifts and xors. `ghash key aad ct` is GHASH of `aad`, zeros to 16, `ct`,
  zeros to 16, then the two bit lengths as 64-bit big-endian numbers (SP
  800-38D § 6.3, § 6.4). The product is `U64 *`, so the module relies on the
  multiplier taking a time independent of its operands: that is said and not
  proved (see "What is not claimed").
- **AES-128-GCM** (`lib/aes_gcm.mdk`) has `chacha20_poly1305`'s shape. `GcmKey`
  holds the `AesKey` and the `HashKey` of E(K, 0), and `GcmNonce` is 12 public
  bytes. J0 is the nonce followed by 00000001; the keystream starts at
  inc32(J0), and the tag is GHASH of `aad` and the ciphertext xored with E(K,
  J0) (SP 800-38D § 7.1, RFC 5116 § 5.1). `seal` refuses a plaintext over 2^36
  - 32 bytes as `OutOfRange "gcm plaintext" 0 68719476704 n` (§ 5.2.1.1), which
  is the most that fits before the counter wraps. `tagCheck` is the audited
  verdict: `lib.words.equalBit` of the recomputed tag and the received one, 1
  for a match and 0 otherwise. `open` is the one declassification wrapper, not
  audited, and decrypts only after the bit is 1. As with ChaCha20-Poly1305,
  nonce uniqueness is the caller's.
- **One record key** (`lib/aead.mdk`). `TrafficKey` is a key of either
  AEAD, made at its length by `trafficKeyFromBytes aead bytes` (32 bytes for
  ChaCha20-Poly1305, 16 for AES-128-GCM, any other length refused with the
  cipher's own refusal) or by `lib.derive.expandTrafficKey`; `aeadOf` names the
  AEAD it was made for, and `seal` and `open` read the AEAD from the key, so a
  key of one AEAD is never handed to the other's cipher. It has no constructor
  outside the module, no `impl` and no `deriving`. The nonce of both is the
  12-byte `AeadNonce` of `lib/chacha20_poly1305.mdk`; the AES-128-GCM arm makes a
  `GcmNonce` of its bytes (`aeadNonceBytes`).
- **The table-free rule.** `tableFree` of `testkit/aes_reference.mdk` reads the
  compiler's parse of a module and reports each declaration holding an index
  `e[i]` whose position is not an integer literal, a reference to a stdlib
  function that reads or writes a container at a position (`index`,
  `setIndex`, `get`, `lookup`, `arrayIndexAt`, `arrayGetUnsafe`,
  `arraySetUnsafe`), or a list or array literal of more than 8 elements. It is
  green on `lib/aes.mdk`, `lib/ghash.mdk` and `lib/aes_gcm.mdk`, and red on
  mutants of them with a table. It is necessary and not sufficient: it does not
  see a read at a secret offset through `B.drop` or a slice, a `match` with an
  arm per byte (a branch, which the audit finds), or code of another module such
  as `lib.words`. The audit is the sufficient check, for the inputs its probes
  run.
- **The audit rows.** The `AES` row (`constant_time_aes_test.mdk`, probe
  `ct/aes_probe.mdk`) taints a key, a block and messages: `encryptBlock`, and
  `ctr32` over messages of 0, 1, 16, 63, 64, 65 and 130 bytes, the public lengths
  the module branches on. The audited modules are `lib.aes`, `lib.words` and
  `u32`. The `AES-GCM` row (`constant_time_gcm_test.mdk`, probe
  `ct/aes_gcm_probe.mdk`) taints a key and plaintexts of 0, 1, 16, 65 and 130
  bytes with additional data of 0, 1 and 17 bytes through `seal`, a key through
  `tagCheck` over a sealed input as `seal` made it and with its last byte
  changed, and a hash key and data through `ghash`; it never calls `open`. The
  audited modules are `lib.aes_gcm`, `lib.ghash`, `lib.aes`, `lib.words` and
  `u32`. On the receipt's toolchain each row has no finding at `-O0` or `-O2`,
  every `taint` line is non-zero, `gc 0` holds, and the declassified outputs equal
  the library's. `lib.aead` is audited as a member of the `Derive` and `Prf`
  rows ("Derivations", "The TLS 1.2 PRF"), whose probes call `seal` under the key
  of each AEAD.
- **The oracles.** FIPS 197 Appendix B and C.1 (from memory, also equal to
  `cryptography`'s); the GCM test cases 1 to 4; `testkit/aes_reference.mdk`,
  a table-driven AES whose S-box is computed from the GF(2^8) inverse and the
  affine map, never typed in, a bit-serial GHASH and the GCM composition over
  them, which share no code with the modules (the reference reads its S-box at
  the bytes it is given and must never see a secret); and Python
  `cryptography` 43.0.0, whose AES-GCM is OpenSSL 3.5.7's, the library of the
  interop peer of `tls/`. Python's rows are therefore a second use of OpenSSL's
  implementation and not an independent oracle, and the headers of the tests say
  so. The independent oracles of GCM are the test cases, the bit-serial GHASH, the
  table-driven AES, the vendored Wycheproof `aes_gcm_test.json` (third-party
  vectors, see "What is not claimed") and, in `tls/`, RFC 8448's records
  (NSS's).
- **Cost.** One measurement, native, 64 records of 16 KiB folded to a checksum,
  three runs on a box at a load of 5 to 9: AES-128-GCM `seal` took 0.188, 0.189
  and 0.214 seconds per MiB, `ghash` alone 0.0059 to 0.0083, and
  ChaCha20-Poly1305 `seal` in the same binary 0.132, 0.142 and 0.197. It is a
  measurement of one box under load, not a promise, and no test holds it.
  `ctr32` and `ghash` are held linear in the message length by rows (a fastest-of
  comparison of 1 MiB with 256 KiB).

What the AES-128-GCM modules do not protect: **nonce reuse** (two `seal`s under
one key and nonce leak the xor of their plaintexts and the hash key, which lets
a forger make a tag, and nothing here tells the caller); **the key before
`gcmKeyFromBytes`**, plain `Bytes` until the constructor has it; and **the
plaintext and ciphertext**, plain `Bytes` throughout, which a caller can compare
or show. `tagCheck` is exported so the audit can reach it, and a caller that
branches on it is another declassification point.

### Field arithmetic modulo 2^255 - 19

`lib/field25519.mdk` is the arithmetic X25519 runs on: `fromBytes` reads 32
little-endian bytes (bit 255 ignored, a value in `[p, 2^255)` accepted as
itself, as RFC 7748 § 5 requires), `toBytes` writes the canonical encoding
below `p = 2^255 - 19`, and `add`, `sub`, `mul`, `square`, `mulSmall`, `invert`
and `cswap` compute. Every element is secret and `Fe` is opaque with no `impl`,
so nothing returns a `Bool`, an `Int` or a limb. `mulSmall` takes a public
factor in `[0, 2^17)` (121665 is the one caller) and panics outside it, a
branch on a public `Int` as `bytes[i]` has; no test holds that panic.

- **Representation.** Ten limbs `l0` to `l9` in `U64`, alternately 26 and 25
  bits, the element being `l0 + 2^26 l1 + 2^51 l2 + ... + 2^230 l9` modulo
  `p`. A limb product is one `U64` multiplication; a product past limb 9 wraps
  by `2^255 = 19 (mod p)`. The stdlib's `U64.addCarry` and `subBorrow` are not
  used: they build the carry as a `Bool` with `||`, and over tainted values
  they were red at both levels in a scratch probe that no committed test
  repeats (see "What is not claimed"). The schedule is `lib/poly1305.mdk`'s,
  limbs of 26 bits in `U64`, with ten limbs instead of five.
- **The tight class.** Every `Fe` the module returns has even limbs below
  2^26 and odd limbs below `2^25 + 2^18` (only limb 1 ever exceeds 2^25, by the
  carry chain's last step), and every operation admits that class and
  nothing else, so any composition of the exports stays inside the bounds
  table. `add` carries (one carry chain per `add`): with an opaque `Fe` and an
  uncarried `add`, a caller could chain `add (add (add a b) c) d` into `mul`
  past the table's input bound and wrap a product row.
- **The bounds table**, in the module doc of `lib/field25519.mdk`, section
  "Bounds", and nowhere else: one row per intermediate, each a strict upper
  bound derived from the rows above it and from tight operands. The widest
  value anywhere is a product row, below 2^62, so no `U64` sum or product
  wraps and no step depends on a wrap. `sub` adds `2p`, the smallest multiple
  of `p` whose every limb exceeds the tight bound of the same limb; `p` would
  underflow limb 0 or an odd limb. `square` is `mul f f`: one schedule, one
  table. What the tests hold of the table is stated under "What is not
  claimed": they hold the results at the table's edges, not the rows.
- **The freeze.** `toBytes` computes the carry `q` out of `V + 19` through the
  ten limbs, which is 1 exactly when `V >= p` for a tight `V` (below `2p`), adds
  `19 q` to limb 0, carries once more, drops the carry out of bit 255 and
  packs the limbs into eight 32-bit words through `lib/words.mdk`. The
  arithmetic `q` replaces any comparison. It has two carry chains; every
  arithmetic operation has one.
- **The inversion** is `z^(p - 2)` by a fixed chain of 254 squarings and 11
  multiplications (the chain of ref10's `fe_invert`), the same for every `z`,
  and gives zero for zero.
- **Constant time.** Every limb operation is `U64` `+`, `-`, `*`, `bitAnd`,
  `bitOr`, `bitXor` or a shift by a literal. The branches are on public
  values: the byte index when a word is read, `mulSmall`'s factor, and the
  count of squarings in the chain. `cswap` reads its mask by its low bit alone
  (`0 - bitAnd mask 1`, two more `U64` operations): a mask of 0 keeps the pair,
  any odd mask exchanges it, and no mask mixes the limbs of the two operands,
  which a blend by the whole mask did for a mask such as `0x1ffffff` and would
  have pushed a limb past what `sub` admits. The one caller passes `0 - bit`
  with `bit` 0 or 1. Every export is `@noinline`, so the audit finds its frame
  (see "What the audit costs").

`field25519_test.mdk` reaches the module only through its exports, since a
`*_test.mdk` sibling under `lib/` would turn the real-tree row below red (the
arm counts every `.mdk` under `lib/` and `vartime/` and the checker skips siblings). It
computes each element's value modulo `p` beside it with `testkit.refnum`,
which shares no limb width, carry chain or fold with the library, and grades
an element by `toBytes` against the reference's canonical encoding:

- every encoding class: values below `p` (zero, one, `p - 1` and patterns),
  every value `p + k` in `[p, 2^255)` for `k` from 0 to 18, and encodings with
  bit 255 set (`2^255`, `2^255 + 1`, `2^255 + p`, `2^256 - 1` and patterns);
- `add`, `sub` and `mul` over every ordered pair, and `square`, `mulSmall` by
  0, 1, 121665 and 131071 (the largest factor admitted) and `invert` of each,
  over six public patterns and over ten extreme elements: `2^255 - 1` (every
  limb full), its sum with itself (limb 1 at 2^25, value past 2^255), products
  and squares of those, `0 - (2^255 - 1)` (the widest subtrahend over the
  smallest minuend), `p` read as itself, and `mulSmall` of those by 131071.
  The extreme elements are reached by chains of exports, which is how the
  tight class's edge is reached through an opaque `Fe`;
- `toBytes (add f f)` for `f = 2^255 - 1` is the encoding of 36, the carry out
  of bit 255 dropped; `invert x * x` is 1 for every non-zero `x` of the
  list; `invert` of each of four encodings of zero (0, `p`, `2^255`,
  `2^255 + p`) is zero; and `cswap` under mask 0 keeps a pair and under all
  ones exchanges it;
- `cswap` under the masks `0x1ffffff`, 2, 3, `2^63` and `2^64 - 2` over four
  operand pairs exchanges the pair exactly when the mask's low bit is set, and
  each element it returns cancels itself (`w + (0 - w)` encodes zero). The
  pairs are `2^255 - 1` with a product of it by 131071 (limbs 0 and 1 reach bit
  25, so a blend by `0x1ffffff` gives a limb 1 of `2^26 - 1`, past what `sub`
  admits), zero with
  `2^255 - 1` (every limb of the difference full), and two pairs of public
  patterns whose limbs all differ, so that a limb blended by the whole mask,
  at any of the ten positions, shows.

The constant-time claim is the `Field25519` row of
`xcrypto/test/constant_time_x25519_test.mdk`. Its probe,
`xcrypto/test/ct/field25519_probe.mdk`, taints byte by byte the encodings of
one value below `p`, `p + 5` (in `[p, 2^255)`), one with bit 255 set, and zero;
it calls every export directly: `fromBytes` and `toBytes` on the three
encodings, `add`, `sub` and `mul` with an `add` result as an operand of `sub`
and of `mul` (the rows named `sub.loose` and `mul.loose`), `square`, `mulSmall`
by 121665, `invert` of zero and of a non-zero element, and `cswap` under a
tainted mask of 0 and of all ones. The audited modules are `lib.field25519`,
`lib.words` and `u32`; `u64` is not listed, for the reason given under
"Poly1305". On the receipt's toolchain the probe has no finding at `-O0` or at
`-O2`; it prints 16 `out` lines and 32 `taint` lines (the first and the last
byte of each output), every one non-zero (255 for each first byte and 127
for each last byte, measured once, the last byte's
bit 7 being a defined 0 since every output is canonical); `gc 0` holds; and
the `out` lines equal the library's over the same public inputs in the test's
own process. At `-O0` memcheck also reports 6 errors that the harness does not
judge, each stopping the walk in the probe's own code; at `-O2` it reports
none. The audit holds the probe's inputs and no others: one tainted value per
class above, not every element.

### X25519

`lib/x25519.mdk` has seven entries. `privateKeyFromBytes` and
`publicKeyFromBytes` (exactly 32 bytes each, otherwise `WrongLength "x25519
private key" 32 n` or `WrongLength "x25519 public key" 32 n`) are the only
constructors of the opaque `PrivateKey` and `PublicKey`. `publicKeyBytes` gives
a `PublicKey`'s bytes. `publicKey k` is X25519(`k`, 9). `sharedSecret k u` is
X25519(`k`, `u`) as `Bytes`, or `Err ZeroSharedSecret` when that value is 32
zero bytes (RFC 8446 § 7.4.2). `scalarMult k u` is the same product with no
check; it is exported for the vector test and the audit, and a TLS key
schedule calls `sharedSecret`, never `scalarMult`: nothing enforces that, as
with `lib.chacha20.encrypt` (see "ChaCha20"). `zeroCheck` is the audited
verdict entry: it ORs the 32 bytes into an accumulator and reduces it to a bit,
1 for 32 zero bytes and 0 otherwise, through `lib.words.isZero` (`U32`
subtraction, a shift and a mask; `tagCheck`'s shape), reading all 32 whatever
they hold.

- **The key.** A private key is the caller's 32 bytes as given and is clamped
  each time it is used (RFC 7748 § 5): bits 0 to 2 cleared, bit 255 cleared,
  bit 254 set, as `U64` `bitAnd` and `bitOr` by literals on the byte, never
  `Int` arithmetic on a secret byte. The ladder starts at bit 254 and never
  reads bit 255, so clearing it changes no product (see "What is not claimed").
  Drawing a key from entropy is not here.
- **The point.** `u` has bit 255 masked, and a value in `[p, 2^255)` is
  accepted and reduced, both by `lib.field25519.fromBytes` (RFC 7748 § 5, both
  MUST). No `u` is refused before the multiplication: twist and low-order
  points are computed.
- **The ladder** is RFC 7748 § 5's: 255 steps from bit 254 down, each step a
  `cswap` by the mask `0 - (bit xor last bit)`, a doubling and a differential
  addition with `a24 = 121665` in the `x_2 * ... + a24 * E` form, a swap after
  the loop, then `x_2 * z_2^(p-2)`. The bit is read from the clamped scalar at
  a public byte index and a public shift. The branches are on public values.
  Its loop is a `fold` over the steps.
- **The declassification point is `sharedSecret`**: the one place the bit
  `zeroCheck` returns is branched on, in an exported wrapper the audit does not
  enter. An attacker learns whether the shared secret was all zero, which RFC
  8446 requires the peer to learn as well, and learns nothing earlier in the
  computation, for the probe's inputs. The probe calls `zeroCheck`, never
  `sharedSecret`, so that the branch is read from the source and not
  audited (see "What is not claimed").
- **The shared secret is `Bytes`**, which carries `Eq`, `Debug` and
  `Hashable`; a caller can compare it with `==`, and nothing here stops that.

`x25519_vectors_test.mdk` grades all 518 cases of `x25519_test.json` through
the loader, with no vector byte typed, under this mapping: a `valid` case is
`Ok shared` from `sharedSecret`; an `acceptable` case is `Ok shared` unless it
carries the flag `ZeroSharedSecret`, and then `sharedSecret` is `Err
ZeroSharedSecret` and the suite's own `shared` is 32 zero bytes; an `invalid`
case is a finding. The suite has 264 `valid` and 254 `acceptable` cases and
none `invalid`; of the 254, 223 are `Ok shared` and 31 are the zero results. The
counts are asserted, `[264, 223, 31, 0]` by verdict and outcome and `Counts
{ total = 518, valid = 264, acceptable = 254, invalid = 0 }`, so a suite that
loads empty, loses a group or gains an `invalid` case cannot pass (an
`invalid` count of 0 means a re-pinned suite with one forces a revisit). By
flag the 518 cross as `EdgeCaseMultiplication` 394, `Twist` 221,
`SpecialPublicKey` 79, `LowOrderPublic` 31, `ZeroSharedSecret` 31,
`NonCanonicalPublic` 19, `EdgeCaseShared` 14, `SmallPublicKey` 8,
`EdgeCasePrivateKey` 7, `Ktv` 3 and `Normal` 1 (a case carries several flags),
asserted as well. `scalarMult` equals the suite's `shared` for all 518,
including the 31 zero ones. The zero results are exactly the low-order inputs
at this pin, so refusing on the output covers them without a list of
low-order points. In the vendored file, counted outside the tests, 21 public
keys have bit 255 set and 11 have a masked value of at least `p`; no private
key has bit 255 set, and only `tcId` 102 (RFC 8037 A.6, `Ktv`) is changed by
clamping at all, which is why the constructed tests below exist.

A second implementation, written in the test over `testkit.refnum` (RFC 7748
§ 5 as whole numbers modulo `2^255 - 19`: a branch on the bit, the clamp as
`Int` arithmetic on public bytes), shares no limb width, carry chain or swap
with the library. The full 518 took 2 minutes 33 seconds of it, measured once, so
it is graded on a stride: every case whose `tcId` is a multiple of 5, plus every
case of a small class (`Ktv`, `EdgeCasePrivateKey`, `NonCanonicalPublic`,
`EdgeCaseShared`, `SmallPublicKey`, `Normal`). That is 144 of the 518 at this
pin, counted outside the test by a script over the vendored file; the test
asserts only that the selection is not empty. The library itself is graded on
all 518, independently of the reference. The
reference is not a control of the library: it reproduces the suite, and the
mutations below are what turn the vector tests red. It also agrees with
`scalarMult` on five constructed private keys (three with bit 255 set, bit 254
clear and bits 0 to 2 set, one as the pattern comes and one clamped by hand)
against six constructed `u` (below `p`, bit 255 set, all ones, `p + 3`,
`2^255 + 7` and the base point), where the suite has nothing with bit 255 of a
private key set; `publicKey` equals the reference's product with the base
point; `scalarMult k u` equals `scalarMult` of `k` clamped by hand and of `k`
with bit 255 flipped; and two sides of an exchange of public patterns compute
the same non-zero `sharedSecret` over four seed pairs.

The hostile-input tests need no vector: a private key and a public key of any
length from 0 to 100 but 32 are refused with `WrongLength`; `zeroCheck` is 1
for 32 zero bytes and 0 for each of 32 positions times four values (1, 2, 128,
255) of one non-zero byte, and for 32 bytes of 255; and `sharedSecret` is `Err
ZeroSharedSecret` for `u` of 0, 1, `p`, `p + 1`, `2^255` and `2^255 + 1`, and
the reference's value for each of the six other constructed `u`. The
must-refuse fixture holds that `==`, `debug`, interpolation, `hash`, `+` and
`<` of a `PrivateKey` and of a `PublicKey` fail `medaka check`, and that no
module of `lib/` or `vartime/` has an `impl` or a `deriving` for either, or for an alias of
either.

The constant-time claim is the `X25519` row of
`xcrypto/test/constant_time_x25519_test.mdk`. Its probe,
`xcrypto/test/ct/x25519_probe.mdk`, taints a private key made from a public
pattern, byte by byte, and keeps every peer `u` public. It calls `publicKey`,
and `scalarMult` over five classes of `u`: below `p`, with bit 255 set, all
ones (masked value `2^255 - 1`, past `p`), 0 and 1 (low-order, whose product is
32 zero bytes), then `zeroCheck` on each product, so the verdict takes both
values over the run (0 for the first three, 1 for the last two). The audited
modules are `lib.x25519`, `lib.field25519`, `lib.words` and `u32`. On the
receipt's toolchain the probe has no finding at `-O0` or at `-O2`; it prints 17
`taint` lines (two for `publicKey`, three for each class: the first and last
byte of the product and the verdict bit) and 11 `out` lines, every `taint` line
non-zero (255 for a first byte, 127 for a last byte and 1 for a verdict bit, measured
once); `gc 0` holds; and the `out` lines equal
the library's over the same public inputs. At `-O0` memcheck also reports 1
error that the harness does not judge, in the probe's own code; at `-O2` it
reports none. The claim is for one key and these five classes of `u`.

### P-256

`lib/field_p256.mdk` and `lib/p256.mdk` hold ECDH over P-256 in the shape of
`field25519.mdk` and `x25519.mdk`. A clause of SEC 1 (§ 2.3.3, § 2.3.4,
§ 3.2.2), SP 800-56A (§ 5.6.2.3, § 5.7.1.2), SP 800-186 § 3.2.1.3 or the 2016
paper of Renes, Costello and Batina cited in a module doc, a text or this
section is from memory; RFC 8446 § 4.2.8.2 and § 7.4.2 are read from the
vendored text (`tls/test/vectors/rfc8446.txt`).

- **The field.** Arithmetic modulo p = 2^256 - 2^224 + 2^192 + 2^96 - 1 on nine
  29-bit limbs in `U64`, in Montgomery form with R = 2^261 (the factor that
  cancels a limb is the limb itself, since p = -1 modulo 2^29), every result
  canonical (below p), the conditional subtraction a borrow chain and a mask,
  and `invert` a fixed chain of squarings and products for p - 2 (0 gives 0).
  The module doc holds the bounds table: every column sum is below 2^62 (the
  widest derived is 2^61.46, and the widest emulated, over limbs at their
  extremes, 2^61.01). Bytes enter and leave through `lib.words` and byte swaps
  by shifts, so the module reads no byte at a computed index. `zero` and `one`
  are constants, not functions. `select bit f g` is `f` when the low bit of
  `bit` is 1 and `g` when it is 0.
- **The curve.** `lib/p256.mdk` holds the points projectively, with infinity as
  (0 : 1 : 0), and adds with the complete formulas of Renes, Costello and
  Batina, Algorithm 4 with a = -3, regrouped into named products. There is no
  dedicated doubling: a doubling is the complete addition. The ladder is a fixed
  256 steps over bits 255 to 0 of the scalar, double and add always, with
  `select` per coordinate; there is no window, no table and no early exit. A key
  outside [1, n - 1] is defined, and documented: the ladder computes (k mod n)
  times the point, so 0 and n give `04 || 0^64` as a public key (which
  `publicKeyFromBytes` refuses) and `Err SharedPointAtInfinity` as a shared
  secret.
- **Validation.** `publicKeyFromBytes` runs on public values and may branch: a
  length other than 65 is `WrongLength`; a first byte other than 04 (00, 02, 03,
  06 and 07 included) `WrongByte`; an X or a Y not below p `NotBelow`; a point
  off y^2 = x^3 - 3x + b `NotOnCurve`; the module doc gives the reason for the
  order, the range before the equation. The cofactor of P-256 is 1, so these
  checks make the point one of order n (SP 800-186, from memory). The
  texts equal those of `vartime/ec.mdk`'s `pointFromSec1`, and no `lib/` module
  imports `vartime/`.
- **The verdicts.** `scalarCheck` is 1 when a key is in [1, n - 1], and
  `infinityCheck` 1 when a product is at infinity; both are audited bits.
  `sharedSecret` is the one wrapper that branches on `infinityCheck`, and the
  audit does not enter it. `sharedPointX` is the x-coordinate of a `SharedPoint`
  with no branch, for `key_share`'s audited, unchecked `shared`.
- **What the audit holds.** The `FieldP256` and `P256` rows of
  `constant_time_p256_test.mdk` (probes `ct/field_p256_probe.mdk` and
  `ct/p256_probe.mdk`); the ledger names each mutant. That a `U64 *` takes a
  time independent of its operands is assumed here as everywhere ("What is not
  claimed").
- **Cost.** 6.8 to 8.4 ms per scalar multiplication (3.8 to 4.6 times X25519's,
  three runs of one test on a loaded box); `p256_test.mdk` asserts the bound of
  ten, not the number.

### The key share

`lib/key_share.mdk` makes the key exchange of a TLS handshake one value for both
groups, in the shape of `aead.mdk`: a `Group` (`X25519` or `Secp256r1`, public),
an opaque `KeyShare` (our key of one group), an opaque `PeerShare` (the
peer's public value, checked for its group) and an opaque `SharedSecret`.

- `keyShareOf group bytes` makes a key share: X25519 from 32 bytes, P-256 from 64
  bytes, two candidates, the first in [1, n - 1] kept (a zero or an n is
  skipped; FIPS 186-5's method of testing candidates, from memory). Both out of
  range is `candidatesRefused`, an `OutOfRange`. It branches on the range
  verdict of a candidate, which it takes from the audited `scalarCheck`, so it
  is a declassification point and is not audited.
- `peerShareOf group bytes` makes a `PeerShare`: X25519 from 32 bytes, P-256 from
  the 65-byte point, by `publicKeyFromBytes`.
- `shared` makes the `SharedSecret` of a key share and a peer share without a
  branch: an X25519 secret of 32 bytes, a P-256 `SharedPoint`, or `NoSecret` for
  two shares of two groups. `sharedCheck` is the audited verdict bit, 1 when
  the secret is usable (an X25519 secret that is not all zero, a P-256 product
  not at infinity) and 0 for `NoSecret`; it is written `bitXor 1 (...)`, since a
  subtraction on a tainted verdict branches on `Int`'s overflow check.
- `agree` is the one declassification point of the exchange: it branches on
  `sharedCheck` and gives `Err` (`ZeroSharedSecret` for an X25519 secret of zero,
  `GroupMismatch` for two groups, `SharedPointAtInfinity` for a P-256 product at
  infinity, which no key share and peer share reach) or the secret. `derive.extractShared` and `prf.masterSecret`
  take the `SharedSecret` and return no `Result`; `shared`, `sharedCheck` and
  `sharedSecretBytes` are for them and for the probes and are not on `tls/`'s
  fence.

The audit enters `shared` through the `Derive` and `Prf` rows, which list
`lib.key_share`, `lib.p256` and `lib.field_p256` among their audited modules.
The arms it does not hold are in "What is not claimed".

### Derivations

`lib/derive.mdk`, three additions to `lib/hkdf.mdk` and one to `lib/words.mdk`
make every secret-dependent step of the TLS 1.3 key schedule and of record
protection an export with opaque secret inputs and outputs, so that a caller
(`tls/lib`, see [tls/README.md](../tls/README.md)) holds no secret as `Bytes`.
`xcrypto` knows no TLS label: `info` is passed to `expand` as given and never
parsed, and agreeing its length field with the output size is the caller's.
Each export group, with the test that holds it, is a row of the ledger below.

- **Expanders.** `expandPrk`, `expandTrafficKey`, `expandIv` and `expandMacKey`
  are `expand` of a `Prk` and an `info` at the size of their type: 32 bytes as a
  `Prk` or a `MacKey`, 12 as an `Iv`, and as a `TrafficKey` the `keyLength` of
  the `Aead` it is for, 32 bytes for ChaCha20-Poly1305 and 16 for AES-128-GCM
  (`expandTrafficKey aead prk info`). `Iv` and `MacKey` are `export data` with no
  constructor outside `derive.mdk`, no `impl` and no `deriving`.
- **Extract under a `Prk`.** `extractWith salt ikm` (`hkdf.mdk`) is the extract
  step with the salt held as a `Prk`, so the salt never leaves its type; a
  `Prk` keeps its bytes beside its HMAC key, in no form a caller can read.
  `extractShared salt secret` is `extractWith salt` of the bytes of a
  `SharedSecret`, the secret of the exchange of either group; it returns no
  `Result` and branches on nothing, and refusing a secret is `agree`'s ("The
  key share").
- **The record nonce.** `recordNonce iv seq` is `iv` xored with `seq` as 8
  big-endian bytes left-padded to 12 (RFC 8446 § 5.3); a `seq` outside 0 to
  2^62 - 1, the largest `Int`, is `OutOfRange`.
- **The TLS 1.2 explicit nonce.** `explicitNonce iv explicit` is the nonce of a
  TLS 1.2 AES-128-GCM record whose 8 explicit bytes are `explicit`: `iv` xored
  with 4 zero bytes and then those 8 bytes. With `iv` the 4-byte salt of the key
  block padded with 8 zero bytes, that is the salt followed by `explicit` (RFC
  5288 § 3, from memory), and `recordNonce` of the same `iv` is the salt followed
  by the sequence number, the nonce of a record this client sends. Any length of
  `explicit` but 8 is `WrongLength "explicit nonce" 8 n`.
- **The tag and the verdicts.** `mac key message` is the 32-byte HMAC-SHA-256
  tag, to be sent. `prkCheck`, `ivCheck` and `macCheck` are audited entries: each
  is `lib.words.equalBit` of the expected bytes and the given ones, 1 when they
  are equal and 0 otherwise, also 0 for a length that differs (the lengths are
  public). `prkMatches`, `ivMatches` and `macVerify` are the one branch on that
  bit, in wrappers the audit does not enter: the declassification points. A
  secret is compared with known bytes only through them.

The `Derive` row (`xcrypto/test/constant_time_derive_test.mdk`, probe
`xcrypto/test/ct/derive_probe.mdk`) taints a `Prk` made by `prkFromBytes`, a
salt and a key share made from an X25519 private key; the `Iv`, the `TrafficKey` of each `Aead` and
the `MacKey` it derives are tainted with them. It calls every audited entry,
`extractWith`, and `shared` of each group into `extractShared`, and never a wrapper. The inputs are `info` of
0, 13, 49 and 55 bytes (55 puts the first block's inner hash in SHA-256's
two-block padding class), with `expandTrafficKey` of each `Aead` into
`lib.aead.seal`, sequence numbers 0, 1, 255, 2^32 and 2^62 - 1 into
`recordNonce` and `seal` under a public key of each `Aead`, the explicit parts of
`explicitSeeds` into `explicitNonce` and `seal` under a public AES-128-GCM key,
messages of 0, 32 and 64 bytes each with the right tag and with its last byte
changed, and `shared` of each group, over a public peer, into `extractShared` (the P-256
one over public bytes, so its taint is the salt's). The audited
modules are `lib.derive`, `lib.hkdf`, `crypto.hmac`, `crypto.sha256`,
`lib.aead`, `lib.chacha20_poly1305`, `lib.chacha20`, `lib.aes_gcm`,
`lib.ghash`, `lib.aes`, `lib.key_share`, `lib.x25519`, `lib.field25519`, `lib.p256`,
`lib.field_p256`, `lib.words` and `u32`, never `u64`. On the receipt's toolchain the row has no finding at `-O0` or `-O2`,
every `taint` line is non-zero, `gc 0` holds, and the declassified outputs equal
the library's in the test's own process. Four mutants of the real modules, made
in a scratch copy and run under the probe reduced to skip the ladder, are each
seen red: a secret `if` on the nonce byte in the xor behind `recordNonce` and `explicitNonce` (at `-O0`; whether
it is red at `-O2` is not asserted by a test), a read of a two-element array at a secret bit (both
levels), a `panic` guard comparing a secret nonce byte with a constant (both
levels, whether or not any input meets the constant: a secret compare is a
finding), and an `equalBit` that stops at the first differing byte (both levels).
`derive_test.mdk` holds each export against the primitives it is made of;
RFC 8448 is the independent oracle, in `tls/README.md`.

### The TLS 1.2 PRF

`lib/prf.mdk` makes every secret-dependent step of the TLS 1.2 key schedule an
export with opaque secret inputs and outputs, as `lib/derive.mdk` does for TLS
1.3, so that `tls/lib` holds no TLS 1.2 secret as `Bytes`. It owns the labels
(`extended master secret`, `key expansion`, `client finished`, `server
finished`) and the RFC 7905 layout of the key block; `xcrypto` knows no other.

- **The PRF.** `PRF(secret, label, seed)` is `P_SHA256(secret, label ++ seed)`
  (RFC 5246 § 5, from memory), every HMAC being `crypto.hmac`'s. The module exports no
  general PRF, only the derivations below, so the lengths and labels of the
  four derivations are the module's, never a caller's.
- **The master secret.** `MasterSecret` is `export data`, 48 bytes, with no
  constructor outside the module, no `impl` and no `deriving`. `masterSecret secret
  sessionHash` takes the 32 bytes of a `SharedSecret`, of either group, as
  the pre-master secret and derives the master secret over the session hash
  of the handshake through the ClientKeyExchange (RFC 7627); it returns no
  `Result` and branches on nothing, and refusing a secret is `agree`'s.
  `masterOfShared` is the same derivation from shared-secret bytes already in
  hand, kept for the known-answer rows of `prf_test.mdk`, which cannot make a
  `SharedSecret` from bytes; it is not on the fence of `tls/`, and
  `masterSecret` calls it.
- **The key block.** `keyBlock aead master serverRandom clientRandom` is the
  bytes of `PRF(master, "key expansion", serverRandom ++ clientRandom)` that the
  `Aead` needs, cut as RFC 7905 § 2 (from memory) sets out for ChaCha20-Poly1305 (88 bytes: no
  MAC keys, the client write key of 32 bytes, the server write key of 32, the
  client write fixed IV of 12 and the server write fixed IV of 12) and as
  RFC 5288 § 3 does for AES-128-GCM (from memory; 40 bytes: the two write keys of
  16 bytes, then a 4-byte salt for each side). A GCM salt is held as an `Iv`
  of the salt and 8 zero bytes, so `recordNonce` of it is the salt and the
  sequence number and `explicitNonce` the salt and the explicit bytes of a
  record ("Derivations"). `KeyBlock` is `public export` with four opaque fields
  (two `TrafficKey`s, two `Iv`s) and no `impl`. The fixed IV is made by
  `lib/derive.mdk`'s `ivFromBytes`, the one export `derive.mdk` gained for it.
  `prf.mdk` owns both layouts.
- **The verify data.** `clientVerifyData master hash` is the 12 bytes the
  client sends, public once sent. `serverFinishedCheck master hash tag` is the
  audited verdict, `lib.words.equalBit` of the expected 12 bytes and `tag`, and
  `serverFinishedMatches` is the one branch on that bit, in a wrapper the
  audit does not enter. `masterCheck` and `masterMatches` grade a master
  secret against a key log's bytes in the same way.
- **Lengths** are named by the quantity of the RFC they are (the master secret,
  the verify data, the write key, the fixed IV), not by a fifth `keyLength`.

The `Prf` row (`xcrypto/test/constant_time_prf_test.mdk`, probe
`xcrypto/test/ct/prf_probe.mdk`) taints an X25519 private key, whose key share
and a public peer make a shared secret (`shared`) that `masterSecret` turns into
the master secret;
the master secret, the key block's fields and the verdicts it derives are
tainted with it. It calls every audited entry over hashes of 0, 2, 32 and 34
bytes (the master secret) and of 0, 32, 34 and 100 bytes (the client's verify
data), a right server tag and a changed one, and the key block of each `Aead`
with `lib.aead.seal` under its write keys, never a wrapper. The audited
modules are `lib.prf`, `lib.derive`, `crypto.hmac`,
`crypto.sha256`, `lib.aead`, `lib.chacha20_poly1305`, `lib.chacha20`,
`lib.aes_gcm`, `lib.ghash`, `lib.aes`, `lib.key_share`, `lib.x25519`,
`lib.field25519`, `lib.p256`, `lib.field_p256`, `lib.words` and `u32`. On the receipt's toolchain the row has no finding at `-O0` or `-O2`,
every `taint` line is non-zero, `gc 0` holds, and the declassified outputs
equal the library's. Two mutants of the real module, made in a scratch copy,
are each seen red: an `if` on a secret PRF byte in the verify data (at `-O0`:
at `-O2` clang makes that `if` a select, so the row grades it at `-O0` only, as
the `Derive` row's mutant is), and a Finished comparison that stops at the first
differing byte (`-O0` and `-O2`).

`prf_test.mdk` holds the derivations against two oracles that run outside
Medaka. One is a ten-line Python P_SHA256 over `hmac` and `hashlib`, which the
test's header quotes with the commands, and the other is `openssl kdf
... TLS1-PRF` of OpenSSL 3.5.7; both give the 100-byte test vector of the IETF
list and each value of the fixed inputs. The vector itself is run through a
reference PRF written in the test, because the module exports none; that
reference is then held to `lib/prf.mdk` over secrets of 0, 16, 32, 64, 65 and
100 bytes (the HMAC key is hashed down above 64) and session hashes of 0, 1, 32,
64 and 65 bytes. The 40-byte key block of AES-128-GCM for the same inputs is the
first 40 bytes of what the Python script gives for 88 (it also gives the 88
bytes the test already held) and what `openssl kdf -keylen 40 ... TLS1-PRF`
gives; the test cuts it as two keys of 16 bytes and two salts of 4. RFC 8446 is
the only RFC text on the machine that wrote
this, so the clauses of RFC 5246, RFC 5288, RFC 7627, RFC 7905 and RFC 8422 that the
module and its tests cite are from memory; the live `s_server -tls1_2` rows of
`tls/` hold the pre-master secret, the master secret and the key layout against
OpenSSL's own key log (`tls/README.md`, "Claims").

### Refusals

Every refusal of a `lib/` entry point is a `Refusal` of `lib/refusal.mdk`, not a
`String`: `WrongLength what wanted got` (`keyFromBytes`, `nonceFromBytes`,
`oneTimeKeyFromBytes`, the two AEAD constructors and the two X25519 key
constructors, through `exactLength`), `TooShort what least got`
(`prkFromBytes`), `OutOfRange what lo hi got` (`expand`, and the bit length of
an RSA modulus or exponent, and an exponent below 3, in
`vartime/rsa.mdk`'s `publicKeyFromParts`; and the number of length bytes of a
DER length field, from `vartime/ecdsa_der.mdk`), `NotOdd what` (an even RSA
modulus or exponent, from `publicKeyFromParts`; `NotOdd`, `WrongByte`,
`NotBelow`, `NotOnCurve` and `NotDer` are raised only in `vartime/`),
`CounterExhausted counter blocks` (`encrypt`, `seal`), `ZeroSharedSecret`
(`sharedSecret`, for an all-zero result; it carries no value, and the
refused secret is not returned with it), `WrongByte what wanted got` (a SEC 1
point's first byte, from `pointFromSec1`; a DER tag, from `signatureFromDer`),
`NotBelow what bound` (a point's coordinate that is not below `p`; it carries
the bound's name, not a number, because the coordinate does not fit an `Int`),
`NotOnCurve curve` (`pointFromSec1`) and `NotDer reason` (each BER variant and
trailing bytes, from `signatureFromDer`). `TooShort` and `WrongLength` also
serve `signatureFromDer`, and `WrongLength` the length of a SEC 1 point. The
verification functions of `vartime/rsa.mdk` and `vartime/ecdsa.mdk` return
`Bool`, not a `Refusal`. A caller branches on the constructor.
`display` gives the text, and `xcrypto/test/refusal_test.mdk` pins that text
once, for each constructor, with `WrongLength` and `TooShort` for one byte
(`1 byte`, not `1 bytes`); `ecdsa_der_test.mdk` also pins the two sentences of
the signature reader whose nouns come from a template. The vector tests and the hostile-input tests
compare constructors with `expectEqual`, not text. Every length, size and
counter a refusal carries is public.

### What the harness decides

`xcrypto/testkit/ct_audit.mdk` decides, for one probe program and one list of
audited module ids, whether the probe's secrets reach a branch, an address or a
division in those modules (the audited modules and the stdlib code they call).
No finding means the probe's inputs raised none of the findings below, at the
two levels, on the toolchain below. It does not mean the code is constant time
for other inputs.

A probe is a Medaka program in a project directory. It declares the shim's
functions as `<FFI "c">` externs, marks each secret byte with `ctTaint`, calls
the audited entries, prints `taint <label> <vbits>` for each output before
declassifying it, prints `gc <collections>`, and prints its outputs through
`ctDeclassify`. The shim, `xcrypto/testkit/ct_shim.c`, has five functions:
`ctTaint` marks the low byte of an `Int` as undefined to memcheck, `ctDeclassify`
returns a copy memcheck treats as defined, `ctVbits` reads a summary of the
undefined-bit mask (its low 62 bits, with bit 0 also set when a higher bit is
undefined, so a mask outside an `Int`'s range reads as non-zero instead of
panicking the probe's foreign call, C16), `ctGcCount` reads the collector's collection count, and `ctUninitByte`
reads a heap byte nobody wrote (control C9). Memcheck reports every conditional
jump, address and system call argument computed from an undefined value.

`runAudit` builds the probe with `medaka build --keep-ir` against a runtime
object merged with the shim (`ld -r`) and a non-LTO link (`MEDAKA_NO_LTO=1`),
at `MEDAKA_CLANG_OPT=-O2` and at `-O0`. It runs each build under
`valgrind --tool=memcheck --error-limit=no --track-origins=yes` with
`GC_DONT_GC=1`, so the collector is held off, and runs the same binary again
with `CT_NO_TAINT=1`, which makes `ctTaint` the identity. The findings come
from six arms:

- **`O2`: every memcheck error is a finding.** At `-O2` clang turns a short
  source branch into `cmov`, which memcheck does not report, so a branch that
  survives there is a real one (C3, C4, C5, C10). An error in the probe's own
  code is a finding there too ("levelFinding O2: an error in the probe's own
  code is a finding").
- **`O0`: the walk.** Each memcheck error carries a stack, innermost frame
  first. The rule reads it from the innermost frame outward, and it works in
  the positive direction: a frame is passed over only when it is positively
  one of the helpers below, and a frame is excused only when it is positively
  the probe's own.
  - A frame is passed over only when its symbol starts with `mdk.slot.`,
    `mdk.slotclosure.`, `mdk.slotcall.`, `mdk.vectorcall.` or
    `mdk.nativebridge.` and the kept IR files it under `program`: the slot and
    call helpers the emitter writes. Every other function the kept IR files
    under `program` stops the walk: a module initialiser, a constructor
    wrapper, a lambda made in a lifted loop, a dictionary worker whose name
    is not read below.
  - A local function a `where` or `let` lifts (`go$<module>$N$lb`) is owned by
    its module segment, whatever the kept IR files it under, and so is each
    clone of it that inlining suffixes (`go$<module>$N$lb$inl<K>`, and any
    further `$...` suffix: the name is read as `_ $ module $ _ $ lb $ ...`
    on its `$` segments). A dictionary worker the specialiser makes
    (`$specialize$<len>:<name><key>`, which names the function it was
    specialised from in the `<len>` characters after the colon) is owned as
    that function. A loop or worker of an audited module is audited code and
    stops the walk, whether reached by a tail call, through a private helper
    inlined into the entry (C17, C18) or inside an impl method inlined into
    the probe (C19). A loop of the probe's own module is the probe's. A loop
    of core has an empty module segment and one of the stdlib names its module
    (`go$list$5$lb`): neither is the probe's code, and neither is under audit,
    so each stops the walk and is a finding.
  - The error is excused only when the first frame not passed over is
    `mdk_program_main` or a function of the probe's own module (the stem of its
    file name). The FFI `Int` return of `ctTaint` is range-checked in the
    caller with a branch, which fires on its result; that is the error excused.
  - Any other first frame makes the error a finding: an audited module, any
    other module, an impl, any other function filed under `program`, the C
    runtime or libc (`mdk_alloc`), and a frame memcheck could not unwind
    (`???`). So does a stack of passed-over frames alone, and an empty stack.
    The finding names the first audited frame of the stack when it has one, and
    otherwise the frame the walk stopped at. A frame is named by its function:
    a decodable symbol as `module.binding`, a worker as `specialised
    module.binding`, a lifted function by its lifted name, a lambda as
    `lambda<module>.N` and an impl method as `impl Type.method`.
  - `program` cannot stand for the probe's own code, because the probe's `main`
    is filed there and so are a `where`-bound loop of an audited module, a
    worker and a lambda made in a lifted loop. An audited frame is not
    required in the stack, because a tail call removes the caller's frame
    (C11), and so does a `tail call tailcc` into a loop with no dictionary
    parameters (C13, C14, C15) and into a dictionary worker: the loop's or the
    worker's own name then convicts. At `-O0` the source branch exists, so a
    secret `if` is seen (C2).

  The real `where`-bound loops of `lib/` that the kept IR files under `program`
  are `twentyRounds.go` in `lib/chacha20.mdk` and `blocks.go` in
  `lib/hkdf.mdk`. A secret `if` in each, put there in a scratch copy, is red at
  `-O0` ("ChaCha20 mutant" and "HKDF mutant"), and C12 is the same case in a
  scratch subject. An impl carries a tag that names its module, interface and
  type, and no module id, so a finding in an impl an audited module defines
  reads "outside the probe's own code", not "in audited"; it is still a
  finding.
- **Inlining, at `-O0`.** Each function the probe imports by name from an
  audited module must be a `noinline` function in the kept IR and must be
  called directly from a function outside the audited modules. Medaka inlines
  at every clang level, and an inlined entry runs in the probe's frame, which
  the `O0` rule excuses (C8).
- **Division, at `-O0`.** A `udiv`, `sdiv`, `urem`, `srem`, `fdiv` or `frem` in
  the kept IR whose divisor is not computed from literals alone is a finding,
  in any function reached by direct calls from a function of an audited
  module (C6). A divisor counts as computed from literals when it is a literal
  or a register defined by arithmetic, shift, logic or a cast over such
  values: the `32` in `U32.rotateLeft` is one (C1). Each of the six operations
  is held by a test of `ct_audit_test.mdk` that was seen red with that
  operation dropped from the list. The arm judges the divisor only.
- **Origin.** An error whose undefined value memcheck traces to something other
  than the `ctTaint` client request, or to nothing (`origin` is `None`), is a
  finding at either level (C9, and "originFinding: an error memcheck traces to
  no origin is a finding").
- **Liveness.** Every `taint` line of the probe is non-zero, so the secret
  reached that output (C7). The probe must also print exactly one `gc 0` line
  and exit 0, and its no-taint run must have no memcheck error, no non-zero
  `taint` line and exit 0. The summary count of memcheck's `ERROR SUMMARY`
  must equal the number of errors read from its log. Each of these arms is held
  by a test of `ct_audit_test.mdk` and was seen red with the arm dropped:
  "livenessFindings: each broken run names its arm" (the `gc` line, the no-taint
  run's errors and taint, both exit codes, the missing `taint` line),
  "contextFinding: a summary that disagrees with the errors read, or none",
  "exitFinding", "taintFinding", "plainTaintFinding" and "rowBits" (the ledger
  names the controls).

`withToolchain` fails, and does not skip, when `valgrind`,
`valgrind/memcheck.h` or `clang` is missing, and names it.

The controls were seen red on x86_64 Linux with
`valgrind-3.24.0` and `Debian clang version 21.1.8 (++20251221033036+2078da43e25a-1~exp1~20251221153213.50)`,
as `valgrind --version` and `clang --version` print them. Every `Audit` carries
that receipt, and C1 holds that it names `valgrind-` and `clang version`.

### The attribution matrix

The `-O0` walk is a rule over names and tags. It is checked here against a
generated matrix, not against cases chosen to fit it.
`xcrypto/test/ct_matrix_test.mdk` generates one scratch project with one
audited module per cell and one probe that calls every cell's entry. Each cell
computes `u + v` when the secret `u` is over 100 and `u` otherwise, with a
secret `if` whose two arms both keep the taint; a cell is red at `-O0` when
some finding names the cell's module or holds the cell's probe function. The
axes are:

- **Function kind** (where the decision sits): a private top-level helper
  (`Helper`); a `where`-bound loop with no dictionary parameter (`WhereMono`)
  and with one (`WherePoly`); a recursive `let`-bound function (`LetFn`); a
  lambda (`Lambda`); the `add` of an `impl Num` reached through an audited
  `@noinline` entry (`ImplEntry`) and applied by the probe itself
  (`ImplProbe`); a dictionary-polymorphic helper the compiler specialises at
  `U32` (`Specialized`, whose worker is `$specialize$...`); and a predicate a
  core function (`list.dropWhile`) branches on (`CoreCallee`). Two sibling
  kinds hold the one shape no name owns: a `let`-bound function inside a
  `where` loop (`LetInLoop`) and a lambda made in such a loop and returned to
  the probe (`ReturnedClosure`).
- **Call position**: the call's result used afterwards (`NonTail`), in tail
  position (`Tail`), or in tail position through two `@noinline` private
  functions (`TwoTails`).
- **Inline depth**: 0, 1 or 2 private functions without an attribute between
  the entry and the function holding the decision, each one the inliner may
  fold into its caller.

The test states the outcome it expects of every cell in two functions of the
test file. `expectedO0` gives the `-O0` outcome of a kind and position (a
finding "in audited" a frame of the cell's module, "outside" the probe's own
code with only the cell's probe function in the stack, or excused), and
`expectedO2` the `-O2` outcome of a kind (seen or unseen); both are asserted
over every cell, the `-O2` one as recorded and not as a claim about the
shipped code. Where the compiler did not produce the shape a kind intends
(inlining declined, a dictionary call that keeps its caller's frame, a call
through `__mdk_apply`, no tail call), the expectation is the verdict of the
shape that was built, and the reason is written once for the group in the doc
of `expectedO2`, not per cell. A test holds that every generated cell has a
module of its own.

The `-O0` rule is also run against an oracle, "an error with any frame whose
symbol names the cell's module is a finding", read through `symbolModule`, and
a test fails when the oracle convicts a cell that the rule excuses. The same
matrix with the `if` replaced by a mask blend, the noise converse, has no
finding at either level. The two functions are the source: the expectations
and the one excused kind are in the test.

A walk that passed over every function filed under `program` but the probe's
`main` would excuse two shapes the matrix writes (controls M1 and M1c below):
a dictionary worker (`$specialize$<len>:<name>...`) tail-called by the probe's
function, which leaves no audited frame above it, and a lambda made in a lifted
loop and called or returned to the probe, filed under `program` with no module
in its name. The rule under "What the harness decides" convicts both: a frame
is passed over only as one of the slot and call helpers, a worker is owned as
the function it was specialised from, and any other function under `program`
stops the walk. No cell is convicted by the oracle and excused by the walk.

| Control | Test | Seen red |
|---|---|---|
| M1: the walk passes over every frame filed under `program` but `mdk_program_main` | `ct_matrix_test` and `ct_audit_test` | the matrix test (the six `LetInLoop` tail and two-tail cells and the `ReturnedClosure` cell: `expected Outside, observed Excused`) and "levelFinding O0: a function filed under program that is not a call helper stops the walk" (36 of 37 pass) |
| M1b: a worker not owned as the function it was specialised from | `ct_matrix_test` and `ct_audit_test` | the matrix test (the six `Specialized` tail and two-tail cells: `expected InAudited, observed Outside`) and the worker `symbolModule` test (35 of 37 pass, with the walk test) |
| M1c: both reverted: every `program` frame but `mdk_program_main` passed over and no worker owner | `ct_matrix_test` | the matrix test: the thirteen cells of the two lists above are excused |
| M2a: the `-O0` expectation of the non-tail `CoreCallee` cells written `Outside` for `InAudited` | `ct_matrix_test` | the matrix test: `corecallee_nontail_0`, `_1` and `_2` (`expected Outside, observed InAudited`) |
| M2b: `LetFn` made an excused kind in `expectedO0` | `ct_matrix_test` | "only the impl method the probe applies is excused at O0": the nine `letfn` cells |
| M2c: the cell's module name written without its depth | `ct_matrix_test` | "every cell of the matrix has a module of its own" (`expected 91 but got 31`) |
| M3: the noise converse broken (the blend matrix written as the secret `if`) | `ct_matrix_test` | "the noise matrix" |

The matrix builds its project once per level for the secret `if` and once per
level for the blend; "Running the tests" gives the wall time.

### What the harness does not prove

- **Anything but the native engine.** The interpreter and WebAssembly builds
  are not run, and make no timing promise.
- **Any other toolchain or CPU.** The claim is for the receipt's valgrind and
  clang on x86_64 Linux. Another clang version can compile the same source to
  different code. Nothing is said about instruction timing on any CPU, cache
  behaviour or power.
- **What the collector does with a secret.** The collector is held off
  (`GC_DONT_GC=1`, and the probe prints `gc 0`), so a secret-derived word that
  influences it is unmeasured.
- **The code a user's build ships.** The link is non-LTO, so cross-module
  inlining a link-time optimiser would do is not audited. The `-O0` build is
  the one in which source branches exist, and it is not the shipped code.
- **A branch clang turns into `cmov` at `-O2`.** It is judged by the `-O0`
  build alone (C2, C11). Whether the shipped `-O2` code branches there is not
  read.
- **A secret dividend over a literal divisor.** The division arm judges the
  divisor. `a / 7` with `a` secret leaves a `udiv` at `-O0`, which `-O2`
  strength-reduces, and memcheck reports no error for it: whether a dividend is
  secret is not in the IR. The contract above says no division has a secret
  operand; the harness checks less. A scratch subject with that shape had no
  finding at either level (a scratch probe, not a committed test). No `lib/`
  module divides a secret (the `grep` under "The contract").
- **A division reached other ways.** Division is judged in the kept IR of the
  `-O0` build, over the direct calls from the audited modules' functions.
  Indirect calls, through a closure or a register, are not followed.
- **A module with a division in a function nobody calls.** The arm roots every
  function of an audited module, called or not, so `u64` cannot be audited (see
  "Poly1305"), and nor can any other stdlib module with a non-literal division.
  `u8` is not audited either, for a different reason (by reading `useEntries`):
  the probes import it as `u8 as U8`, which names none of its functions, and
  the inlining arm reports an audited module imported that way as an error. The
  `U8` operations `lib/` calls on secrets are judged as callees.
- **A secret the probe did not mark.** `ctTaint` marks the low byte of an
  `Int`, so a secret `Bytes` is marked byte by byte. The harness judges what
  reaches a branch, an address or a division, not what a secret was.
- **A path the probe did not run.** A probe exercises only the inputs and the
  length classes it runs.
- **The probe's own code at `-O0`.** An error whose walk stops at
  `mdk_program_main` or in a function of the probe's module is excused there,
  and is judged at `-O2`.
- **An audited module's impl method applied to a secret by the probe.** The
  inlining arm checks the functions a probe imports by name, and an impl method
  has no name to import. A probe that applies one directly (an operator, `==`,
  `compare`, `display` or `hash` on a type an audited module defines, such as
  `W a + W b` for an `impl Num W`) has the method inlined into the probe's own
  function at `-O0`, where the walk excuses its branch, and at `-O2` clang may
  make it a `cmov`: the shape is clean at both levels. The attribution matrix
  holds it as the kind `ImplProbe`: its non-tail and tail cells are the only
  cells of the table that the walk excuses at `-O0`, and a test of the matrix
  fails if any other kind is. Its two-tail cells are findings: the call sits in
  `hopB`, a `@noinline` private function of the audited module, whose frame
  the walk stops at. A `where` loop inside the method is not in that limit: the
  inliner clones it under a suffixed lifted name that the walk owns by its
  module, so it is a finding at `-O0` (C19). A method cannot be marked
  `@noinline` (an attribute before an impl method is a parse error), so a probe
  routes every such use through a `@noinline` entry of the audited module,
  which the walk does judge (the matrix's `ImplEntry` cells). No type of
  `lib/field25519.mdk` or `lib/x25519.mdk` has an `impl`, and the must-refuse
  fixtures of `Fe`, `PrivateKey` and `PublicKey` hold that no module of `lib/` or `vartime/`
  has an `impl` of any interface, or a `deriving`, for the type or an alias of
  it. A field type with `impl Num` is the case to watch.
- **A lambda made in a lifted loop, by owner.** The kept IR files a lambda
  made inside a lifted `where` loop under `program` with no module in its
  name, so the walk cannot say whose it is. It stops there and reports
  "outside the probe's own code, in `lambda<program>.N`": a fail-closed
  finding that does not name the audited module. The matrix holds the
  audited-module case (the sibling kinds `LetInLoop` and `ReturnedClosure`):
  every such cell is red at `-O0`, the non-tail ones as "in audited" through
  the caller's frame and the tail and two-tail ones as "outside". Naming the
  owner needs the compiler to tag the lambda with its module (a followup, not
  made). The kept IR files a dictionary worker under `program` as well, and
  the walk owns it by its name, not by the tag.
- **A core branch reached from several call sites.** Memcheck reports one
  error context for repeated reaches of one branch of core code, and the
  harness judges the first stack it prints, so the later reaches are not judged
  on their own stacks. A secret `if` in a stdlib function that two audited
  functions call is judged for the first caller only. The matrix avoids it by
  using `list.dropWhile`, whose stack is shallow and distinct per cell. No
  case was found in which this hides a finding: the verdict is taken at the
  first frame the walk does not pass over, and two reaches that memcheck
  commons share their innermost frames. That was tried with one core
  predicate reached from a probe function and from an audited one, in probes
  that are not committed; no test holds it.
- **The stdlib's `U32` operations.** They are audited as called from the
  audited modules, by the probe's inputs. They are not proved.
- **A secret `Bytes` output.** `Bytes` carries `Eq`, so a caller outside the
  audit can compare a secret with `==`.
- **Security or audit by anyone else.** Nothing here has been audited by
  anyone else.

### What the audit costs

- **Shipped code.** Every secret-bearing entry of an audited `lib/` module is
  `@noinline`, because the audit needs a frame to find. That includes
  `lib.words.loadLE` and `storeLE`, which `chacha20` and `poly1305` call per
  word, so the shipped code makes a call per word that an inliner would remove.
  Every export of `lib/field25519.mdk` is `@noinline` for the same reason, so
  the ladder makes a call per field operation, which an inliner could fold into
  the step; that cost is not measured. In `lib/x25519.mdk`
  `publicKeyFromBytes` and `publicKeyBytes`, which hold no secret, are
  `@noinline` too, because the harness requires every function a probe imports
  by name from an audited module to be (the first run of the probe without it
  was refused). Dropping the attribute is reversible; the inlining arm (C8) is
  then red for every entry.
- **The harness test.** `xcrypto/test/constant_time_test.mdk` is the slowest file
  (its wall time is in the table under "Running the tests"), and each
  primitive adds a row of two probe builds. The X25519 family's rows are in
  `xcrypto/test/constant_time_x25519_test.mdk`, so a scalar multiplication's
  cost is not added to that file's; the matrix adds a file of four builds.

## Variable time

`xcrypto/vartime/` holds the modules that verify signatures: natural numbers,
SHA-384 and SHA-512, the hash selector, RSA, the elliptic curves P-256 and
P-384, the ECDSA signature reader and ECDSA. Signature verification handles
the server's public key, the signature and the message, all of which are on the
wire (design § 5.2), so these modules branch on values and loop to the length of
their operands. The contract for the directory is design § 3: modules in
`vartime/` may only ever be given public data. Each claim below has a row of the
ledger, with its test and a control that was seen red.

### The directory contract

`vartime/` is pure in the checker's sense, like `lib/`: no module of it performs
or names a host effect, and the real-tree arm of `xcrypto/test/boundary_test.mdk`
lists the modules of both directories, asserts it scanned each, and finds nothing.

`vartime/` reaches `lib/` only through `lib/refusal.mdk`. The checker does not
hold this (`xcryptoBoundary` lets `vartime/` load any `lib/` module), so a
real-tree test holds it. For each module of `vartime/` it reads the files
`medaka check --json` lists as loaded, which is the closure of the module's
imports, and names every file under `lib/` but `lib/refusal.mdk`. A `lib/`
module reached through another `vartime/` module, or through a module in
neither directory, is named as well. The test also asserts it read one view per
listed module, so an empty directory cannot pass. Its control is a scratch
project in which `vartime/ok` loads `lib/refusal.mdk` alone, `vartime/leak`
imports `lib.other`, and `vartime/via` reaches `lib/other.mdk` only through
`vartime.leak`: exactly the last two are named. A consequence is that no export
of `vartime/` can name a type defined in `lib/` but `Refusal`, so no secret type
of `lib/` (`Prk`, `Key`, `PrivateKey` and the rest) can appear in one.

The no-impl check of the must-refuse fixtures reads both pure directories. The
compiler accepts an `impl` of a `lib/` type written in a `vartime/` module (an
orphan impl), so the fixtures' `implFreeIn` and `mustRefuse` read every
directory of `xcryptoBoundary`'s `pureDirs`, and an `impl Debug PrivateKey` in a
`vartime/` module is a finding of `x25519_vectors_test.mdk`'s `must-refuse`.

What is not held:

- **Public data only, as a type.** A `Bytes` that came from `lib/` (an `expand`
  output, the X25519 shared secret) can be passed to any export that takes a `Bytes`: `Bytes` is one type, so the
  half of the contract that says what the caller hands over is not
  representable. Only the other half is held, that `vartime/` cannot name a
  `lib/` secret type. The exports that take a `Bytes` are `sha512`, `sha384`,
  `digest`, `fromBytesBE`, `publicKeyFromParts` (two of them), `verifyPkcs1v15`,
  `verifyPss`, `pointFromSec1`, `signatureFromDer` and `verifyEcdsa`.
- **Any timing property of `vartime/`.** No module of it is audited: no probe,
  no row of `constant_time_test.mdk`, `constant_time_x25519_test.mdk` or
  `ct_matrix_test.mdk`; `vartime/` is outside all three. That includes
  `ec.mdk`, `ecdsa_der.mdk` and `ecdsa.mdk`, which branch and loop on a key,
  a message and a signature, all public.

### Natural numbers

`vartime/nat.mdk` holds non-negative integers of any size. A `Nat` is an
`Array Int` of limbs in base 2^24, least significant first, every limb below
2^24 and the top limb not zero, so zero is the empty array and the derived `Eq`
is value equality. A limb is three bytes, so reading bytes is a regrouping, and
2^24 is not the 2^10 of `testkit.refnum`. `impl Ord Nat` compares the lengths,
then the limbs from the top, which is right only because every export returns a
normalised number.

The exports are `zero`, `one`, `ofInt`, `fromBytesBE` (OS2IP, RFC 8017 § 4.2),
`toBytesBE` (I2OSP, § 4.1), `bitLength`, `isOdd`, `add`, `sub`, `mul`, `divMod`
and `modPow`, each total:

| Export | Parameter values the test names | Result |
|---|---|---|
| `ofInt` | negative, 0, `2^62 - 1` | `None`, zero, the value |
| `fromBytesBE` | empty, all zero bytes, leading zeros then a value, 1025 bytes | zero, zero, the value, the value |
| `toBytesBE` | width -1, 0 for zero and for one, exactly the length, one byte short, longer | `None`, `Some` empty and `None`, the bytes, `None`, left-padded with zeros |
| `sub` | `a < b`, `a = b`, `a > b` | `None`, zero, the difference |
| `divMod` | divisor zero, one, `a < b`, `a = b`, one limb, many limbs with top limb 1 and with top limb the maximum | `None`, `(a, 0)`, `(0, a)`, `(1, 0)`, and the reference's quotient and remainder |
| `modPow` | `m = 0`, `m = 1`, even `m`, `e = 0`, base `>= m`, base 0 | `None`, zero, the reference's value, `1 mod m`, the reference's value, zero |

`toBytesBE` has no cap on the width it is given, and the width is the caller's
to bound (see "What is not claimed").

**The bound.** `Int` is 63 bits and its `+`, `-` and `*` panic on overflow. The
"Bounds" table of the module doc derives, row by row, that the widest value any
operation forms is below 2^49, and that no row depends on an operand's length,
because a carry is passed from column to column and never summed over a row.
The longest result is a product, so for operands of up to 2^56 limbs no `Int`
operation overflows; RSA's largest modulus, 8192 bits, is 342 limbs. This is an
argument written in a comment (see "What is not claimed").

**Division** is Knuth's algorithm D (TAOCP vol. 2, § 4.3.1): a one-limb divisor
by short division; otherwise both operands are scaled so that the divisor's top
limb is at least 2^23, each quotient limb is estimated from the top limbs (D3,
with a correction; Knuth's Theorem A puts the estimate at or above the quotient
limb and Theorem B, for a divisor scaled so, at most two above it), the product
is subtracted (D4) and, when the estimate was one too large, the divisor is
added back (D6). The add-back's probability is
near 2 / 2^24, so random operands do not reach it, and the pattern operands of
the pair tests do not either (a control below shows it). The test builds the pair
that takes it: for `n >= 3` limbs, with `B = 2^24`, `v = 2^23 B^(n-1) + (B - 1)`
and `u = B^n`. D3 estimates 2 and no correction applies, but `2v > u`, so the
quotient is 1 and only D6 makes it so. The test runs `n` of 3, 4, 86 and 171,
each shifted left by 0, 5 and 35 bits. A second pair, `u = (2^23 - 1) B^3` and
`v = 2^23 B^2 + (B - 1) B`, takes D3's correction twice: the estimate is
`B - 2` and the quotient `B - 4`. `modPow` is left-to-right square and multiply,
each product reduced by `divMod`'s remainder; an even modulus takes the same
path.

**Cost**, measured natively once and held by no test: one `modPow` of a full-size odd
modulus and base takes about 5 ms at 2048 bits with `e = 65537` and about 20 ms
at 4096 bits; with an exponent of the modulus's size it takes about 1 s and about
7 s. A verification with `e = 65537` costs the first pair of figures; the key
bound admits an exponent of up to 33 bits, which is not measured.

**The oracle.** `testkit/refnum.mdk` has general division, `divMod`: shift and
subtract, each quotient digit found bit by bit, estimating nothing, so it has no
correction step to get wrong. Its `times` sums a product's columns before one
carry pass and its remainder is an array updated in place, which keeps a
2048-bit modular power within seconds; the Poly1305, field and X25519 tests use
the same oracle, and a dropped term in its product column makes all of them red.
`nat_test.mdk` builds every operand twice, as a `Nat` from the bytes and as a
`Whole` from the bytes reversed, and compares results through `toBytesBE`. The
operands are public patterns of 0 to 8192 bits at the limb edges, all-ones
values of whole limbs (each limb `B - 1`) and powers of two, and each operation
is checked over every pair.

### SHA-384 and SHA-512

`vartime/sha512.mdk` is FIPS 180-4 § 6.4 and § 6.5 over `U64`, which wraps as
the standard requires; `sha384` is the same compression from SHA-384's own
initial hash value, cut to six words. The 80 round constants and the two initial
values are spec constants written once, with the section they come from, in the
source. A message must be under 2^59 bytes, because its bit count is an `Int`.
The hash is linear in the message length: the message is padded once, and each
word is read as an 8-byte slice of it, so no read copies the rest of the message.
A 1 MiB message takes about 0.02 s natively (one run), and `verifyPkcs1v15` with
`Sha384` over 1 MiB takes about 0.05 s (one run, an 8192-bit key with a 33-bit
exponent and a signature below the modulus). The scaling test of
`sha512_vectors_test.mdk` holds it for `sha512`: the fastest of five runs on
1 MiB must cost under 10 times the fastest of five on 256 KiB, where a linear
hash costs about 4 times as much and one that copies the rest of the message per
word costs more than 14 times. `vartime/digest.mdk` is `HashAlg` (`Sha256`,
`Sha384`, `Sha512`), `digest` and `digestLength`; SHA-256 is the stdlib's `crypto.sha256`.

They are graded by Wycheproof's `hmac_sha384_test.json` and
`hmac_sha512_test.json`, vendored from the pinned commit by download and never
typed, with a ledger row each. `sha512_vectors_test.mdk` computes HMAC (RFC
2104) with a five-line function of its own over each hash. A `valid` case holds
when the case's `tag` is a prefix of the MAC and its length is the group's
`tagSize` in bits (the suites truncate), and an `invalid` case holds when it is
not. The counts are asserted per suite from one typed row, `hmacRow`: 174 cases,
66 `valid`, 0 `acceptable`, 108 `invalid`; the flag counts, `Pseudorandom` and
`ModifiedTag`, are that row's `valid` and `invalid` counts, since the flags
coincide with the verdicts in both vendored suites. The longest
message of any case is 255 bytes, so the longest input either hash sees is 383
bytes (the 128-byte key block and the message), which is three blocks.

A key longer than the 128-byte block is held by no case (the longest key is 65
bytes), so the hash-down branch of the test's own HMAC is not exercised; it is
test code, not the module. SHA-384's initial value is held only by the
`hmac_sha384` cases.

### RSA verification

`vartime/rsa.mdk` takes a modulus and an exponent, as unsigned big-endian bytes
with leading zero bytes allowed, and gives `Result Refusal RsaPublicKey`. The
key is opaque; it holds `n`, `e` and `k`, the byte length of `n`. DER keys are
not read: the key is built from the two byte strings the suites give.
`publicKeyFromParts` refuses a modulus of fewer than 2048 or more than 8192
bits (`OutOfRange "an RSA modulus in bits" 2048 8192 bits`), an even modulus
(`NotOdd "an RSA modulus"`), an exponent of more than 33 bits, one below 3
(`OutOfRange "an RSA public exponent" 3 8589934591 value`) and an even one
(`NotOdd "an RSA public exponent"`), in that order. The bounds are ring's
(`RSA_PKCS1_2048_8192_*`), and they bound the work a hostile key can cause: the
largest `modPow` is an 8192-bit modulus with a 33-bit exponent. The suites'
`e = 3` keys are accepted. `NotOdd` is the constructor `lib/refusal.mdk` adds for
the key rules; its text is pinned in `refusal_test.mdk`.

`verifyPkcs1v15 alg key msg sig` and `verifyPss alg key msg sig` take the
message, never a digest, and return `Bool`: every refusal is `False`, with no
reason. The hash is named by the caller; no `AlgorithmIdentifier` is read.

The two verifiers share one function, `publicOp` (RFC 8017 § 5.2 RSAVP1 and
§ 4.1 I2OSP). It refuses a signature that is not exactly `k` bytes, then one
that is not below `n`, and otherwise writes `s^e mod n` to the width its caller
names: `k` for PKCS #1 and `emLen = (emBits + 7) / 8` for PSS. Each refusal is a
`None` that the verifier turns into `False`.

**PKCS #1 v1.5** is RFC 8017 § 8.2.2 as encode-and-compare. The signature must be
exactly `k` bytes, else `False`; `s < n`, else `False`; `m = s^e mod n`;
`EM = I2OSP(m, k)`; the answer is whether `EM` equals `00 01 ff...ff 00 T`, where
`T` is the `DigestInfo` of RFC 8017 § 9.2 note 1 with NULL parameters (one fixed
prefix per hash, with its citation) followed by the message's digest. Nothing in
`EM` is parsed, so a padding with BER lengths, a `DigestInfo` without its NULL
parameters, trailing bytes and garbage cannot match. The wycheproof verdict maps
as `valid` to `True`, `acceptable` to `False` and `invalid` to `False`. The 9
`acceptable` cases, one per suite, are flagged `MissingNull`: the `DigestInfo`
without NULL parameters. They are refused, and counted.

**PSS** is RFC 8017 § 8.1.2 over § 9.1.2 with `emBits = modBits - 1` and MGF1 of
§ B.2.1 counting from 0. The salt length is the hash length and MGF1 runs over
the same hash as the signature, as RFC 8446 § 4.2.3 requires of
`rsa_pss_rsae_*` and `rsa_pss_pss_*`. Nothing selects another salt length or
another MGF1 hash. The test asserts that every group of the six suites names
exactly these parameters (`sLen` equal to the hash length, `mgfSha` equal to
`sha`), so a re-pinned suite with another group is a failure, not a skipped
group.

Cases by suite (each file's cases are asserted by verdict, and the test asserts
the counts of eight flags for the PKCS #1 suites and four for the PSS suites):

| PKCS #1 v1.5 suite | Cases | `valid` | `acceptable` | `invalid` |
|---|---|---|---|---|
| `rsa_signature_2048_sha256` | 259 | 9 | 1 | 249 |
| `rsa_signature_2048_sha384` | 258 | 7 | 1 | 250 |
| `rsa_signature_2048_sha512` | 259 | 8 | 1 | 250 |
| `rsa_signature_3072_sha256` | 259 | 8 | 1 | 250 |
| `rsa_signature_3072_sha384` | 259 | 7 | 1 | 251 |
| `rsa_signature_3072_sha512` | 260 | 8 | 1 | 251 |
| `rsa_signature_4096_sha256` | 258 | 7 | 1 | 250 |
| `rsa_signature_4096_sha384` | 259 | 7 | 1 | 251 |
| `rsa_signature_4096_sha512` | 259 | 7 | 1 | 251 |
| the nine together | 2330 | 68 | 9 | 2253 |

| PSS suite | Cases | `valid` | `invalid` |
|---|---|---|---|
| `rsa_pss_2048_sha256_mgf1_32` | 108 | 63 | 45 |
| `rsa_pss_2048_sha384_mgf1_48` | 141 | 95 | 46 |
| `rsa_pss_3072_sha256_mgf1_32` | 108 | 63 | 45 |
| `rsa_pss_4096_sha256_mgf1_32` | 108 | 63 | 45 |
| `rsa_pss_4096_sha384_mgf1_48` | 141 | 95 | 46 |
| `rsa_pss_4096_sha512_mgf1_64` | 179 | 132 | 47 |
| the six together | 785 | 511 | 274 |

One `SuiteRow` per suite is typed in each test: the vendored data's own split of
the suite's cases by verdict and by flag. The `together` row of each table is
not typed: it is `sumCounts` of the suite rows, compared with the counts of the
cases the loader reads, and the number of rows is compared with the number of
vendored files of the family (`rsa_signature_` and `rsa_pss_`). A suite that
loads empty, a vendored suite with no row and a row with no suite each fail, and
so does a suite whose counts differ from its row.

No signature is made anywhere in these tests. The domain rows build theirs from
one vendored valid case of a suite file, through the rows of
`testkit/rsa_grading.mdk` that the two vector tests share (`expectLengthRows`,
`expectValueRows`, `expectMessageRows`, `expectHashMatrix`), so each class is
stated once for PKCS #1 and for PSS:

- the signature's length: 0, `k - 1`, `k`, and `k + 1` with a leading zero
  (value preserved) and with a trailing zero; only `k` verifies;
- a `k`-byte signature of the value `n`, `n + 1`, `n - 1`, 0, 1 and all ones: each
  is refused;
- the valid signature plus `n`, where it still fits in `k` bytes: refused;
- the sample's signature over a message of 0 bytes and of 300 bytes: refused,
  and verified over its own message. The empty message is also held positively:
  each suite holds a valid case with an empty message, and the test asserts that
  it does. A message of 300 bytes is only ever refused, because the suites'
  valid messages run from 0 to 32 bytes and the tree cannot sign;
- the same signature under each `HashAlg`: accepted only for the hash it was
  made with.

**What the vectors do not reach.** The signature lengths of the PKCS #1 suites
are `k`, 0 and 6 bytes: no suite holds a signature of length `k + 1`, `k - 1` or
`k ± 2`. The case "the signature is 2 bytes too long" is `k` bytes long, with two
zero bytes at its end. The only held check of the length rule is therefore the
constructed `k + 1` row (R-M1 below). The PKCS #1 encoding has no separate "at
least 8 bytes of padding" test: `PS` is `k - |T| - 3` bytes, at least 170 for
every key the constructor accepts (`k = 256` and SHA-512), so the minimum is
implied by the key bound and is not a check that a mutation can remove. The
`ShortPadding` case is refused because its first bytes differ from `00 01`.

**The interpreter.** The vector tests run natively only. One spot check was made
outside the tests: `medaka run` of a one-file program with one 2048-bit key and
the valid case `tcId 2` of `rsa_signature_2048_sha256_test.json` (hex read from
the suite by a script), three verifies (the case, the same signature under
another hash, the signature against another message), printed `True`, `False`,
`False`, and the native build printed the same lines. `medaka run` took 9.96 s
including its front end (stdlib prelude, `vartime.*`, parse and check); the
native run took 0.005 s. The interpreter figure was not split between the front
end and the three verifies. The program is not in the repository.

### Elliptic curves

`vartime/ec.mdk` holds the curves P-256 and P-384 (`y^2 = x^3 - 3x + b` over a
prime field, cofactor 1) and their group law on public points. The constants
are NIST SP 800-186 § 3.2.1.3 and § 3.2.1.4, which FIPS 186-5 cites, each
written once in the module with its citation. A field element is a
`vartime.nat` number: a product is reduced by `divMod`, and the inverse that
returns a point to affine coordinates is Fermat's, `z^(p-2)` by `modPow`. No
field value is an `Int`. A `Point` is a curve and affine coordinates below `p`
that satisfy its equation; the point at infinity is never a `Point`, so `add`
and `mulAdd` give `None` where a sum is infinity, and where the two points are
on different curves.

**Keys.** `pointFromSec1 curve bytes` reads SEC 1 § 2.3.4's uncompressed form
`04 || X || Y`, each coordinate exactly `coordinateLength` bytes (32 and 48),
and nothing else. It refuses, in this order and each with its own `Refusal`:
another length (`WrongLength`), another first byte (`WrongByte`: `00`, the
infinity encoding, `02` and `03`, the compressed forms, and any other),
an `x` and then a `y` that is not below `p` (`NotBelow`), and a point off the
curve (`NotOnCurve`). The range check comes before the equation because the
equation is read modulo `p`: `(p, y0)` satisfies it whenever `(0, y0)` does,
and `(0, y0)` with `y0 = b^((p+1)/4) mod p` is on both curves, so it is
accepted and `(p, y0)` is refused. There is no check that `n Q` is infinity.
The module doc argues that both curves have cofactor 1 (SP 800-186), so every
point on the curve but infinity has order `n`; no test holds that (see "What is
not claimed"). `pointToSec1` is the encoding back: `pointFromSec1 c
(pointToSec1 q)` is `Ok q`.

**The group law** is Jacobian `(X, Y, Z)`, `Z = 0` the point at infinity, with
both formulas from one source, the Explicit-Formulas Database's
"shortw-jacobian-3": doubling `dbl-2001-b` and addition `add-2007-bl`.
Addition takes three cases before its formula, each needed because the formula
is wrong there:

- an operand at infinity gives the other operand (the formula reads `Z = 0` as
  a number and returns infinity); `mulAdd`'s accumulator starts at infinity,
  so every `mulAdd` row reaches this case;
- `H = 0` and `r = 0`, `P = Q`: the sum is the double (the formula gives
  `(0, 0, 0)`);
- `H = 0` and `r != 0`, `P = -Q`: the sum is infinity.

Doubling takes one case, infinity doubles to infinity. Its other special
point, `y = 0`, is not reached: a point with `y = 0` has order 2, and on a
curve of odd prime order there is none. No input reaches it, so no test holds
it (see "What is not claimed").

**Multiplication.** `mulAdd a P b Q` is `a P + b Q` by Shamir's simultaneous
method. Both scalars are reduced modulo `n` first, then one pass from the top
bit of the longer one down doubles the accumulator and adds `P`, `Q` or the
precomputed `P + Q` by the two bits. `P + Q` comes from the same addition, so
`Q = P` takes the doubling case and `Q = -P` gives infinity, which the pass
then adds as nothing. The reduction makes a scalar of any length cost one
division and at most the bit length of `n` steps.

**Fail-closed arms.** The curve constants are fixed literals, and four helpers
have an arm that no export reaches: `natOfHex` (a literal that is not
hexadecimal), `modulo` and `finverse` (a zero modulus) and `coordinateBytes` (a
value wider than its field). Each panics there, so a typo in a constant is a
loud failure on first use and not a zero that passes for a modulus or an empty
encoding. `Point` is opaque and its coordinates are reduced, `mulAdd` reduces
its scalars before it encodes them, and `affineOf` returns before it inverts a
zero, so no argument of an export reaches one of the four. That is an argument
from the source and a probe run outside the tree (inputs of 1 MiB, scalars of
10^5 bits and of 1 MiB, infinity sums, points of the other curve, a zero `r`
and `s`, none of which panicked); no committed test holds it (see "What is not
claimed"). `ec` exports no remainder, so `ecdsa.mdk` keeps its own, which
returns an `Option` and reads a zero modulus as a refusal: an exported
remainder that panics would put a panic behind an export. `minus` keeps a
default of zero for `x < y`, which its callers rule out.

**The oracle.** `ec_test.mdk` has a test-local affine reference over
`testkit.refnum`: chord and tangent in one function, with a case for `P = -Q`
and its own Fermat inversion (square and multiply over `refnum.divMod`). It
shares no formula, coordinate system or number representation with the
module. An inversion costs tens of milliseconds there, so the reference checks
single additions and multiplications by the short scalars the test lists;
full-size scalars are checked by group identities, which hold only when the
arithmetic does: `a G + b G = (a + b) G`, `Q = P`, `Q = -P`, `a P + (n - a) P`
at infinity, scalars of `n` and above, and a 1000-bit scalar equal to its value
mod `n`. No curve constant and no vector byte is typed in the test: `p` is
written as its formula in powers of two, `b` is computed by the reference from
`G` and the equation, and the second point of the generic rows is `(0, y0)`,
which the reference builds.

**The constants** are held by consistency rows and by the vendored signatures,
not by a comparison with the standard. `b` is derived from the module's own
`G`, so the rows hold that the module's `b` agrees with its `G` (it accepts
`G` and `(0, y0)`), that `p` equals its formula (the module's `-G` has
`p - Gy` as its `y`), and that `n` is the order of `G` (`(n - 1) G = -G` and
`(n - 1) G + G` is infinity). Their agreement with SP 800-186's values was
recomputed outside the tree, once, in a script that is not committed: a limit,
and not a held claim.

**Cost**, measured natively once with a built probe and held by no test: one
`mulAdd` with both scalars of full size takes 8.25 ms at P-256 and 19.6 ms at
P-384 (the fastest of ten runs), and one verification of `tcId 1` of each
suite, with process start and key decoding included, takes about 20 ms at
P-256 and 28 ms at P-384. The same P-384 verify takes about 0.11 s inside
`medaka test` (the order row's measure, under "ECDSA signatures"), so a time
printed by a test is not that of a built program. The scaling row of
`ec_test.mdk` holds a ratio, not a time.

### ECDSA signatures

**The reader.** `vartime/ecdsa_der.mdk`'s `signatureFromDer` is `Ok (r, s)`,
with `r` and `s` as read and of any size, exactly when its input is the DER
encoding of `SEQUENCE { r INTEGER, s INTEGER }` (RFC 5480 § 2.2.3; RFC 8446
§ 4.2.3 carries an ECDSA signature as this value), and the `Refusal` of the
first rule it breaks otherwise. BER lets an encoder choose among encodings of
one value and DER takes one; the reader accepts the DER one only, so a
signature has exactly one accepted encoding. The rules are ITU-T X.690's:

- the tags are `30` and then `02` twice (§ 8.1.2); another byte is `WrongByte`,
  and an input that ends where a tag, a length field or an INTEGER's content
  is due is `TooShort`;
- a length is definite and minimal (§ 10.1, § 8.1.3): one byte below 128, else
  `80 + k` and `k` bytes with no leading zero byte, and a value below 128 never
  takes the long form; the indefinite `80` (§ 8.1.3.6) is refused; each of
  these is `NotDer` with its reason;
- an INTEGER holds at least one byte (§ 8.3.1), is not negative (its first
  byte is below `80`: two's complement) and has no redundant leading `00`
  (§ 8.3.2): `NotDer`;
- the SEQUENCE's length is the number of bytes after its own length field
  (`WrongLength` if not), and those bytes are exactly the two INTEGERs: a third
  element, or a byte after the second INTEGER inside the SEQUENCE, is `NotDer`,
  and a byte after the SEQUENCE makes its length differ from the rest, which
  is `WrongLength`.

A long-form length of `k` bytes is read into an `Int` only when `k` is at most
the number of bytes of the input's own length and at most 7 (so the value is
under 2^56): a length field of 2^31 up to 2^64 - 1 in a short input is
`OutOfRange` before it is accumulated, because `acc * 256 + byte` panics on
`Int` overflow. The input is copied to an array once and read by index, and
each INTEGER's content is sliced once, so the work is linear in the input.

The reader refuses signatures of each ECDSA suite in 21 classes of its own
(a constructor and what it names), every one `invalid`, and reads every `valid`
one. The count of each class is pinned in `ecdsa_der_test.mdk`, and the 21
counts sum to the 219 refusals of a suite: the test computes that sum, and
nothing types the 219. The number read is the suite row's count of `valid`
cases, from `testkit.wycheproof`. The pinned class counts are a census of the
vendored data, not derived counts; four of them equal the figures of an
independent strict reader written in another language over the same files
(negative INTEGERs 35, bytes after the second INTEGER 10, indefinite lengths 11,
and a tag other than `02` where an INTEGER is due 110, the last being four of
the reader's classes added), and the test holds those four.

**The verifier.** `vartime/ecdsa.mdk`'s `verifyEcdsa key msg sig` is FIPS 186-5
§ 6.4.2, in this order: `signatureFromDer`, else `False`; `1 <= r < n` and
`1 <= s < n`, else `False`; `e`, the integer of the curve's hash of the
message; `w = s^(n-2) mod n` (`n` is prime); `u1 = e w mod n` and
`u2 = r w mod n`; `R = u1 G + u2 Q` by `mulAdd`, with infinity giving `False`;
and `True` exactly when `x(R) mod n = r`. The key is an `ec.Point`, so
`pointFromSec1` is the whole of its validation. The function takes the message,
never a digest, and `curveHash` is the one hash a curve is verified with:
SHA-256 for P-256, SHA-384 for P-384, the two curve-matched schemes of RFC 8446
§ 4.2.3. There is no hash parameter. The digest is exactly `coordinateLength`
bytes and `n` has exactly `8 coordinateLength` bits, so FIPS 186-5's truncation
is the identity and is not built; another pairing of hash and curve would need
it. The range checks come before any arithmetic, so a signature whose `r` or
`s` is a 512 KiB INTEGER costs the DER read and one comparison (that is the
module's order; one test holds the part that they precede the point
multiplication, see "The order of the range checks" below), and they come
before the equation because `mulAdd` reduces its scalars modulo `n`, so
`(r + n, s)` would give the `R` of `(r, s)`. The comparison reduces `x(R)`
modulo `n` because the signer's `r` is `x mod n` and `x` lies in `[0, p)`, which
can reach past `n`. High `s` is accepted: a signature and its twin `(r, n - s)`
both verify (FIPS 186-5 has no low-`s` rule), and a caller that wants one
encoding per message adds that rule.

Both suites are graded under `valid` is `True` and `invalid` is `False`; the
suites hold no `acceptable` case at this pin, and the typed counts assert it.
Every group is asserted to name the curve-matched pair of its suite, so a
re-pinned suite with another pairing is a finding, not a skipped group. The
rows, `ecdsaP256Row` and `ecdsaP384Row` of `testkit/wycheproof.mdk`, shared by
both ECDSA tests and typed there, one `SuiteRow` per suite, are the vendored
data's split by verdict and, in `ecdsaFlagNames` order, by each of the 17 flags:

| ECDSA suite | Cases | `valid` | `acceptable` | `invalid` |
|---|---|---|---|---|
| `ecdsa_secp256r1_sha256` | 484 | 174 | 0 | 310 |
| `ecdsa_secp384r1_sha384` | 504 | 194 | 0 | 310 |

The two together are not typed: `expectSuitesTogether` compares the `sumCounts`
of the rows with the counts of the cases the loader reads, and the number of
rows with the number of vendored `ecdsa_` files. A suite that loads empty, a
vendored suite with no row, a row with no suite and a suite whose counts differ
from its row each fail.

No signature is made anywhere in these tests. The domain rows build theirs from
the valid case `tcId 1` of each suite (an empty message): the case verifies,
re-encoding `(r, s)` verifies, and `(r, n - s)` re-encoded verifies (the
constructed row for high `s`); `(s, r)`, `(r + n, s)`, `(r, s + n)`,
`(n - r, s)`, `(0, s)`, `(r, 0)`, `(n, s)`, the signature with one trailing
byte, the signature under the other suite's key, under `G` and under `-Q`, over
the message `00` and over a 1 MiB message, are each refused. The other suite's
own signature over its own message verifies, so the refusals cannot all pass
because the verifier refuses everything.

**What the vectors do not reach.** The suites' keys equal to `G` and to `-G`
occur only in `invalid` cases (`tcId` 444 to 447 of the P-256 suite, by an
independent census of the file, not by a test), so the precomputation
`P + Q` with `Q = G` is held by the constructed `mulAdd a G b G` rows and not
by the vectors (E-M3 in the ledger).

**The order of the range checks.** One row of `ecdsa_vectors_test.mdk`
compares the time of refusing a signature whose `r` is a 512 KiB INTEGER (valid
strict DER, so the reader accepts it and the range check is what refuses it)
with the time of one in-range verify on the same P-384 key, the fastest of ten
runs each, and asserts that the refusal is the faster. A range check placed
after the point multiplication (`mulAdd`, the dominant cost of a verify) adds
that multiplication to arithmetic on 512 KiB, and is red. Measured by
`medaka test` on the shared box: two runs gave a verify of 0.115 s
and 0.109 s and a refusal of 0.0056 s and 0.0058 s, about 20 times faster; with
the range checks after the equation one run gave a refusal of 0.21 s against a
verify of 0.15 s, and the row failed. Those figures were measured once and are
held by no test as a number. The row does not hold that the range check
precedes the digest or the `modPow`: a check placed after both and before
`mulAdd` passes it. P-256's margin is thinner, so the row uses P-384. The
scaling row of the same file (512 KiB under 10 times 128 KiB) does not hold the
order either.

**The interpreter.** The vector tests run natively only. One spot check was
made outside the tests: `medaka run` of a scratch program that verifies `tcId 1`
of the P-256 suite from typed hex printed `True`, as did the native build of the
same program. `medaka run` took 28.6 s including its front end (the module
closure's load and check dominate); the native build took 2.4 s and its run
0.02 s. It is not a committed test and the program is not in the repository.

## Claims ledger

One row per claim that holds now. The test file is where it is checked. The
control is a change, made to a copy of the code or to the data, that turns the
test red; a control is listed only if the test was seen red under it. A claim
with no row below is not made. `K<n>` is the title prefix of a test in
`xcrypto/test/boundary_test.mdk`; the other tests of that file are the two pins,
a pin-reader test, a walk test, the real-tree arm, the closure test and its control. `C<n>` is the title
prefix of a test in `xcrypto/test/constant_time_test.mdk`, C1 to C19; the other
tests of that file are the `HKDF` test and its tails test, the `Words`,
`ChaCha20`, `Poly1305` and `AEAD` tests, and the two mutants of the real
modules. The `Field25519` and `X25519` tests and their four mutants are in
`xcrypto/test/constant_time_x25519_test.mdk`, and the matrix is
`xcrypto/test/ct_matrix_test.mdk`. `E-M<n>`, `D-M<n>` and `V-M<n>` name the
changes to a copy of `vartime/ec.mdk`, `vartime/ecdsa_der.mdk` and
`vartime/ecdsa.mdk` that the rows of those modules cite; E-M9 and E-M10 are the
`P = -Q` case returning the double and `pointToSec1` writing a first byte of 5.
The other labels each name a change to a copy of the code or data a row cites, and
the prefix is what it is a control of: N-M, the natural-number module
(`vartime/nat.mdk`); R-M, the RSA key and PKCS #1 v1.5 verification
(`vartime/rsa.mdk`); P-M, the PSS verification (`vartime/rsa.mdk`); S-M, the
SHA-384 and SHA-512 module (`vartime/sha512.mdk`); B-M, the boundary checker
(`xcrypto/test/boundary_test.mdk`); F-M, the field arithmetic
(`lib/field25519.mdk`); M-H, M-C, M-P, M-A and M-X, HKDF, ChaCha20, Poly1305, the
AEAD and X25519 of `lib/`. P-M6, E-U1, V-U1 and V-U2 name changes (to the PSS
verification, to the doubling of `vartime/ec.mdk` and to the checks of
`vartime/ecdsa.mdk`) that no test turns red, and appear only under "What is not
claimed". `C1` to `C8`, in the rows of the dependency rule, are its refusal classes (see
"What the checker is"), not the `C<n>` titles of `constant_time_test.mdk`; those rows
cite their tests by title. A number after a prefix is
only a name in this ledger.
`medaka test` prints each file's count.

| Claim | Test file | Control that reds |
|---|---|---|
| R0: a module whose source holds a line shaped like a snapshot section header has no parse view and is a finding. K54. | `xcrypto/test/boundary_test.mdk` | the parse's `Err` arm of `scanModule` returns no finding: K54 goes red. |
| `check --json` lists the module and the stdlib file it imports, and the parse holds the module's declarations, so neither view can go empty unseen. K55, K56. | `xcrypto/test/boundary_test.mdk` | `loadedFiles` returns `Ok []`: K55 and 37 more go red. The parse reader returns `Ok []`: K56 and 21 more go red, the two stdlib pins among them. |
| R0: a `check --json` that prints no files list is a finding, not a skip. K63 runs the checker with a stub compiler that prints `{}` for `check --json` and runs the real compiler for every other verb. | `xcrypto/test/boundary_test.mdk` | an unreadable files list gives no finding: K63 goes red. |
| R0: a module whose own file is absent from the files `check --json` lists is a finding, for a list of other files, a list of a file whose name only ends the same way, and an empty list. K65 (a stub compiler that lists one stdlib file) holds the first; two tests of the sibling hold all three arms and the clean one. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | the own-file test made always true: K65 and one test of the sibling go red. An empty list made clean: that same sibling test goes red, and K65 stays green, so the empty-list arm is held by the sibling alone. |
| R1: a row written in a data field, a newtype field, an alias, an extern or an impl head, on one line or after a line break at column 0, names no label the directory does not allow. A row in an annotation inside a body or under an attribute is read too. K5, K8, K17 to K20, K42, K43, and four `declFindings` tests of the sibling. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | `declFindings` finds no disallowed label: K5, K8, K17, K18, K19, K20, K42 and K43 go red, and four tests of the sibling. |
| R2: an impl of an interface that is not vetted and not declared in a pure directory is a finding. K15 (unvetted), K37 (`Arbitrary`), K50 (an interface declared in a shell directory is not vetted). | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | every impl treated as vetted: K15, K18, K19, K20, K37 and K50 go red, and one test of the sibling. |
| R3: a `test` or a `prop` in a module that is not a `*_test.mdk` sibling is a finding, whether or not it names a label. K29, K47, K53. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | `testFindings` returns `[]`: K29, K47 and K53 go red, and one test of the sibling. |
| R5, the closed import world: a pure module loads only stdlib files, its own directory and its `imports` directories. The file loaded is judged: a project module named like a stdlib module, a blank or a comment inside a dotted path and a dependency named like a stdlib directory are each found. K23 to K28, K44, K45, K46. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | no file counts as outside: K23 to K28, K44, K45, K46 and K62 go red, and two tests of the sibling. |
| R5, the spelling: every import a pure module writes names a stdlib module or is spelled `dir.module` with `dir` a directory its `imports` row allows. A bare sibling (`import helper`) is a finding, with a decoy of that name at the project root or in `test/`, because an entry in another directory loads the decoy. K57 holds the finding arms. K59 holds that `lib.helper` is clean with decoys at the root, in `test/` and in `test/lib/`. K11 and K51 hold that a directory the zone does not allow is a finding. Three tests of the sibling hold the arms over synthetic parses. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | every spelling accepted: K11, K51, K57 and one test of the sibling go red. Any `dir.module` accepted: K11, K51 and the same sibling test go red. An allowed `dir.module` not accepted: K59 goes red. |
| R5, the shadow: a `.mdk` file of the project, `test/` and `testkit/` included, whose path ends with the path of a stdlib module, at a segment boundary, is a finding, because an importer in its directory loads it in place of the stdlib module. K58, and one test of the sibling. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | the shadow findings dropped from the report: K58 goes red. No file matches: K58 and the sibling test go red. A match at any string suffix, not a segment boundary: the sibling test goes red. |
| R5, the project-root file: an import spelled from an allowed directory is a finding unless the file at that path under the project root exists and is among the files the loader opened for the module. It is a finding when an entry-directory file captures the spelling and the loader read nothing else for it (`lib/lib/x.mdk` for `lib.x`, `lib/sub/lib/y.mdk` one level down, `vartime/lib/x.mdk` for a `vartime` module that reaches `lib/p`), and when the root file exists but a second file at the entry-directory path was read instead. The test is over the module's set of loaded files, so it is not a per-import test (see the limits). K66, K67, K68, K70 and K73 (a `vartime.w` spelling), and two tests of the sibling. K59 and K69 hold that `lib.helper` and `lib.sub.y` are clean with decoys elsewhere. K72 holds that a root file that is a symbolic link to another file is judged by its canonical path, and is clean when the loader read the target. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | the rule's findings dropped from the report: K66, K67, K68, K70 and K73 go red. The rule returning no finding: those five and two tests of the sibling go red. The rule restricted to spellings not from `vartime`: K73 goes red. A root file's identity taken as its path, not its canonical path (`resolved = f`): K72 goes red. |
| A root given relative to the working directory, such as the default `MEDAKA_ROOT=.`, is read as its absolute path. K71 builds its tree under the working directory and passes the path relative to it. | `xcrypto/test/boundary_test.mdk` | `checkTreeWith` not canonicalising its root: K71 goes red. |
| R5, the fences: a pure module loads nothing under a directory its fence names. K11, K21, K34, K36, K49, K51. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | the fences never match: K11, K21, K34, K36, K49 and K51 go red, and two tests of the sibling. |
| R6: a module that fails `medaka check` is a finding. K9, K35 (a pure module importing a path that does not resolve inside the project). | `xcrypto/test/boundary_test.mdk` | a failing `check` gives no finding: K9 and K35 go red. |
| R7: the checked type of a top-level binding names no host label, for a written row, an inferred row, a private binding, an alias that holds a row, a parameter, the `IO` label, a module one directory down and a module under `vartime/`. K1 to K4, K6, K7, K10, K22, K38. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | `bindingFindings` returns `[]`: K1 to K4, K6, K7, K10, K13, K22, K30, K38, K41 and K48 go red, and one test of the sibling. |
| A `*_test.mdk` sibling under a pure directory is not read, and a module whose name only ends in `test.mdk` is. K30, K48. | `xcrypto/test/boundary_test.mdk` | test siblings read like any module: K30 goes red. The exemption widened to the suffix `test.mdk`: K48 goes red. |
| R1: a row nested in another row's result type, in a data field, is read. K60. | `xcrypto/test/boundary_test.mdk` | the descent into a node's children stops at a matched node: K60 goes red. |
| R2 and R3: an impl and a prop under an attribute are read. K61. | `xcrypto/test/boundary_test.mdk` | only top-level impls read: K61 goes red. Only top-level props read: K61 goes red. |
| R5: a pure module that loads a file outside its allowed directories is a finding when the project tree sits inside `MEDAKA_ROOT`, where a stdlib prefix of `MEDAKA_ROOT` would cover the file. K62. | `xcrypto/test/boundary_test.mdk` | the stdlib prefix widened to `MEDAKA_ROOT`: K62 goes red. |
| The scratch directory a module's parse is rendered into is removed once the parse is read, and when the snapshot rendered nothing (a compiler that does not exist, which exits 127). K64. | `xcrypto/test/boundary_test.mdk` | the directory kept: K64 goes red. |
| A directory the boundary names whose canonical path is empty or relative is a finding, because such a prefix would admit or fence nothing, or everything. One test of the sibling, over `importFindings` and `fenceFindings`. | `xcrypto/testkit/boundary_test.mdk` | the finding dropped: that test goes red. An empty prefix matching every file: that test goes red. |
| `xcryptoBoundary` fences `lib/` from `vartime/` and `testkit/`, and `vartime/` from `testkit/`. | `xcrypto/test/boundary_test.mdk` | `fences` emptied: K21, K34, K36 and K51 go red. |
| `xcryptoBoundary` lets `vartime/` load `lib/`. K39, K51, K52. The narrower rule, `lib/refusal.mdk` only, is the closure row below. | `xcrypto/test/boundary_test.mdk` | `lib` dropped from `vartime`'s `imports` row: K39, K51 and K52 go red. |
| `xcryptoBoundary` leaves `Arbitrary` off its vetted list, because its `arbitrary` is `Unit -> <Rand> a`. K37. | `xcrypto/test/boundary_test.mdk` | `"Arbitrary"` added to `pureIfaces`: K37 and pin 1 go red. |
| Pin 1: only `stdlib/core.mdk` declares an interface, its interfaces are exactly `pureIfaces` plus `Arbitrary`, and only `Arbitrary`'s declaration names a host label, which is `Rand`. The declarations are read under an attribute too. | `xcrypto/test/boundary_test.mdk` | `"Generic"` dropped from `pureIfaces`: pin 1 goes red. A stdlib module added that declares an interface: pin 1 goes red. `display : a -> <Stdout> String` in a copy of `core.mdk`: pin 1 goes red. |
| Pin 2: no stdlib `data`, `newtype` or `type` declaration writes a host label in a row, and exactly five of them write a row at all. The declarations are read under an attribute too. | `xcrypto/test/boundary_test.mdk` | a stdlib module added that holds `type Probe = Unit -> <Clock> Int`: pin 2 goes red. `@deprecated "x"` over `export type Hidden = Unit -> <Clock> Float` added to a copy of a stdlib module: pin 2 goes red. |
| The pins' own readers see an interface and a type declaration under an attribute, and under two stacked attributes. | `xcrypto/test/boundary_test.mdk`, the test "pin readers" | the reader that strips attributes returning the attribute node: "pin readers" goes red. The reader stripping one level only: "pin readers" goes red. |
| `checkBoundary` is an `Err` when the project has no `medaka.toml` under the root, so a wrong root cannot read as absent pure directories. K40. | `xcrypto/test/boundary_test.mdk` | the manifest test replaced by a test that the project directory exists: K40 goes red. |
| C1, the spelling: a pure module of a project with a deps row writes only a stdlib path, `dir.x...` for an allowed `dir`, or `n.e.x...` for a pair of its deps row. A directory the row does not name, a bare dependency directory and an undeclared dependency are findings. | `xcrypto/testkit/boundary_test.mdk`, the four titles that begin "spellingFindings: a module of a directory the deps row names", "spellingFindings: a dependency directory the row does not name", "spellingFindings: a stdlib module" and "spellingFindings: a bare sibling"; `xcrypto/test/boundary_deps_test.mdk`, "matrix: spellings outside the deps row" | `spellingFindings` returning `[]`: matrix tests went red. Seen red when added; not re-run on the final tree. |
| C2, the target: a spelling's target file exists, its canonical path is under the spelled directory, and the loader opened it, so a symbolic link out of the directory is judged by what it points at. | `xcrypto/testkit/boundary_test.mdk`, the two titles that begin "targetFindings:"; `xcrypto/test/boundary_deps_test.mdk`, "matrix: an own file at a dependency's path, and symbolic links" and "matrix: manifest paths and package names" | `targetFindings` returning `[]`: matrix tests went red. Seen red when added; not re-run on the final tree. |
| C3, the reach: every file `check --json` lists for a pure module of a project with a deps row is in the stdlib, in a directory it may load, or in a directory a dependency's deps row lets it reach, and in no fenced directory. A dependency's test kit is outside the reach. | `xcrypto/testkit/boundary_test.mdk`, "importFindings: a file under a dependency directory the reach holds" and "importFindings: a dependency's test kit, outside the reach"; `xcrypto/test/boundary_deps_test.mdk`, "matrix: spellings outside the deps row" | `importFindings` returning `[]`: matrix tests went red. Seen red when added; not re-run on the final tree. |
| C4, the closure: every file a dependency's own instance loaded for a dependency file of `L(M)` is in `L(M)`, so a consumer file that takes the place of a dependency's stdlib import, or a dependency file its instance never viewed, is a finding. | `xcrypto/testkit/boundary_test.mdk`, "closureFindings: every file a dependency module loads alone is loaded here" and "closureFindings: a captured stdlib import, and a dependency file its instance never viewed"; `xcrypto/test/boundary_deps_test.mdk`, "matrix: a captured import, a failing dependency, and a cycle" | the call of `closureFindings` in `scanModule` replaced by `[]`: matrix tests go red, among them "matrix: a captured import, a failing dependency, and a cycle". Re-run on the final tree. |
| C5, the manifests: a project's manifest and those of the projects reached through a deps row declare each dependency once, as `name = "path"`, at `root/<name>`, whose manifest names the package `name`, and the name is not a stdlib module's first segment or a directory a registered instance names. | `xcrypto/testkit/boundary_test.mdk`, the three titles that begin "manifestFindings:"; `xcrypto/test/boundary_deps_test.mdk`, "matrix: manifest paths and package names", "matrix: manifest lines the loader and toml read differently" and "matrix: dependencies named like a stdlib module or directory, or a spelling directory" | `manifestFindings` returning `[]`: matrix tests went red. Seen red when added; not re-run on the final tree. |
| C6, the instances: a deps-row dependency without a registered instance, a cycle in the registry, a paired directory that is not pure there and one that holds no module are findings, each prefixed `dependency <n>: `; a dependency's findings are the consumer's. | `xcrypto/testkit/boundary_test.mdk`, "instanceFindings: registered dependencies whose checks ran clean" and "instanceFindings: an unregistered dependency, a cycle, a directory not pure there, and a dependency's findings"; `xcrypto/test/boundary_deps_test.mdk`, "matrix: a deps-row directory that holds no module" | `instanceFindings` returning `[]`: a matrix test went red (seen red when added). The empty-row check removed from `scanProject`: "matrix: a deps-row directory that holds no module" goes red, 2 of 2 rows (re-run on the final tree). |
| C7, the interfaces: an impl of an interface a deps-row dependency's pure directory declares is vetted, and one of an interface in its test kit is a finding. | `xcrypto/testkit/boundary_test.mdk`, "implFindings: an impl of an interface that is not vetted", "implFindings: a vetted impl, with a context" and "implFindings: an impl whose interface is not a string is a finding"; `xcrypto/test/boundary_deps_test.mdk`, "matrix: impls of a dependency's interface and of its test kit's" | `implFindings` returning `[]`: a matrix test went red. Seen red when added; not re-run on the final tree. |
| C8, a `medaka.toml` below the project root, by name: any path under the project but `medaka.toml` at its root whose last segment is `medaka.toml` in any ASCII letter case, or with U+212A for the `k`, is a finding, in a pure directory, beside `test/` or `testkit/`, in a dot-directory, as a link to a file or to a directory, and as a directory. `medaka.toml.bak`, `medaka.toml~` and `notmedaka.toml` are accepted. A dangling link named `medaka.toml` ends the check in an `Err`. By resolution: a directory under the project in which `fileExists` finds `medaka.toml` is a finding, once, whatever the file is called on disk (on an ordinary filesystem the name form has already refused it). | `xcrypto/testkit/boundary_test.mdk`, "nestedManifestFindings: the root manifest and a near-miss name are clean, a medaka.toml at any depth below the root is a finding", "nestedManifestFindings: a manifest name in any letter case below the root is a finding, the root manifest and a lookalike name are not", and the two titles that begin "resolvedManifestFindings:"; `xcrypto/test/boundary_deps_test.mdk`, "matrix: a medaka.toml below a project's root", "matrix: a nested manifest in another letter case, in a hidden directory, or as a link or directory", "matrix: a dangling link named medaka.toml leaves the check unable to run" and "manifestProbes: a directory holding a medaka.toml, a link to one and a directory named medaka.toml are found, a directory without one, a file and an absent path are not" | Name form: `nestedManifestFindings` returning `[]`, a compare on the exact name, the fold without U+212A and both directory walks made to ignore an `Err` each went red a test of the sibling or of the matrix when the rows were written; not re-run on this tree. Resolution form, run on this tree on an ext4 casefold mount (see "The nested manifest rule"): the call of `resolvedManifestFindings` removed from `scanProject` leaves all five ignorable-code-point trees accepted with a different loaded set, and no test on an ordinary filesystem goes red, because the name form refuses every path the probe could find there; `manifestProbes` made to return `False` leaves the same five trees accepted and turns the `manifestProbes` test red. The exact-case root-only control is accepted with equal loaded sets. |
| The registered instances hold the rows above: `xcryptoBoundary` has no dependency, `x509Boundary` loads `xcrypto/lib` and `xcrypto/vartime`, `tlsBoundary` loads `xcrypto/lib` and `x509/lib` and spells no `xcrypto.vartime`. | `xcrypto/testkit/boundary_test.mdk`, "registered: one instance per project, with the fences and deps rows the rule names"; `x509/test/boundary_test.mdk`, "scratch: lib modules importing xcrypto.vartime.nat and xcrypto.lib.hkdf are clean" and "scratch: a lib module importing xcrypto's test kit, and one that prints, are each found, and nothing else"; `tls/test/boundary_test.mdk`, the four titles that begin "scratch:" | `("xcrypto", "vartime")` dropped from `x509Boundary`'s deps row: the registered test and both `x509` scratch tests go red. `("xcrypto", "vartime")` added to `tlsBoundary`'s row: the registered test goes red. Re-run on the final tree. The `tls` scratch tests were seen red when added, against a changed copy of the instance (`("x509", "lib")` or `("xcrypto", "lib")` removed from the copy's row, or `("xcrypto", "vartime")` added: tests of the file went red; the counts were not kept). |
| `x509/lib` and `tls/lib` hold exactly the modules their tests list, the checker scans that many and finds nothing, the dependencies' own checks included. A module added to the list's directory, and a listed one removed, each turn the assertion red. | `x509/test/boundary_test.mdk`, "real tree: x509/lib and x509/shell hold exactly the named modules, all scanned, no findings" and "module list: an unlisted module added to lib, and a listed one removed, each red the assertion"; `tls/test/boundary_test.mdk`, "real tree: tls/lib and tls/shell hold exactly the named modules, all scanned, no findings" and the same module-list title | the module-list control grades an added module and a removed one red, in both files. Seen red when added; not re-run on the final tree. `x509/lib/signature.mdk` imports only `xcrypto/lib` and `xcrypto/vartime`, which its row allows, and `tls/lib` imports only `xcrypto/lib`, which its row allows, so these real-tree tests do not exercise a refusal of a deps row; the matrix and the scratch tests do. |
| `checkTree`, `checkTreeIn` and `checkBoundary` return the project's own findings and its dependencies' as one report. The matrix grades every verdict through `checkTreeIn`, so a check that ignores a finding or invents one is seen. | `xcrypto/test/boundary_deps_test.mdk`, every title that begins "matrix:" | `checkTreeIn` returning the report with its findings emptied: only the test that holds only accepted cells and the dangling-link test pass. A finding added to every report: only the dangling-link test passes ( whose `Err` does not reach the report). Re-run on the final tree. |
| The shared scratch helpers (`manifestWith`, the module-list helpers `modulesUnder`, `holdsModules` and `scratchFiles`, `scratchInstance`, `scratchManifest`, `scratchClean`, `scratchFinds`, `moduleListControl`) do what the tests of `x509/` and `tls/` assume. | `xcrypto/testkit/scratch_test.mdk`, the tests whose titles begin "modulesUnder:", "holdsModules:", "scratchFiles:", "manifestWith:", "scratchInstance and scratchManifest:", "moduleListControl:", "scratchClean:" and "scratchFinds:" | the module-list helpers changed together (`.mdk` filter dropped, the expected list compared with itself, the project prefix dropped): the tests of the three helpers went red. Seen red when added; not re-run on the final tree. |
| `expectRows` fails on an empty table, passes passing rows, and names every failing row with its own message. | `xcrypto/testkit/wycheproof_test.mdk`, "expectRows passes rows that pass, and fails on a failing row or on none", "expectRows: three bad rows of five report all three labels and their messages, and no passing row's" and "expectRows: an empty table fails and says why" | `expectRows` reporting only the first failing row: the test of three bad rows goes red. Seen red when added; not re-run on the final tree. |
| `xcrypto/lib` and `xcrypto/vartime` hold exactly the `.mdk` modules the real-tree arm names (in `lib/`: `aead.mdk`, `aes.mdk`, `aes_gcm.mdk`, `chacha20.mdk`, `chacha20_poly1305.mdk`, `derive.mdk`, `field25519.mdk`, `ghash.mdk`, `hkdf.mdk`, `poly1305.mdk`, `prf.mdk`, `refusal.mdk`, `words.mdk` and `x25519.mdk`; in `vartime/`: `digest.mdk`, `ec.mdk`, `ecdsa.mdk`, `ecdsa_der.mdk`, `nat.mdk`, `rsa.mdk` and `sha512.mdk`), the checker scans that many and finds nothing in them. An impl of an interface the checker vets (`impl Display Fe`) is not a finding of this arm, since rule R2 vets `Display`; the must-refuse fixtures below hold that. | `xcrypto/test/boundary_test.mdk`, the arm named "real tree: xcrypto/lib and xcrypto/vartime hold exactly the named modules, all scanned, no findings" | `lib/x25519.mdk` dropped from the arm's list: the arm goes red (it prints the two lists). `lib/prf.mdk` dropped from it: the arm goes red (79 of 80 pass). The lines of `lib/aead.mdk`, `lib/aes.mdk`, `lib/aes_gcm.mdk` and `lib/ghash.mdk` were not dropped to see the arm red. A host row (`hostCall : Unit -> <IO> Unit`) added to `lib/hkdf.mdk`, to `lib/chacha20.mdk`, to `lib/poly1305.mdk`, to `lib/chacha20_poly1305.mdk` or to `lib/field25519.mdk`, or `shout : String -> <IO> Unit` added to `lib/x25519.mdk`: the arm goes red with findings that name the module and `IO`. A `vartime/` module the list does not name (B-M3, `vartime/ecdsa.mdk` dropped from the list): the arm goes red, `expected Ok ["vartime/digest.mdk", "vartime/ec.mdk", "vartime/ecdsa_der.mdk", "vartime/nat.mdk", "vartime/rsa.mdk", "vartime/sha512.mdk"] but got Ok [..., "vartime/ecdsa.mdk", ...]`, and the closure test below goes red too (`expected Ok 6 but got Ok 7`). A host row `stamp : Unit -> <Clock> Float` added to `vartime/digest.mdk`, `vartime/nat.mdk`, `vartime/rsa.mdk`, `vartime/ec.mdk`, `vartime/ecdsa_der.mdk` or `vartime/ecdsa.mdk` (B-M4): the arm goes red naming `Clock` and the binding (`vartime/ec.mdk: names Clock in stamp : Unit -> <Clock> Float`). |
| Every `vartime/` module loads no file under `lib/` but `lib/refusal.mdk`, read from the files `medaka check --json` lists for the module, and the test read one view per listed module. The test's control is a scratch project in which `vartime/ok` loads `lib/refusal.mdk` alone, `vartime/leak` imports `lib.other` and `vartime/via` reaches `lib/other.mdk` only through `vartime.leak`: exactly the last two are named. | `xcrypto/test/boundary_test.mdk`, the tests "real tree: every vartime module loads no lib file but lib/refusal.mdk" and "closure control: a lib file other than refusal is named, directly and through another vartime module" | `import lib.x25519.{publicKey}` added to `vartime/digest.mdk` (B-M1): the real-tree test goes red (`vartime/digest.mdk` loads `lib/words.mdk`, `lib/field25519.mdk` and `lib/x25519.mdk`), and the arm above stays green, since the checker allows `vartime/` to load `lib/`. The same import in `vartime/nat.mdk`, `vartime/rsa.mdk`, `vartime/ec.mdk`, `vartime/ecdsa_der.mdk` and `vartime/ecdsa.mdk`: the same test goes red (with the import in `vartime/ecdsa_der.mdk`, it names `vartime/ecdsa_der.mdk` and `vartime/ecdsa.mdk`, which imports it, each loading `lib/words.mdk`, `lib/field25519.mdk` and `lib/x25519.mdk`). |
| The no-impl check reads every pure directory: an `impl` of any interface for a secret type of `lib/`, or for an alias of one, written in a `vartime/` module is a finding, though the compiler accepts it (`medaka check` of such a module exits 0). `implFreeIn` takes the list of directories, `mustRefuse` passes `lib/` and `vartime/` derived from `xcryptoBoundary`'s `pureDirs`, and a directory that does not exist is a finding. | `xcrypto/testkit/scratch_test.mdk`, the tests "implFreeIn: an impl of the type in a second pure directory", "implFreeIn: an impl for an alias of the type in a second pure directory", "implFreeIn: a second pure directory without an impl of the type is clean", "implFreeIn: a second pure directory that does not exist" and "mustRefuseIn: an impl in a second pure directory refuses a lib that is otherwise sound"; and `xcrypto/test/x25519_vectors_test.mdk`, "must-refuse" | `libParses` reading only the directory that ends `/lib`: four tests of `scratch_test.mdk` go red (16 of 20 pass): the impl and the alias impl in a second directory, the directory that does not exist, and "mustRefuseIn: an impl in a second pure directory ...". A new `vartime/` module holding `impl Debug PrivateKey` (B-M2): "must-refuse" of `x25519_vectors_test.mdk` goes red, `member 1 of 4: expected [] but got ["vartime/impl_probe: \`impl Debug\` of \`PrivateKey\`"]`. |
| `lib/hkdf.mdk` agrees with the Wycheproof HKDF suite: all 86 cases are graded, 83 `valid` ones equal their `okm` and the 3 `invalid` ones, each flagged `SizeTooLarge` with `size` 8161, are refused with `OutOfRange "hkdf output length" 0 8160 8161`, so a refusal for another reason is a finding. The counts 86, 83, 3 and 3 are asserted, so a suite that loads empty cannot pass. Native only (see "Running the tests"). | `xcrypto/test/hkdf_vectors_test.mdk`, the test "every case of hkdf_sha256_test.json" | Expand's block counter starting at 0 (M-H1): that test goes red. `maxLength` raised to 8161 (M-H2): that test and "expand refuses" go red. The size refusal built as `TooShort "hkdf output length" 0 size`: that test and "expand refuses" go red. |
| `expand` refuses a size below 0 or above 8160 with `OutOfRange "hkdf output length" 0 8160 size`, and gives 0 and 8160 bytes for 0 and 8160. `prkFromBytes` refuses fewer than 32 bytes with `TooShort "hkdf prk" 32 n` and accepts 32 and 100. | `xcrypto/test/hkdf_vectors_test.mdk`, the tests "expand refuses a size outside 0 to 8160 and keeps both ends" and "prkFromBytes refuses fewer than 32 bytes and accepts 32 and 100" | `maxLength = 8161`: the first goes red. `hashWidth = 0`: the second goes red. The `OutOfRange` built as `TooShort`: the first goes red. |
| `Prk` has no `Eq`, `Debug`, `Display` or `Hashable`: `==`, `debug`, interpolation and `hash` of one fail `medaka check` with the missing impl named, in a scratch project that holds copies of `lib/hkdf.mdk`, `lib/words.mdk` and `lib/refusal.mdk` and that checks clean for an honest use. The same four uses check clean once the copy is given the four impls, so the fixture can go red. The fixture is `mustRefuse` of `xcrypto/testkit/scratch.mdk`, the one construction the vector tests share, and it also holds that the compiler's parse of every module under `lib/` and `vartime/` shows no `impl` of any interface, and no `deriving`, for `Prk` or an alias of it. | `xcrypto/test/hkdf_vectors_test.mdk`, the test "must-refuse" | `impl Semigroup Prk` added to the real `lib/hkdf.mdk` (an interface none of the interface lists names): that test goes red, `member 1 of 4: expected [] but got ["hkdf: `impl Semigroup` of `Prk`"]`. (`deriving Eq` does not compile, since `HmacSha256Key` has no `Eq`, so no control by `deriving` is made.) |
| `lib/chacha20.mdk` agrees with the Wycheproof ChaCha20-Poly1305 suite: all 325 cases load, and for every one of the 256 valid cases (each with a 96-bit nonce) `encrypt key nonce 1 msg` equals `ct`. The 69 invalid cases are counted, not graded. The counts 325, 256 and 69 are asserted, so a suite that loads empty cannot pass. Native only. | `xcrypto/test/chacha20_vectors_test.mdk`, the test "every valid case of chacha20_poly1305_test.json" | one double round dropped (M-C1, `go 9`): that test goes red. One rotation amount of the quarter round changed, 16 to 12 (M-C2): that test goes red. The byte order of `storeLE` reversed, or of `loadLE`, in `lib/words.mdk`: that test goes red. |
| The 256 valid cases cross the test by `msg` length (0: 2, 1 to 63: 111, exactly 64: 29, over 64: 114) and by flag (`Pseudorandom` 120, `Ktv` 1, `EdgeCaseCiphertext` 24), so no class is graded over zero cases. | `xcrypto/test/chacha20_vectors_test.mdk`, the test "the valid cases cross by message length class and by flag" | the cases counted over every case, not the valid ones: that test goes red (31, 151, 29, 114 for 2, 111, 29, 114). |
| `keyFromBytes` accepts exactly 32 bytes and `nonceFromBytes` exactly 12 (31, 33, 0 and 11, 13, 8 are `WrongLength "chacha20 key" 32 n` and `WrongLength "chacha20 nonce" 12 n`). `encrypt` accepts a message that ends at block 4294967295 and gives `CounterExhausted` for one that needs a block past it. `encrypt` of zeros is the keystream of consecutive blocks, cut to the message length. | `xcrypto/test/chacha20_vectors_test.mdk`, the tests "a key of 32 bytes and a nonce of 12 are the only ones accepted", "encrypt refuses a message that runs past block 4294967295" and "encrypt of zeros is the keystream of consecutive blocks, cut to the message" | `keyLength` 31: the key test goes red (and the rest of the file with it). `exactLength` comparing with `wanted + 1`: the key test, the vectors test and "encrypt refuses" go red. The counter bound raised by one: "encrypt refuses" goes red. The block counter's step dropped (`block key nonce counter` for every block): "encrypt of zeros" and the vectors test go red. |
| `Key` and `Nonce` have no `Eq`, `Debug`, `Display` or `Hashable`: `==`, `debug`, interpolation and `hash` of either fail `medaka check` with the missing impl named, in a scratch project that holds copies of `lib/chacha20.mdk`, `lib/words.mdk` and `lib/refusal.mdk` and that checks clean for an honest use. The same uses check clean once the copy is given the impls. No module under `lib/` or `vartime/` has an `impl` of any interface, or a `deriving`, for `Key` or `Nonce` or an alias of either. | `xcrypto/test/chacha20_vectors_test.mdk`, the test "must-refuse" | `impl Semigroup Key` added to the real `lib/chacha20.mdk`: that test goes red, `member 1 of 4: expected [] but got ["chacha20: `impl Semigroup` of `Key`"]`. |
| `lib/derive.mdk` agrees with the primitives it is made of: `expandPrk`, `expandTrafficKey` (of each `Aead`, at 32 and at 16 bytes), `expandIv` and `expandMacKey` equal `expand` at their size over an `info` of 0, 13, 49 and 55 bytes (by `prkMatches`, `ivMatches`, `seal` under the derived key, and `mac` under the derived key); `recordNonce` equals, through `seal`, a nonce xored by hand at sequence numbers 0, 1, 255, 2^32 and 2^62 - 1 and refuses -1; `explicitNonce` equals, through `seal`, a nonce xored by hand over explicit bytes of patterns, zeros and ones, is the salt then the explicit bytes for a salt held as the key block holds it, and refuses explicit bytes of 0 to 7 and of 9 to 12 and accepts 8; `extractShared` equals `hmacSha256` of the salt and the secret's bytes, and `agree` refuses a zero shared secret. This is agreement with graded primitives, not an independent oracle; RFC 8448 is the oracle, in `tls/README.md`. | `xcrypto/test/derive_test.mdk`, the tests "each expander agrees with expand at its size", "recordNonce agrees through seal with a nonce xored by hand", "recordNonce refuses sequence number -1 and accepts 0", "explicitNonce agrees through seal with a nonce xored by hand", "for a salt held as the key block holds it, explicitNonce is the salt then the explicit bytes", "explicitNonce refuses explicit bytes of 0 to 7 and of 9 to 12 and accepts 8" and "extractShared is hmacSha256 of the salt and sharedSecret, and agree refuses a zero shared secret" | `explicitByte` applied to the first 8 bytes of the nonce instead of the last 8 (the salt and the explicit bytes swapped): "explicitNonce agrees through seal with a nonce xored by hand" and "for a salt held as the key block holds it, explicitNonce is the salt then the explicit bytes" go red. The expanders and `recordNonce` have none beyond the agreement. |
| The verdicts: `macVerify` accepts the right tag and refuses each tag byte changed, every tag length but 32 and a changed message; `prkMatches` and `ivMatches` accept their bytes and refuse a byte changed and a length off by one; `equalBit` is 1 for equal bytes and for two empty ones and 0 for a byte changed and for each length off by one. | `xcrypto/test/derive_test.mdk`, the tests "macVerify takes the right tag and refuses each byte changed", "prkMatches and ivMatches take their bytes and refuse each byte changed and a length off by one" and "equalBit is 1 for equal bytes and both empty" | an `equalBit` that stops at the first differing byte: red in the `Derive` row's mutant below, not in these tests. |
| `Iv` and `MacKey` have no `Eq`, `Debug`, `Display` or `Hashable`: `==`, `debug`, interpolation and `hash` of either fail `medaka check` with the missing impl named, in a scratch project that holds copies of the real modules and that checks clean for an honest use; the same uses check clean once the copy is given the impls. No module under `lib/` or `vartime/` has an `impl` or a `deriving` for either type or an alias of either. | `xcrypto/test/derive_test.mdk`, the test "must-refuse: ==, debug, interpolation and hash of an Iv and a MacKey fail medaka check" | the fixture's own honest-use and given-the-impls arms. |
| Constant time, `Derive`: the four expanders (`expandTrafficKey` of each `Aead`, into `lib.aead.seal`), `recordNonce`, `explicitNonce`, `mac`, `macCheck`, `prkCheck`, `ivCheck` and `extractWith` (and `shared` of each group into `extractShared`) over a tainted `Prk`, salt and private key share and the `Iv`, the `TrafficKey` of each `Aead` and the `MacKey` derived from them, for the `info` lengths, sequence numbers, explicit parts and message lengths of "Derivations", have no finding at `-O0` or `-O2`; every `taint` line is non-zero; `gc 0`; the declassified outputs equal the library's. The probe calls no wrapper. The `Derive` test. | `xcrypto/test/constant_time_derive_test.mdk`, the test "Derive: the expanders, recordNonce, mac, the verdicts and extractWith over tainted secrets are clean at O0 and O2" | secret branch (`if` on the nonce byte in the xor behind `recordNonce` and `explicitNonce`): red at `-O0` (its `-O2` outcome is not asserted by a test). Secret-indexed read (two-element array at a secret bit): red at both levels. Secret-compare guard (`panic` on a secret nonce byte equal to a constant): red at both levels, whether or not an input meets it. Early exit (`equalBit` stopping at the first differing byte): red at both levels. Each is a "Derive mutant" test and passes only when its audit is red. |
| `lib/prf.mdk` derives what two independent PRFs derive: the master secret of the fixed inputs (label `extended master secret`), the 88 bytes of key block of ChaCha20-Poly1305 (two write keys, then two fixed IVs) and the 40 bytes of AES-128-GCM (two write keys of 16 bytes, then two salts of 4, each held as an `Iv` of the salt and 8 zero bytes), and the client's and the server's verify data are the bytes Python `hmac` P_SHA256 and `openssl kdf ... TLS1-PRF` give, the client's is not the server's, and the 100-byte IETF vector is the output of a reference PRF written in the test, which `lib/prf.mdk` equals for secrets of 0, 16, 32, 64, 65 and 100 bytes and session hashes of 0, 1, 32, 64 and 65 bytes, and for verify data over hashes of 0, 1, 32, 48 and 100 bytes. This is agreement with those two oracles; RFC 5246, RFC 5288 and RFC 7905 are not on the machine, so their clauses are from memory. | `xcrypto/test/prf_test.mdk`, the tests "the reference PRF of this file gives the IETF list's 100-byte vector", "the master secret of the fixed inputs is the bytes both oracles give", "the key block of the fixed inputs is the 88 bytes both oracles give", "the key block of the fixed inputs is the 40 bytes P_SHA256 gives for AES-128-GCM", "the verify data of the fixed inputs is the 12 bytes both oracles give", "the client's verify data is not the server's: each label is its own", "the master secret is the reference PRF's for secrets of 0 to 100 bytes and hashes of 0 to 65" and "the verify data is the reference PRF's for hashes of 0, 1, 32, 48 and 100 bytes" | the label `"key expansion"` written `"key expansions"`: the two key-block tests go red, the 88-byte one (`4 of 5 rows failed: client write key: expected Ok (Bytes "09d32f97...") but got Ok (Bytes "4bb2b212...")`) and the 40-byte one (`4 of 7 rows failed`). The seed given as client random then server random: the same test as before the 40-byte row was added, not seen again. The server salt cut at the client salt's offset (`serverWriteIv = fixedIv (2 * keySize + saltSize)` made `fixedIv (2 * keySize)`): "the key block of the fixed inputs is the 88 bytes both oracles give" and "the key block of the fixed inputs is the 40 bytes P_SHA256 gives for AES-128-GCM" go red. |
| `masterSecret` is the master secret of the X25519 shared secret of its two keys, and `agree` refuses an all-zero shared secret with `ZeroSharedSecret`. | `xcrypto/test/prf_test.mdk`, the test "masterSecret is the master secret of the X25519 shared secret, and agree refuses an all-zero one" | the zero refusal removed (`zeroCheck shared == 2`): that test went red (`member 2 of 2: expected Err ZeroSharedSecret but got Ok ()`) on a version of `masterSecret` that made the refusal; the refusal is `agree`'s, and its control is `agree` made `if True`, in the `key_share` row below. |
| `serverFinishedMatches` and `masterMatches` accept their bytes and refuse each byte changed, a tag of 11 and one of 13 bytes, and every other length. | `xcrypto/test/prf_test.mdk`, the test "masterMatches and serverFinishedMatches take their bytes and refuse each byte changed and every other length" | the finished verdict made constant 1: that test goes red (`tag: each byte changed: expected [] but got [0..11]`, and the label test, `expected False but got True`; 8 of 10 pass). The mutation is in `serverFinishedMatches`; `masterMatches` is held by the same rows and not mutated. |
| `MasterSecret` and `KeyBlock` have no `Eq`, `Debug`, `Display` or `Hashable`: `==`, `debug`, interpolation and `hash` of either fail `medaka check`, in a scratch project that holds the real modules and checks clean for an honest use. | `xcrypto/test/prf_test.mdk`, the test "must-refuse: ==, debug, interpolation and hash of a MasterSecret and a KeyBlock fail medaka check" | none: no `impl` was added to the real `lib/prf.mdk` to see that test red. |
| Constant time, `Prf`: `masterOfShared`, `keyBlock` (of each `Aead`, with `lib.aead.seal` under its write keys), `clientVerifyData`, `serverFinishedCheck` and `masterCheck` over a tainted shared secret and the master secret and key block it makes, for the hash lengths of "The TLS 1.2 PRF", have no finding at `-O0` or `-O2`; every `taint` line is non-zero; `gc 0`; the declassified outputs equal the library's. The probe calls no wrapper; `masterSecret` runs over the secret `shared` makes of a tainted X25519 key share. | `xcrypto/test/constant_time_prf_test.mdk`, the test "Prf: the master secret, the key block, the verify data and the verdicts over a tainted shared secret are clean at O0 and O2" | an `if` on a secret PRF byte in the verify data: red at `-O0` (`Conditional jump or move depends on uninitialised value(s) in audited lib.prf.verifyData`), clean at `-O2`. A Finished comparison that stops at the first differing byte: red at `-O0` (`... in audited lib.prf.sameFrom`) and at `-O2` (`... lib.prf.serverFinishedCheck`). Each is a "Prf mutant" test, "Prf mutant: an if on a secret byte of a PRF output in verifyData is red at O0" and "Prf mutant: a Finished comparison that stops at the first differing byte is red at O0 and O2". A label of the probe's lines written `gcn` for `gcm`: the `Prf` test goes red (`member 4 of 10: expected Ok ["out master.0 0", ...`), so the probe's lines and the test's are held to each other. |
| Constant time, HKDF: `extract` and `expand` over a tainted salt (16, 64 and 65 bytes), tainted input keying material and a tainted PRK, for outputs of 20, 32, 42 and 96 bytes, and over the rows that hash a message tail of 56 to 63 bytes (an `ikm` of 56 and 63, an `info` of 55 and 62 for block 1 and of 23 and 30 for blocks 2 and after, a salt and a PRK of 120 and 127), have no finding at `-O0` or `-O2`, every `taint` line is non-zero, and the declassified outputs equal the library's. This answers design § 8 measurement 1 for `crypto.hmac` and `crypto.sha256`, for those inputs. The outer hash is not in the class (a tail of 32). The `HKDF` test. | `xcrypto/test/constant_time_test.mdk`, the test "HKDF: extract and expand ..." | a secret `if` on the first IKM byte in `extract`: red at `-O0` (three findings in `lib.hkdf.extract`), green at `-O2` (clang makes the branch a `cmov`). A `panic` guard on a secret bit of that byte: red at `-O0` and at `-O2` (three findings each). The probe's `info` of 55 bytes written as 54: that test goes red (the `info55` `out` line differs from the library's, so a drifted probe does not match). |
| The HKDF probe's rows reach SHA-256's two-block padding class by the lengths above: the tail, mod 64, of each message the rows hash under a key's pad block (the `ikm`; `info` and the counter byte; `T(i-1)`, `info` and the counter byte; the long salt or PRK itself) is 56 to 63. This is arithmetic on the lengths, not an observation of SHA-256's `padLength`. | `xcrypto/test/constant_time_test.mdk`, the test "HKDF: the ten added rows hash a tail of 56 to 63 bytes" | `infoLow` of 55 written as 54: that test goes red (`[55]` for `[]`). |
| Constant time, words: `loadLE` and `storeLE` over 16 tainted bytes, loaded as four words, increased and stored in three shapes, have no finding at `-O0` or `-O2`, every one of the six `taint` lines is non-zero, and the declassified outputs equal the library's. The `Words` test. | `xcrypto/test/constant_time_test.mdk`, the test "Words: loadLE and storeLE ..." | a secret `if` on the fourth byte of a word in `loadLE`: red at `-O0` (four findings in `lib.words.loadLE`) and at `-O2` (four findings), so clang did not turn that branch into a `cmov`. A `panic` guard on that byte (`== 1`, a value the probe's bytes do not hold): red at `-O0` and at `-O2`, four findings each. The probe's input pattern changed (19 to 20): that test goes red. |
| Constant time, ChaCha20: `block` and `encrypt` over a tainted key and tainted messages of 0, 1, 63, 64, 65 and 130 bytes have no finding at `-O0` or `-O2`, the 12 `taint` lines are non-zero, and the declassified outputs equal the library's. The `ChaCha20` test. | `xcrypto/test/constant_time_test.mdk`, the test "ChaCha20: block and encrypt ..." | a secret `if` on a state word in `quarter` (`if U32.toInt q.b > 100`): red at `-O0` (8 findings in `lib.chacha20.quarter`) and at `-O2` (16). A `panic` guard on a state word (`== 123456789`): red at `-O0` (8 findings) and at `-O2` (16). The same `if` and `panic` mutants in `lib/words.mdk` are red under this row too, at both levels. |
| `lib/poly1305.mdk` agrees with the Wycheproof ChaCha20-Poly1305 suite: all 325 cases load, and for every one of the 256 valid cases (each with a 96-bit nonce) `mac` over the RFC 8439 § 2.8 input, under the first 32 bytes of block 0 of `lib/chacha20.mdk`, equals `tag`. The 69 invalid cases are counted, not graded. The counts 325, 256 and 69 are asserted, so a suite that loads empty cannot pass. Native only. | `xcrypto/test/poly1305_vectors_test.mdk`, the test "every valid case of chacha20_poly1305_test.json" | the final reduction always subtracting `p` (M-P1): that test goes red. The clamp of `r` widened to the limb mask `0x3ffffff` in every limb (M-P3): that test goes red. A limb mask widened to 27 bits, or one carry of the chain dropped: that test and the reduction test go red. The final reduction never subtracting (M-P2) leaves it green: see the next row. |
| The 256 valid cases cross the test by `ct` length (0: 2, 1 to 15: 30, exactly 16: 32, over 16: 192; positive multiples of 16: 167) and by flag (`EdgeCasePoly1305` 84, `EdgeCasePolyKey` 20, `Ktv` 1), so no class is graded over zero cases. The 69 invalid cases are counted. | `xcrypto/test/poly1305_vectors_test.mdk`, the tests "the valid cases cross by ciphertext length class and by flag" and "the invalid cases are counted" | the cases counted over every case, not the valid ones: the crossing test goes red (31, 30, 52, 212, 187 for 2, 30, 32, 192, 167). |
| The final reduction subtracts `p` exactly when the accumulator is at least `p`: one block under the key whose `r` is 2 and whose pad is zero gives the tags 3, 1 and `2^128 - 6` for `m` of `2^128 - 1`, `2^128 - 2` and `2^128 - 3`. The Wycheproof suite does not hold this. | `xcrypto/test/poly1305_vectors_test.mdk`, the test "the final reduction subtracts p exactly when the accumulator is at least p" | the reduction never subtracting (M-P2): that test and the constructed-inputs test go red, and the 256 vectors stay green. Always subtracting (M-P1): that test goes red with the vectors, the empty-message test and the constructed-inputs test. A carry dropped, or a limb mask widened: it goes red with the vectors. |
| A Poly1305 written over `testkit.refnum` (base-1024 digits, schoolbook product, `2^130 = 5 (mod p)` through `reduceMersenne`, the clamp on bytes; no shared limb width, carry chain or mask) gives the suite's `tag` for all 256 valid cases, so it is a reference and not a second copy of the library's guess. | `xcrypto/test/poly1305_vectors_test.mdk`, the test "the reference tag is the suite's tag for every valid case" | the fold constant of `testkit.refnum`'s `reduceDigits` written `c + 1`: that test and the constructed-inputs test go red (7 of 9 pass). |
| Twelve constructed keys and blocks, each with a chosen target tag and no typed byte, give `mac` equal to the reference and to the target. Eight reach the final carry into limb 1 (`b1 = low a1 + high b0`) and four put the final subtraction on limbs other than the suite's. Whether a given triple reaches the carry is not asserted: the mutation is the evidence. | `xcrypto/test/poly1305_vectors_test.mdk`, the test "constructed inputs reach freeze's b0 carry and the final subtraction on other limbs" | the `b0` carry dropped (`b1 = low a1`): that test goes red on member 1 alone, the 256 vectors stay green. The reduction never subtracting (M-P2): that test goes red on member 9 as well as the subtraction test. |
| The carry chain that adds the pad to the accumulator (`carryWords`) carries between words: dropping it makes `mac` wrong for the suite. | `xcrypto/test/poly1305_vectors_test.mdk`, the test "every valid case of chacha20_poly1305_test.json" | the carry out of each word replaced by 0: that test goes red. |
| `oneTimeKeyFromBytes` accepts exactly 32 bytes (31, 33 and 0 are `WrongLength "poly1305 one-time key" 32 n`), the tag has 16 bytes, and the tag of the empty message is the key's last 16 bytes (the pad, since the accumulator stays zero). | `xcrypto/test/poly1305_vectors_test.mdk`, the tests "a one-time key of 32 bytes is the only one accepted and the tag has 16" and "the tag of the empty message is the second half of the key" | M-P1 reds the empty-message test (`7e80...` for `7980...`). |
| `OneTimeKey` has no `Eq`, `Debug`, `Display` or `Hashable`: `==`, `debug`, interpolation and `hash` of one fail `medaka check` with the missing impl named, in a scratch project that holds copies of `lib/poly1305.mdk`, `lib/words.mdk` and `lib/refusal.mdk` and that checks clean for an honest use. The same uses check clean once the copy is given the impls. No module under `lib/` or `vartime/` has an `impl` of any interface, or a `deriving`, for `OneTimeKey` or an alias of it. | `xcrypto/test/poly1305_vectors_test.mdk`, the test "must-refuse" | `impl Semigroup OneTimeKey` added to the real `lib/poly1305.mdk`: that test goes red, `member 1 of 4: expected [] but got ["poly1305: `impl Semigroup` of `OneTimeKey`"]`. |
| Constant time, Poly1305: `mac` over a tainted one-time key and tainted messages of 0, 1, 15, 16, 17 and 64 bytes has no finding at `-O0` or `-O2`, the 12 `taint` lines are non-zero, and the declassified tags equal the library's. The `Poly1305` test. | `xcrypto/test/constant_time_test.mdk`, the test "Poly1305: mac ..." | a secret `if` on the first limb of a message block in `step` (`if U64.toIntTruncating m.l0 > 100`): red at `-O0` (findings in `lib.poly1305.step`). A `panic` guard on that limb (`== 44390821`): red at `-O0` (4 findings in `lib.poly1305.step`) and at `-O2` (4 findings). |
| `lib/chacha20_poly1305.mdk` agrees with the Wycheproof ChaCha20-Poly1305 suite: all 325 cases load and are graded. The 256 valid cases `seal` to `ct ++ tag` and `open` it back to `msg`; the 9 `InvalidNonceSize` cases are refused by `aeadNonceFromBytes`; the other 60 invalid cases, all `ModifiedTag`, are refused by `open`. The counts 256, 9, 60 and 325, and the flag counts of the section above, are asserted, so a suite that loads empty cannot pass. Native only. | `xcrypto/test/aead_vectors_test.mdk`, the tests "every case of chacha20_poly1305_test.json" and "the cases cross by result and by flag" | M-A1, the length block of § 2.8 omitted: the first goes red (`tcId 1: seal differs from ct ++ tag`). M-A2, the padding after `aad` omitted: the first goes red. M-A3, `tagCheck` over the first 15 tag bytes only: the first goes red (`tcId 159: an invalid case opened to plaintext`), and the byte-change test too. M-A4, `open` returning the plaintext without the tag check: the first goes red (`tcId 146: an invalid case opened to plaintext`), with the byte-change test and the short-input test. |
| `aeadKeyFromBytes` accepts exactly 32 bytes and `aeadNonceFromBytes` exactly 12 (every other length from 0 to 200 is refused with the inner constructor's `WrongLength`: `"chacha20 key"` and `"chacha20 nonce"`). A sealed input of 0 to 16 bytes under a wrong tag gives `None` from `open` and 0 from `tagCheck`. Opening is `None` after any one byte of the 87-byte sealed input, the `aad`, the key or the nonce is changed, or the last byte is removed, and `seal` then `open` is the identity over twelve length classes. | `xcrypto/test/aead_vectors_test.mdk`, the tests "a key of 32 bytes and a nonce of 12 are the only ones accepted", "a sealed input of 0 to 16 bytes under a wrong tag is refused, and tagCheck gives 0", "open returns None when any byte of the sealed input, the aad, the key or the nonce changes" and "seal then open gives the plaintext back for every length class" | M-A3 (`tagCheck` over the first 15 tag bytes only) reds the byte-change test (byte 86, the last tag byte, opens). M-A4 reds the short-input test (`Some (Bytes "")` for `None`). |
| `AeadKey` and `AeadNonce` have no `Eq`, `Debug`, `Display` or `Hashable`: `==`, `debug`, interpolation and `hash` of either fail `medaka check` with the missing impl named, in a scratch project that holds copies of `lib/chacha20_poly1305.mdk`, `lib/chacha20.mdk`, `lib/poly1305.mdk`, `lib/words.mdk` and `lib/refusal.mdk` and that checks clean for an honest use. The same uses check clean once the copy is given the impls. No module under `lib/` or `vartime/` has an `impl` of any interface, or a `deriving`, for `AeadKey` or `AeadNonce` or an alias of either. | `xcrypto/test/aead_vectors_test.mdk`, the test "must-refuse" | `impl Semigroup AeadKey` added to the real `lib/chacha20_poly1305.mdk`: that test goes red, `member 1 of 4: expected [] but got ["chacha20_poly1305: `impl Semigroup` of `AeadKey`"]`. |
| Constant time, AEAD: `seal` over a tainted key and a tainted plaintext, and `tagCheck` over a tainted key, for plaintexts of 0, 1, 63, 64, 65 and 130 bytes and `aad` of 0, 1, 16 and 17 bytes, have no finding at `-O0` or `-O2`; the 96 `taint` lines are non-zero; and the 72 declassified `out` lines equal the library's, the verdict bits being 1 for the sealed input and 0 for the one with its last byte changed. The `AEAD` test. | `xcrypto/test/constant_time_test.mdk`, the test "AEAD: seal over a tainted key and plaintext and tagCheck over a tainted key ..." | a secret `if` in the tag check (`if U32.toInt acc > 255 then 0 else ...` in the reduction of the tag difference to a bit): red at `-O0` (2 findings in `lib.chacha20_poly1305.tagCheck`), none at `-O2`. A `panic` guard on that value (`== 77`): red at `-O0` (2 findings) and at `-O2` (2 findings). An early-exit compare (a top-level recursive function that returns at the first differing byte): red at `-O0` (2 `Conditional jump` findings in `lib.chacha20_poly1305.compareFrom`, and 48 liveness findings, the verdict bits having lost their taint) and at `-O2` (50 findings). The same early-exit compare in a `let`-bound local function `go` that returns the differing byte, so that the verdict keeps its taint: red at `-O0` by the walk alone, 2 `O0:` findings in `lib.chacha20_poly1305.differences` and no liveness finding (the first frame is a lambda of the audited module). The `-O0` case of a lifted `$lb` loop is held by C12 and the two mutants of the real modules, not by this row. |
| `lib/aes.mdk` encrypts as FIPS 197 says: `encryptBlock` gives the ciphertexts of Appendix C.1 and Appendix B (from memory; equal to `cryptography`'s), agrees with the table-driven reference of `testkit/aes_reference.mdk` over a grid of keys and blocks, and `ctr32` agrees with it at 0, 1, 15, 16, 17, 63, 64, 65 and 1000 bytes and runs to the last 32-bit counter and refuses one byte past it (`CounterExhausted`); a key, a block and a counter block of 16 bytes are the only ones accepted; and a few Python ECB and CTR values agree, which is OpenSSL's AES and so not an independent oracle. The reference itself gives the FIPS 197 ciphertexts and a computed S-box that is a permutation with {63} at 0 and {ED} at {53}. | `xcrypto/test/aes_test.mdk`, the tests "encryptBlock gives the ciphertexts of FIPS 197 Appendix C.1 and Appendix B", "encryptBlock agrees with the table-driven reference over a grid of keys and blocks", "ctr32 agrees with the reference at 0, 1, 15, 16, 17, 63, 64, 65 and 1000 bytes", "ctr32 runs to the last 32-bit counter and refuses one byte past it", "a key, a block and a counter block of 16 bytes are the only ones accepted" and "encryptBlock and ctr32 give the values of Python's cryptography"; `xcrypto/testkit/aes_reference_test.mdk`, "tableEncrypt gives the ciphertexts of FIPS 197 Appendix C.1 and Appendix B" and "sbox is a permutation of the bytes" | the counter-room check one block too wide (`first + blocks > counterRoom` made `> counterRoom + 1`): "ctr32 runs to the last 32-bit counter and refuses one byte past it" goes red (`3 of 6 rows failed: counter 4294967295, one byte past the room: expected Err (CounterExhausted 4294967295 2) but got Ok (Bytes "767d...")`), the three in-room rows passing. The key constructor taking the first 16 bytes of any input (`exactLength` of `B.take keyLength secret`): "a key, a block and a counter block of 16 bytes are the only ones accepted" goes red (`member 4 of 6: expected [Err (WrongLength "aes-128 key" 16 0), ...`). A change to the cipher's arithmetic was not made to see the vectors rows red: a mutant that keeps every value (a table in place of the circuit) leaves them green, which is why the audit and the rule exist. |
| `lib/aes.mdk` and `lib/ghash.mdk` hold no table, by a parse-level rule: `tableFree` finds nothing in `lib/aes.mdk`, `lib/ghash.mdk` or `lib/aes_gcm.mdk`, whose parses are shown to declare the functions the rule is about, and finds exactly the table in each of the mutants of the tests named below: SubWord by a 256-entry literal table read at a key byte, by a computed table read with `e[i]` and with `index`, and GHASH by a 16-entry literal table read at a nibble of the data and by a computed 16-entry table. The rule is necessary and not sufficient: it does not see a read at a secret offset through a slice, and the audit rows below are the sufficient check for the inputs they run. | `xcrypto/test/aes_test.mdk`, the tests "the table-free rule finds nothing in lib/aes.mdk", "the table-free rule refuses SubWord by a 256-entry literal table read at a key byte", "the table-free rule refuses SubWord by a computed table read with e[i]" and "the table-free rule refuses SubWord by a computed table read with index"; `xcrypto/test/aes_gcm_test.mdk`, the tests "the table-free rule finds nothing in lib/ghash.mdk or lib/aes_gcm.mdk", "the table-free rule refuses GHASH by a 16-entry literal table read at a nibble of the data" and "the table-free rule refuses GHASH by a computed 16-entry table read at a nibble of the data" | the mutant tests pass only while the rule is red, with the exact findings asserted (`Ok ["sboxTable: a list or array literal of 256 elements", "subWordByTable: an index at a computed position"]`, `Ok ["nibbleProduct: an index at a computed position"]`). A table read at a key byte put into the real file (the value unchanged): the FIPS 197 row stays green, and "the table-free rule finds nothing in lib/aes.mdk" goes red (`member 2 of 2: expected Ok [] but got Ok ["subWord: an index at a computed position"]`) with the `AES` row (`O0: Use of uninitialised value of size 8 in audited lib.aes.subWord, stack core.arrayIndexAt < lib.aes.subWord < ...`). A value-neutral read at a secret offset through `B.sliceClamped` put into `subWord`: the `AES` row goes red at `-O0` (`Conditional jump or move depends on uninitialised value(s) in audited lib.aes.subWord, stack bytes.sliceClamped < lib.aes.subWord < ...`) and the rule stays green, the blind spot it states. |
| Constant time, `AES`: the key schedule, `encryptBlock` and `ctr32` over a tainted key and tainted block and messages of 0, 1, 16, 63, 64, 65 and 130 bytes have no finding at `-O0` or `-O2` (audited: `lib.aes`, `lib.words`, `u32`); every `taint` line is non-zero; `gc 0`; the declassified outputs equal the library's. The `AES` test. | `xcrypto/test/constant_time_aes_test.mdk`, the test "AES: the key schedule, encryptBlock and ctr32 over a tainted key and tainted data are clean at O0 and O2" | a secret `if` on a word of the S-box input (`let x0 = q.q7` made `if U64.toIntTruncating (nd q.q7 1) == 1 then q.q7 else xr q.q7 0`): red at `-O0` (`Conditional jump or move depends on uninitialised value(s) in audited lib.aes.sbox, stack lib.aes.sbox < lib.aes.subWord < lib.aes.nextWords < ...`). SubWord by a 256-entry table read at a key byte: red at `-O0` and `-O2`. The two are "AES mutant" tests, "AES mutant: SubWord by a 256-entry table read at a key byte is red at O0 and O2" and "AES mutant: an if on the first input word of the S-box is red at O0 in sbox", and pass only when their audit is red (the `if` at `-O0` alone, as `-O2` may make it a select). |
| `lib/ghash.mdk` and `lib/aes_gcm.mdk` agree with the GCM test cases 1 to 4 (from memory; equal to `cryptography`'s), with a bit-serial GHASH over hash keys and lengths, and with the table-driven composition over plaintexts of 0 to 65 and 1000 bytes and data of 0, 1, 13, 16 and 17; `open` returns the plaintext of every sealed input of that grid, and `None` for each one-byte change of the ciphertext, the tag, the data, the nonce and the key, for a sealed input of under 16 bytes and for a tag of 15 or 17 bytes; `tagCheck` is 1 for a sealed input and 0 for a changed one, a short one and a tag of 15 or 17 bytes; a key, a hash key and a nonce of 16, 16 and 12 bytes are the only ones accepted; and Python's AESGCM values agree, which is OpenSSL's AES-GCM and so not an independent oracle. | `xcrypto/test/aes_gcm_test.mdk`, the tests "seal and open give the ciphertexts and tags of GCM test cases 1 to 4", "ghash agrees with the bit-serial reference over hash keys and lengths", "seal agrees with the table-driven reference over plaintexts of 0 to 65 and 1000 bytes", "open returns the plaintext of every sealed input of the grid", "open gives None for every one-byte change of the ciphertext, tag, data, nonce and key", "open gives None for a sealed input of under 16 bytes", "tagCheck is 1 for a sealed input and 0 for a changed one", "a key, a hash key and a nonce of 16, 16 and 12 bytes are the only ones accepted" and "seal gives the values of Python's cryptography"; `xcrypto/testkit/aes_reference_test.mdk`, "tableGcmSeal gives the ciphertext and tag of GCM test cases 1 to 4" and "bitGhash of test case 2 is its tag xor E(K, J0), and of nothing is zero" | the multiplier's third hole mask `0x8888888888888888` made `0x4444444444444444`: "seal and open give the ciphertexts and tags of GCM test cases 1 to 4" goes red (`3 of 4 rows failed: plaintext of 16 bytes, data of 0: ... expected Ok "0388dace...ab6e47d4..." but got Ok "0388dace...54e436a6..."`, case 1, which holds no data and no plaintext, still passing) and "ghash agrees with the bit-serial reference" with it (`144 of 196 rows failed`). The two bit lengths of GHASH swapped: the test cases go red (3 of 4 rows) and the bit-serial row too (`126 of 196 rows failed`); 70 of its 196 rows still pass under that mutant, and which were not analysed. The tag mask taken from the counter 2 and not 1: the test cases go red (`4 of 4 rows failed`) and "seal agrees with the table-driven reference" (`335 of 335 rows failed`). The keystream started at counter 1 and not 2: the test cases (3 of 4) and the reference row (`330 of 335 rows failed`) go red, the rows of an empty plaintext passing. The tag comparison made always accept (`equalBit ...` made `1 + 0 * equalBit ...`): "open gives None for every one-byte change" goes red (`267 of 267 rows failed: 40 + 13: sealed byte 0: expected Ok None but got Ok (Some "050b1219...")`), while the round-trip rows pass, which is why the tamper rows exist. Not mutated: the refusal of a tag of 15 or 17 bytes, the accepted lengths of the key, the hash key and the nonce, and Python's values. |
| Constant time, `AES-GCM`: `seal` over a tainted key and plaintexts of 0, 1, 16, 65 and 130 bytes with data of 0, 1 and 17 bytes, `tagCheck` over a tainted key for a sealed input and for one with its last byte changed, and `ghash` over a tainted hash key and tainted data, have no finding at `-O0` or `-O2` (audited: `lib.aes_gcm`, `lib.ghash`, `lib.aes`, `lib.words`, `u32`); every `taint` line is non-zero; `gc 0`; the declassified outputs equal the library's. The probe never calls `open`. The `AES-GCM` test. | `xcrypto/test/constant_time_gcm_test.mdk`, the test "AES-GCM: seal, tagCheck and ghash over a tainted key and tainted data are clean at O0 and O2" | a secret `if` on a word of the GHASH accumulator (`let y1 = xr y.y1 a` made an `if` on a bit of `y.y1` with the same value in both arms): red at `-O0` (`Conditional jump or move depends on uninitialised value(s) in audited lib.ghash.step, stack lib.ghash.step < impl List.fold < lib.ghash.ghash < ...`). A tag comparison that stops at the first differing byte (`if expected == B.drop ... sealed then 1 else 0` for `equalBit`): red at `-O0` (`... in audited lib.aes_gcm.tagCheck, stack bytes.eqGo < lib.aes_gcm.tagCheck < aes_gcm_probe.runCase`), and at `-O2`. GHASH by a table of 16 products read at each nibble of the data, which is a correct GHASH, so that its declassified outputs equal the library's and the vectors cannot tell it apart: red at `-O0` and `-O2` in `lib.ghash`. Each is an "AES-GCM mutant" test and passes only when its audit is red; the `if` is graded at `-O0` alone. |
| `lib/aead.mdk` makes one record key over both AEADs: `keyLength` is 32 for ChaCha20-Poly1305 and 16 for AES-128-GCM; `trafficKeyFromBytes` makes a key of exactly that length for each and refuses every other with the cipher's own refusal; `aeadOf` names the AEAD a key was made for; `aeadNonceBytes` gives back the 12 bytes of a nonce; `seal` and `open` give each module's own sealed bytes and plaintext over plaintexts of 0 to 1000 bytes, `open` gives `None` for each one-byte change of a sealed input, for other data and for under 16 bytes, and a sealed input of one AEAD opens under no key of the other. `TrafficKey` has no `Eq`, `Debug`, `Display` or `Hashable`: `==`, `debug`, interpolation and `hash` of one fail `medaka check`. The type keeps a key of one AEAD from the other's cipher: handing a `TrafficKey` to `lib.chacha20_poly1305.seal` or `lib.aes_gcm.seal` is a type error (a scratch probe, not committed), and `lib.aead.seal` accepts it. | `xcrypto/test/aead_test.mdk`, the tests "keyLength is 32 for ChaCha20-Poly1305 and 16 for AES-128-GCM", "trafficKeyFromBytes makes a key of exactly keyLength bytes for each AEAD and no other length", "the refusal of a wrong length is the one of the cipher's own constructor", "aeadOf names the AEAD a key was made for", "aeadNonceBytes gives back the 12 bytes of the nonce", "seal and open give each module's own sealed bytes and plaintext", "open gives None for each one-byte change of a sealed input", "a sealed input of one AEAD opens under no key of the other" and "must-refuse: ==, debug, interpolation and hash of a TrafficKey fail medaka check" | `keyLength Aes128Gcm = 16` made `32`: the rows of `open`, the cross rows and the must-refuse row go red (a GCM key of 32 bytes: `aes-128 key holds 16 bytes, not 32`, a panic), and "trafficKeyFromBytes makes a key of exactly keyLength bytes" is the row that grades the length. `aeadOf (GcmKey128 _)` made `ChaCha20Poly1305`: "aeadOf names the AEAD a key was made for" goes red. The scratch probe, which calls the two ciphers' `seal` with a `TrafficKey`: `type mismatch: AeadKey vs TrafficKey` and `type mismatch: GcmKey vs TrafficKey`; the same file calling `lib.aead.seal` checks clean. Not mutated: `aeadNonceBytes`, and the agreement of `seal` and `open` with each cipher's own. |
| `zeroBytes` has one definition, `lib/aes.mdk`'s, which `lib/aes_gcm.mdk` and `lib/prf.mdk` import; `ivLength` has one, `lib/derive.mdk`'s, which `lib/prf.mdk` imports. | `xcrypto/test/aes_gcm_test.mdk` and `xcrypto/test/prf_test.mdk`, the tests above | `zeroBytes n` made `arrayMake n 1`: "seal and open give the ciphertexts and tags of GCM test cases 1 to 4" goes red (3 of 4 rows) and "the key block of the fixed inputs is the 40 bytes P_SHA256 gives for AES-128-GCM" goes red (2 of 7 rows: the client and the server write salt); test case 1 stays green, because an empty input makes GHASH 0 under any H. `ivLength` was not mutated. |
| `testkit.refnum`, the one test-only whole-number reference, agrees with `Int` arithmetic below 2^30 (`plus`, `times`, `timesSmall`, `minus`, `pow2`, and `reduceMersenne` of a product of two numbers below 2^30), reduces `2^255 - 19` and `2^130 - 5` to zero and `2^k` to `c`, gives `x^(p - 1) = 1` for a few public `x` under both primes, agrees with repeated `Int` multiplication for `power` and `powerNum`, gives `x * inverse x = 1` and `inverse 0 = 0`, and reads and writes little-endian bytes with the zero bytes kept, and big-endian bytes as the little-endian pair over the reversed bytes (`fromBytesBE`, `toBytesBE`); `p25519`, `modP25519`, `inverseP25519` and `decodeLE255` (bit 255 masked, no reduction) are the field of `2^255 - 19`. | `xcrypto/testkit/refnum_test.mdk` | the carry of `plusDigits` dropped: 8 of 12 tests go red. The fold constant of `reduceDigits` written `c + 1`: 6 of 12 go red. `decodeLE255` masking with 255 for 127: the `p25519` test goes red. `fromBytesLE` not reversing the bytes: the byte-order test and the `p25519` test go red. `fromBytesBE` or `toBytesBE` not reversing the bytes: the big-endian test goes red (11 of 12 pass), for either. |
| `lib/field25519.mdk` equals `testkit.refnum` modulo `p`: `toBytes` of each element is the reference's canonical encoding over every encoding class (values below `p`, the values `p + k` of `[p, 2^255)` for `k` from 0 to 18, and encodings with bit 255 set), over `add`, `sub` and `mul` of every ordered pair and `square`, `mulSmall` (by 0, 1, 121665 and 131071) and `invert` of each, for six public patterns and for ten extreme elements reached by chains of exports, `toBytes` is the identity below `p`, and `toBytes (add f f)` for `f = 2^255 - 1` is the encoding of 36. The lists are the test's own and each is asserted not empty; no count of them is asserted. | `xcrypto/test/field25519_test.mdk`, the tests "toBytes of fromBytes is the value modulo p for every encoding class", "toBytes of fromBytes is the identity below p", "zero and one encode as 0 and 1", "every operation equals the reference over public patterns", "every operation equals the reference over the extreme elements" and "toBytes reduces a value past 2^255" | F-M1 (the carry of limb 4 into limb 5 dropped in the multiply's chain): 7 of 11 tests go red (both grids, the past-2^255 test, both `invert` tests and both `cswap` tests). F-M2 (the fold constant 19 written 18 in one product row of `mul`): 4 of 11 (both grids and both `invert` tests). F-M3 (`toBytes` never subtracts `p`): 8 of 11, the encoding-class test among them. F-M4 (`sub` adds `p`'s limbs, not `2p`'s): two of 11 go red, the extremes test and the `cswap` mask test, which builds `0 - w`; the public-pattern grid stays green, since no public pattern reaches the underflow. F-M5 (the last squaring count 5 written 4): 3 of 11 (both grids and `invert x * x`). |
| `invert x * x` is one for each of the six patterns, `2^255 - 1`, 1 and `p - 1`; `invert` of each of four encodings of zero (0, `p`, `2^255`, `2^255 + p`) is zero; and `cswap` under mask 0 keeps a pair of elements and under all ones exchanges it. | `xcrypto/test/field25519_test.mdk`, the tests "invert x * x is one for every non-zero x", "invert of zero is zero, for each encoding of zero" and "cswap keeps the pair under mask 0 and exchanges it under all ones" | F-M5: the `invert x * x` test goes red. F-M1: all three go red. |
| `cswap` reads its mask by its low bit and never mixes the operands: under the masks `0x1ffffff`, 2, 3, `2^63` and `2^64 - 2`, over four operand pairs (one whose limbs 0 and 1 reach bit 25, zero with `2^255 - 1`, and two pairs of public patterns), the pair is exchanged exactly when the low bit is set and each element returned cancels itself (`w + (0 - w)` encodes zero). | `xcrypto/test/field25519_test.mdk`, the test "cswap reads any other mask by its low bit and never mixes the operands" | the low-bit reading reverted (`sel = mask`): red at mask `0x1ffffff` on the first pair. One limb, 4 and then 7, blended by the whole mask (`l7 = U64.bitAnd mask t.l7`): red each (the same edit over each of the ten limbs is red). The `Field25519` row keeps its probe's masks 0 and all ones through the same two operations, and is clean. |
| `Fe` has no `Eq`, `Debug`, `Display`, `Hashable`, `Num` or `Ord`: `==`, `debug`, interpolation, `hash`, `+` and `<` of one fail `medaka check` with the missing impl named, in a scratch project that holds copies of `lib/field25519.mdk` and `lib/words.mdk` and that checks clean for an honest use (`mul` of two decoded elements). The same uses check clean once the copy is given the impls. No module under `lib/` or `vartime/` has an `impl` of any interface, or a `deriving`, for `Fe` or an alias of it, so `impl Semigroup Fe`, an impl of an interface a `lib/` module declares, and an impl written in `lib/x25519.mdk` are refused as well as the six interfaces named. | `xcrypto/test/field25519_test.mdk`, the test "must-refuse" | `impl Display Fe` added to the real `lib/field25519.mdk`: that test goes red, `["field25519: `impl Display` of `Fe`"]`. `impl Semigroup Fe`: the same, naming `Semigroup`. `type FeAlias = Fe` with `impl Semigroup FeAlias`: red, naming `FeAlias`. An interface `Combine` declared in `lib/x25519.mdk` and `impl Combine F.Fe` there: red, `["x25519: `impl Combine` of `Fe`"]`; the `PrivateKey` fixture stays green under it, since it reads the impls of its own types. |
| Constant time, field arithmetic: `fromBytes` and `toBytes` over tainted encodings (below `p`, `p + 5`, bit 255 set), `add`, `sub` and `mul` over them with an `add` result as an operand of `sub` and of `mul`, `square`, `mulSmall` by 121665, `invert` of zero and of a non-zero element, and `cswap` under a tainted mask of 0 and of all ones, have no finding at `-O0` or `-O2`; the 32 `taint` lines are non-zero; the 16 `out` lines equal the library's; `gc 0`. The `Field25519` test. | `xcrypto/test/constant_time_x25519_test.mdk`, the test "Field25519: every export over tainted elements is clean at O0 and O2" | a secret `if` on the top bit of product row 9 in `mul` (`l9 = if U64.shiftRight h9 63 == 1 then h9 + 1 else h9`): red at `-O0`, asserted by the test "Field25519 mutant: a secret if on a carry in mul is red at O0"; it is red at `-O2` too (clang kept the branch there), which the test does not assert. A reachable `panic` guard on product row 0 in `mul` (`h0 == 0x1234567`, which `mul x one` reaches for the `x` that encodes it): red at `-O0` and at `-O2`, asserted by "Field25519 mutant: a reachable panic guard on a secret row in mul is red at O0 and O2". Each mutant test passes only when the audit is red; with each mutation made a no-op (the replacement written as the original) both go red (`nothing was reported`). |
| `lib/x25519.mdk` agrees with the Wycheproof `x25519_test.json` under the verdict mapping of "X25519": all 518 cases are graded, each `valid` case and each `acceptable` case without the flag `ZeroSharedSecret` is `Ok shared` from `sharedSecret` (264 and 223), each of the 31 with it is `Err ZeroSharedSecret` and has 32 zero bytes as `shared`, none is `invalid`, and `scalarMult` equals `shared` for all 518. The counts `[264, 223, 31, 0]`, 518, `Counts { total = 518, valid = 264, acceptable = 254, invalid = 0 }` and the eleven flag counts are asserted, so a suite that loads empty cannot pass. Native only. | `xcrypto/test/x25519_vectors_test.mdk`, the tests "every case of x25519_test.json is graded: valid Ok, acceptable Ok or refused as a zero secret, none invalid" and "the cases cross by verdict and by flag" | M-X2 (the clamp does not set bit 254) and M-X3 (it does not clear bits 0 to 2): the grading goes red at `tcId` 102, the one case clamping changes. M-X4 (`fromBytes` keeps bit 255 of `u`): red from `tcId` 66. M-X6 (`a24` written 121666) and M-X9 (the ladder starts at bit 253): red from `tcId` 1. M-X8 (`sharedSecret` returns `Ok` for a zero result): red at `tcId` 32 (`a zero result was not refused`). |
| `zeroCheck` is 1 for 32 zero bytes and 0 for each input with one non-zero byte, at each of 32 positions and each of four values (1, 2, 128, 255), and for 32 bytes of 255 (128 inputs, a list of positions and values the test builds and asserts is not empty). | `xcrypto/test/x25519_vectors_test.mdk`, the test "zeroCheck is 1 for 32 zero bytes and 0 when any one byte is non-zero" | M-X7 (`zeroCheck` reads 31 bytes): that test goes red. |
| `lib.words.isZero`, which `tagCheck` and `zeroCheck` end in, is 1 for an accumulator of 0 and 0 for 1 to 255, the range of an OR of bytes; it is not claimed for 256 or more, and no test of `words` holds it on its own: its two users' tests do. | `xcrypto/test/x25519_vectors_test.mdk`, the test "zeroCheck is 1 for 32 zero bytes and 0 when any one byte is non-zero"; `xcrypto/test/aead_vectors_test.mdk`, the tests "every case of chacha20_poly1305_test.json is graded: ..." and "seal then open gives the plaintext back for every length class" | the `- 1` of `isZero` dropped (`shiftRight acc 8`): the `zeroCheck` test goes red (`member 1 of 4: expected 1 but got 0`), and 2 of 7 tests of `aead_vectors_test` (the two named: a good tag reads as invalid, `open` gives `None` for the plaintext of length 0). |
| `sharedSecret` is `Err ZeroSharedSecret` for a `u` of 0, 1, `p`, `p + 1`, `2^255` and `2^255 + 1`, and the reference's value for each of six other constructed `u`; a private key and a public key of any length from 0 to 100 but 32 are refused, with `WrongLength "x25519 private key" 32 n` or `WrongLength "x25519 public key" 32 n`; and two sides of an exchange of public patterns compute the same non-zero shared secret over four pairs of seeds. | `xcrypto/test/x25519_vectors_test.mdk`, the tests "sharedSecret refuses a u of 0 or 1 in any encoding, and no other constructed u", "a private key and a public key of 32 bytes are the only ones accepted" and "two sides of an exchange of public patterns compute the same non-zero shared secret" | M-X8: the first goes red (`expected Ok (Err ZeroSharedSecret) but got Ok (Ok ...)`). |
| A second X25519, written in the test over `testkit.refnum` (RFC 7748 § 5 as whole numbers modulo `2^255 - 19`, a branch on the bit, the clamp as `Int` arithmetic on public bytes), reproduces `shared` for 144 of the 518 cases (every `tcId` that is a multiple of 5 and every case of the classes `Ktv`, `EdgeCasePrivateKey`, `NonCanonicalPublic`, `EdgeCaseShared`, `SmallPublicKey` and `Normal`: 144 cases at this pin by a count outside the test, which asserts the selection is not empty), and agrees with `scalarMult` on five constructed private keys (three with bit 255 set, bit 254 clear and bits 0 to 2 set) against six constructed `u`, with `publicKey` on the base point, and with `scalarMult` of the key clamped by hand and of the key with bit 255 flipped. The suite has no private key with bit 255 set, so these tests are where that bit is held. | `xcrypto/test/x25519_vectors_test.mdk`, the tests "the reference reproduces the shared of every fifth case and of every case of a small class", "scalarMult equals the reference over unclamped keys and every class of u", "publicKey equals the reference's product with the base point" and "scalarMult takes a key as its clamped value, whatever bits 0 to 2, 254 and 255 hold" | the clamp leaving bit 255 set together with the ladder starting at bit 255 (M-X1 with `topBit = 255`): the three constructed-key tests go red, 8 of 11 pass. Either alone, and M-X5 (the swap after the loop omitted), leave all 11 green: they are equivalent mutants (see "What is not claimed"). |
| `PrivateKey` and `PublicKey` have no `Eq`, `Debug`, `Display`, `Hashable`, `Num` or `Ord`: `==`, `debug`, interpolation, `hash`, `+` and `<` of either fail `medaka check` with the missing impl named, in a scratch project that holds copies of `lib/x25519.mdk`, `lib/field25519.mdk`, `lib/words.mdk` and `lib/refusal.mdk` and that checks clean for an honest use. The same uses check clean once the copy is given the impls. No module under `lib/` or `vartime/` has an `impl` of any interface, or a `deriving`, for either type or an alias of either. | `xcrypto/test/x25519_vectors_test.mdk`, the test "must-refuse" | `impl Display PrivateKey` added to the real `lib/x25519.mdk`: that test goes red, `["x25519: `impl Display` of `PrivateKey`"]`. `impl Semigroup PublicKey`: the same, naming `PublicKey`. |
| Constant time, X25519: `publicKey`, `scalarMult` and `zeroCheck` over a tainted private key and five classes of public `u` (below `p`, bit 255 set, all ones, 0, 1) have no finding at `-O0` or `-O2`; the 17 `taint` lines are non-zero; the 11 `out` lines equal the library's; the verdict bit is 0 for the first three classes and 1 for 0 and 1; `gc 0`. The probe never calls `sharedSecret`. The `X25519` test. | `xcrypto/test/constant_time_x25519_test.mdk`, the test "X25519: publicKey, scalarMult and zeroCheck over a tainted key are clean at O0 and O2" | the swap as an `if` on the scalar bit in the ladder's `step`, run over a probe reduced to `publicKey` and one `scalarMult`: red at `-O0`, asserted; it is red at `-O2` too, which the test does not assert. The swap as a read of a two-element array at the bit: red at `-O0` and at `-O2`, asserted. The tests are "X25519 mutant: ..."; each passes only when the audit is red, and with each mutation made a no-op (the replacement written as the original) both go red (`nothing was reported`). |
| The attribution matrix: a generated project of one audited module per cell of function kind, call position and inline depth, and one probe, is graded at `-O0` (each cell `in audited`, `outside` or excused, as `expectedO0` says of its kind and position) and at `-O2` (seen or unseen, as `expectedO2` records for its kind); every cell has a module of its own; no cell the oracle (an error with any frame whose name gives the cell's module) convicts is excused at `-O0`; no finding comes from another arm; and the only kind `expectedO0` excuses is `ImplProbe`, the impl method the probe applies, in its non-tail and tail positions. | `xcrypto/test/ct_matrix_test.mdk`, the tests "every cell of the matrix has a module of its own", "only the impl method the probe applies is excused at O0" and "the matrix: each cell at O0 as expected, O2 as recorded, and no cell the oracle convicts excused" | M1, M1b and M1c, of the table above: red on the cells they excuse. M2a, M2b and M2c: each red in the test the table names. |
| The noise converse: the matrix with a mask blend in place of the secret `if` has no finding at `-O0` or `-O2`. | `xcrypto/test/ct_matrix_test.mdk`, the test "the noise matrix: every cell's mask blend is clean at O0 and O2" | the blend written as the secret `if`: that test goes red. |
| `levelFinding` at `-O0` passes over only the slot and call helpers the kept IR files under `program` (`mdk.slot.`, `mdk.slotclosure.`, `mdk.slotcall.`, `mdk.vectorcall.`, `mdk.nativebridge.`): a lambda made in a lifted loop (`lambda<program>.N`), a module initialiser and a name that merely looks lifted each stop the walk and are findings, none of them naming an audited module, and a dictionary worker of an audited function is a finding that names it (`specialised lib.subject.helperN`). | `xcrypto/testkit/ct_audit_test.mdk`, the test "levelFinding O0: a function filed under program that is not a call helper stops the walk" | the walk passing over every `program` frame but `mdk_program_main` (M1): that test alone goes red (36 of 37 pass). A worker not owned as the function it was specialised from (M1b): that test and the worker `symbolModule` test go red. |
| `symbolModule` owns a dictionary worker `$specialize$<len>:<name>...` as the function `<name>` it was specialised from: a function of a decodable module, a lifted loop, a worker of a worker and a function of core; a worker with no readable width has no owner. | `xcrypto/testkit/ct_audit_test.mdk`, the test "symbolModule: a dictionary worker is owned as the function it was specialised from" | the worker clause removed from `nameModule` (M1b): that test and the call-helper test go red (35 of 37 pass). |
| A group's keys other than `tests` are in `Group.params`, a case's in `Case.fields`. | `xcrypto/testkit/wycheproof_test.mdk`, the test "a synthetic suite parses to its cases, verdicts and fields" | `params` built without the key `type`: that test goes red. |
| Every vendored file is the file its ledger row names: same SHA-256 and byte count, no file without a row, no row without a file. The ledger pins the upstream commit and each row's upstream path. `ls xcrypto/test/vectors/wycheproof` lists the files: the suites and the `LICENSE`, and the test holds the number of files it walks equal to the ledger's rows. The ledger's `.json` rows are also held equal to the directory's `.json` files. | `xcrypto/test/vector_provenance_test.mdk`, `xcrypto/testkit/provenance_test.mdk` | one byte of `hkdf_sha256_test.json` changed, a file `extra_test.json` added, `x25519_test.json` removed: each reds "every vendored file is its ledger row". The ledger's `commit` changed: "the ledger pins the upstream commit and each row's upstream path" goes red. The row of `x25519_test.json` naming a path that does not end in `.json`: "the ledger has a .json row for each vendored suite" goes red, with "every vendored file is its ledger row" and the upstream-path test. |
| The loader reads a suite for every vendored `.json` file, and the cases of each suite number its `numberOfTests`. No test asserts a sum over the suites, and no count of suites is typed: the loaded count is compared with the directory's. | `xcrypto/testkit/wycheproof_test.mdk`, the tests "real tree: a suite loads for every .json file" and "real tree: every suite holds numberOfTests cases" | `hkdf_sha256_test.json` with its `testGroups` key renamed: "a suite loads for every .json file" goes red (`Err ... no key "testGroups"`), and "every suite holds numberOfTests cases" and "tcIds are unique within every suite" with it. The `numberOfTests` of `x25519_test.json` raised by one: "every suite holds numberOfTests cases" goes red. A deleted vendored suite leaves the first test green (the directory and the loader shrink together); the ledger tests above hold that. |
| The `tcId`s of a suite are unique. | `xcrypto/testkit/wycheproof_test.mdk` | a `tcId` of `x25519_test.json` repeated: "tcIds are unique within every suite" goes red. |
| A `result` that is not `valid`, `invalid` or `acceptable` is an `Err` naming the suite and the `tcId`. | `xcrypto/testkit/wycheproof_test.mdk` | `verdictOf` made to answer `Acceptable` for an unknown `result`: the two unknown-result controls go red. |
| Constant time, clean subject: a straight-line `U32` function that rotates (`mix`) has no finding at `-O0` or `-O2`, and its declassified output equals the same function computed in the test process. The division arm does not flag the divisor of `U32.rotateLeft`, which the kept IR computes as a register from the literal 32. C1. | `xcrypto/test/constant_time_test.mdk` | the division arm's constant chase removed, so that only a literal operand is constant: C1 goes red. |
| Every `Audit` names the toolchain it ran on: its `receipt` holds `valgrind-` and `clang version`, as `valgrind --version` and `clang --version` print them. | `xcrypto/test/constant_time_test.mdk`, C1 | the receipt of every `Audit` emptied: C1 goes red with `valgrind-` missing from the output. |
| Constant time, `-O0`: a branch on a secret `U32` comparison is a finding that names the audited function (C2). At `-O2` the same subject has no finding, because clang makes the branch a `cmov`; C2 pins that observation. | `xcrypto/test/constant_time_test.mdk` | the `-O0` rule judging no error: C2, C3, C4, C5, C10 and C11 go red. |
| Constant time, `-O2`: every memcheck error is a finding, for a panic guard on a secret bit (C3), an array read at a secret index (C4), `Int` `+` on two secret bytes (C5) and an allocation sized by a secret byte (C10). Each is a finding at `-O0` too. | `xcrypto/test/constant_time_test.mdk` | the `-O2` rule judging no error: C3, C4, C5 and C10 go red. |
| Constant time, tail calls: a secret branch in an un-audited helper that audited code tail-calls is a finding at `-O0`, though the tail call removes the audited frame from the stack (C11). At `-O2` the same subject has no finding; C11 pins that. | `xcrypto/test/constant_time_test.mdk` | the `-O0` rule as "an audited frame is required": C11 goes red. |
| Constant time, lifted loops: a secret `if` in a `where`-bound loop of an audited function is a finding at `-O0` that names the lifted loop (`in audited go$lib.subject$0$lb`) and the audited caller under it, although the kept IR files the loop under `program` (C12). A lifted local function is owned by its module, so the loop convicts when a tail call has removed the caller's frame: a square-and-multiply loop whose secret bit decides an addition (C13), C2's `if` in a monomorphic loop (C14, which has no finding at `-O2`) and a secret predicate in the lifted loop of `list.findIndex` that the entry tail-calls (C15, `outside the probe's own code, in go$list$...`) are each red at `-O0`. | `xcrypto/test/constant_time_test.mdk`, C12, C13, C14 and C15 | a lifted name given no owner (`symbolModule` returning `None` for it): C12, C13 and C14 go red, and C15 stays green, since a loop of core is a finding with or without an owner. |
| Constant time, cloned lifted loops: a secret `if` in a `where` loop that inlining cloned under a suffixed name (`go$lib.subject$0$lb$inl<K>`) is a finding at `-O0` that names the clone (`in audited go$lib.subject$0$lb$inl`): the loop reached through two private helpers the entry inlines (C17), C13's loop in a private helper (C18), and the loop of an audited `impl Num` method the probe applies itself (C19). | `xcrypto/test/constant_time_test.mdk`, C17, C18 and C19 | the lifted-name pattern restricted to exactly four `$` segments: C17, C18 and C19 go red (8 of 11 pass for `--filter C1`). |
| `symbolModule` reads the module segment of `go$<module>$N$lb` and of its clones with any further `$...` suffix (`$inl2`, `$inl2$inl3`), a dotted module id (`go$lib.a.b$0$lb`) and the empty module of core (`go$$3$lb$inl1`), and is `None` for a name that holds `lb` elsewhere (`go$lib.subject$0$lbx`, `go$lib.subject$lb$0`), for the initialiser of a module and for a lambda. | `xcrypto/testkit/ct_audit_test.mdk`, the tests "symbolModule: the module of a decodable symbol, a lifted loop and each clone inlining suffixed", "symbolModule: None for a name that gives no module, whatever it holds" and "levelFinding O0: a clone of a lifted loop is owned by its module, even with no other frame under it" | the pattern restricted to exactly four segments: the first and the third go red (35 of 37 pass). The module read from the third segment, or no module for a lifted name: six tests go red (31 of 37 pass). |
| Constant time, the shim's `ctVbits` returns a summary of the undefined-bit mask that is non-zero exactly when the mask is, and in an `Int`'s range. A select at `-O2` leaves every bit of the result undefined (C14's subject): the probe prints a non-zero `taint` line and the audit has no finding (C16). A value whose only undefined bits are its low two reads 3, and one whose only undefined bit is its sign bit (bits 62 and 63 of the mask) reads 1 (C16). | `xcrypto/test/constant_time_test.mdk`, C16 | the shim returning the raw mask: C16 goes red (the probe's foreign call fails, and the audit reads `liveness: the probe printed no taint line`), and so does C14 at `-O2`. The high-bit term dropped (`| (int64_t)(vbits >> 62 != 0)`): C16 goes red (`taint hi has no undefined bit`). The mask widened to 63 bits (`0x7fffffffffffffffULL`): C16 goes red (the probe exits 1 and prints no `gc` line). |
| Constant time, the real `program`-owned loops: a secret `if` put in `twentyRounds`' loop of `lib/chacha20.mdk`, and one in `blocks`' loop of `lib/hkdf.mdk`, each in a scratch copy of the real module, is red at `-O0` under the real probe. These are the two `where`-bound loops of `lib/` the kept IR files under `program`; `lib/field25519.mdk` and `lib/x25519.mdk` have none. | `xcrypto/test/constant_time_test.mdk`, the tests "ChaCha20 mutant: a secret if in twentyRounds' loop is red at O0" and "HKDF mutant: a secret if in blocks' loop is red at O0" | a lifted name given no owner (`symbolModule` returning `None` for it): both go red (0 of 2 pass). |
| Constant time, division: a division by a public non-literal in an audited function is a finding of the division arm and of no other arm (C6). | `xcrypto/test/constant_time_test.mdk` | the division arm removed: C6 goes red. |
| Constant time, inlining: an audited entry that is not marked `@noinline` is inlined into the probe, and that is a finding of the inlining arm and of no other arm (C8). | `xcrypto/test/constant_time_test.mdk` | the inlining arm removed: C8 goes red. |
| Constant time, liveness: a probe whose `taint` line is read after declassifying is a finding at both levels, so a taint lost before the output is not a pass (C7). | `xcrypto/test/constant_time_test.mdk` | the `taint` line check removed: C7 goes red. |
| Constant time, origin: a probe that reads a byte nobody wrote is a finding at both levels, because memcheck traces it to the allocation and not to the shim (C9). | `xcrypto/test/constant_time_test.mdk` | the origin arm made to accept every error: C9 goes red. |
| `parseMemcheck` reads each error's first line, its origin (`Some` text, or `None` when memcheck names none) and its own stack, in order, and not the stack lines of its origin. | `xcrypto/testkit/ct_audit_test.mdk`, the test "parseMemcheck: each error's kind, origin and own stack, in order" | the stack taken as every line of the error's block: that test goes red. `originOf []` giving `Some ""` for `None`: that test goes red. |
| `decodeSymbol` reads the module id and binding of a `mdk.user` and of a `mdk.worker.raw` symbol. | `xcrypto/testkit/ct_audit_test.mdk`, the test "decodeSymbol: the module id and binding of a raw worker and a wrapper" | the module part decoded with its `m` kept: that test goes red. |
| `divisionFindings` follows direct calls from the audited modules' functions and flags a non-literal divisor in them and not a literal one. It flags nothing in a function no audited function calls. | `xcrypto/testkit/ct_audit_test.mdk`, the test "divisionFindings: a non-literal divisor in the direct-call closure, not a literal one" | calls not followed: that test goes red. |
| `entryFindings` accepts a `noinline` entry called from outside the audited modules, and finds one that is not marked `noinline` and one no outside function calls. | `xcrypto/testkit/ct_audit_test.mdk`, the two `entryFindings` tests named "a noinline entry called from the probe is clean" and "an entry not marked noinline and called from no probe code" | the `noinline` check removed: the second test goes red. Symbol decoding broken as above: both go red. |
| `levelFinding` at `-O0` walks the stack from the innermost frame, passing over only the slot and call helpers the kept IR files under `program`, and does not judge an error whose first frame not passed over is `mdk_program_main`, a symbol that names the probe's module or a function the IR attributes to the probe's module. | `xcrypto/testkit/ct_audit_test.mdk`, the tests "levelFinding O0: an error whose innermost frame is the probe's is unjudged" and "levelFinding O0: the walk passes over program frames to the probe's code" | `mdk_program_main` not counted as the probe's: the first goes red (36 of 37 pass). A lifted name given no owner: the second goes red, with the lifted-loop tests. |
| `levelFinding` at `-O0` judges any other error and names the audited frame when the stack has one. A lifted loop is owned by its module: that of an audited module is a finding that names the loop, alone on the stack or above its caller, and above `mdk_alloc`; one of core or the stdlib (`go$$3$lb`, `go$list$5$lb`) is a finding that names that loop and is not the probe's code; one of the probe's own module is excused. A core loop called through a `vectorcall` helper from audited code names the audited caller. An unknown frame (`???`), the C runtime (`mdk_alloc`), a stack of passed-over frames alone and an empty stack are each a finding: the rule fails closed. | `xcrypto/testkit/ct_audit_test.mdk`, the tests "levelFinding O0: any other error is a finding, naming an audited frame when it has one", "levelFinding O0: a program loop called from audited code is a finding", "levelFinding O0: a lifted loop is owned by its module, even with no other frame under it" and "levelFinding O0: an unknown frame or a stack of program frames alone is a finding" | a lifted name given no owner: the second and third go red, with the walk test. The module read from the third segment of the lifted name: the same three go red. A stack of passed-over frames alone excused (`None`): the fourth goes red (36 of 37 pass). |
| `levelFinding` at `-O2` judges every error, including one whose innermost frame is the probe's own. | `xcrypto/testkit/ct_audit_test.mdk`, the test "levelFinding O2: an error in the probe's own code is a finding" | the `-O2` arm excusing the probe's frame: that test goes red. |
| `divisionFindings` flags a `udiv`, `sdiv`, `urem`, `srem`, `fdiv` and `frem` whose divisor is not computed from literals. The closure test holds `udiv` and `srem`, and the second test holds `sdiv`, `urem`, `fdiv` and `frem`. | `xcrypto/testkit/ct_audit_test.mdk`, the tests "divisionFindings: a non-literal divisor in the direct-call closure, not a literal one" and "divisionFindings: sdiv, urem, fdiv and frem are divisions" | each of `udiv`, `sdiv`, `srem`, `urem`, `fdiv` and `frem` dropped from `divisionOps`, one at a time: every other test passes, with the named test the FAIL (`udiv` and `srem`: the closure test; `sdiv`, `urem`, `fdiv` and `frem`: the second). |
| `originFinding` makes a finding of an error memcheck traces to no origin, or to something other than the shim's client request, at either level. | `xcrypto/testkit/ct_audit_test.mdk`, the test "originFinding: an error memcheck traces to no origin is a finding" | an empty origin accepted: that test goes red. |
| `livenessFindings` names its arm for each way a run can be broken, and is empty for a tainted run with a quiet no-taint run: no `taint` line; the collector ran (`gc 3`) or no one `gc` line; the tainted run exited non-zero; the no-taint run exited non-zero; the no-taint run has memcheck errors; the no-taint run still carries taint. | `xcrypto/testkit/ct_audit_test.mdk`, the tests "livenessFindings: a tainted run and a quiet no-taint run are clean" and "livenessFindings: each broken run names its arm" | the `gc 0` arm made to give a finding: the clean-run test, "each broken run" and the zero-row test go red. The no-taint-run error check dropped: "each broken run" goes red. `exitFinding` always clean: "each broken run" and "exitFinding" go red. The no-taint-line arm returning `[]`: "each broken run" goes red. The no-taint-run taint check passing a non-zero row: "each broken run" and "plainTaintFinding" go red. |
| `contextFinding` makes a finding of a memcheck log whose `ERROR SUMMARY` context count disagrees with the errors read, and of a log with no summary line. | `xcrypto/testkit/ct_audit_test.mdk`, the test "contextFinding: a summary that disagrees with the errors read, or none" | the count comparison made always true: that test goes red. |
| A zero or unreadable `taint` row of the tainted run is a finding, as is an unreadable one of the no-taint run; `rowBits` reads a label and a number and is `None` for anything else; `taintFinding`, `plainTaintFinding` and `exitFinding` each decide as stated. | `xcrypto/testkit/ct_audit_test.mdk`, the tests "livenessFindings: a zero or unreadable taint row ...", "rowBits: ...", "taintFinding: ...", "plainTaintFinding: ..." and "exitFinding: ..." | `taintFinding`'s zero-bit arm returning `None`: three tests go red: the first, the second-row test and "taintFinding". `rowBits` returning 1 for every number: four tests go red. |
| A zero `taint` row after a tainted one is a finding: the liveness arm reads every `taint` row of the tainted run, not the first. | `xcrypto/testkit/ct_audit_test.mdk`, the test "livenessFindings: a zero taint row after a tainted one is a finding" | the arm reading only the first row (`toList (head rows)`): that test alone goes red. |
| `symbolLabel` names a frame by its function: `module.binding` for a decodable symbol, `specialised module.binding` for a dictionary worker, the lifted name, `lambda<module>.N` for a lambda (`lambda<program>.2` for one the kept IR files under `program`) and `impl Type.method` for an impl method, so a finding does not print a hex symbol. | `xcrypto/testkit/ct_audit_test.mdk`, the test "symbolLabel: a decodable symbol, a worker, a lifted function, a lambda and an impl method name their function" | the worker's label written without `specialised`: that test goes red. The lambda tag not decoded, or the impl type's `zZ` prefix not stripped: that test goes red. |
| `useModule` reads a `DUse` node as its shape (`UseName`, `UseGroup`, `UseWild`, `UseAlias`), its path segments and the items after the path, and is `None` for any other shape or a path with a non-string; `strOf` reads a string node and no other. The boundary checker and the audit both read imports through it. | `xcrypto/testkit/compiler_view_test.mdk`, the tests "strOf: ..." and "useModule: ...", and the `entryFindings` tests of `ct_audit_test.mdk` and the `spellingFindings` and `rootFindings` tests of `xcrypto/testkit/boundary_test.mdk` | the shape always read as `UseName`: one test of `compiler_view_test`, four `entryFindings` tests of `ct_audit_test` and several `spellingFindings` and `rootFindings` tests of the sibling `boundary_test` go red. |
| `withToolchain` fails, and does not skip, when `valgrind`, `clang` or `valgrind/memcheck.h` is missing, and the failure names the tool. | `xcrypto/testkit/ct_audit_test.mdk`, the test "withToolchain: a missing valgrind, clang or memcheck.h fails naming it" | a missing tool answering `Pass`: that test goes red. |
| The no-impl check of the must-refuse fixtures, `implFreeIn`, convicts an `impl` of any interface whose head names the secret type: written directly, of an interface the lib declares, through a `type` alias or an alias of an alias, in another module of the lib, through an alias declared in one module and used in another, nested in a tuple or a `List`, and as a bare type variable; and a `deriving` on the type. It is clean for a lib with an alias impl of an unrelated type. It fails, and does not pass, for a type with no `data` in any module, a module that does not parse, a lib with no module and a lib directory that does not exist. `mustRefuseIn` refuses a lib that is sound but for one alias impl. | `xcrypto/testkit/scratch_test.mdk`, the tests named `implFreeIn: ...` and `mustRefuseIn: ...`, over synthetic libs in scratch trees | the `impl` scan dropped from `implFindings`: 12 of 20 go red (8 pass). The alias resolution dropped (`secret = types`): the three alias tests, the alias test in a second directory and `mustRefuseIn: a lib that is sound but for an alias impl is refused` go red (15 pass). The `deriving` check made empty: "a deriving on the type" goes red (19 pass). `implFreeIn` removed from `mustRefuseIn`: "mustRefuseIn: a lib that is sound but for an alias impl is refused" and "mustRefuseIn: an impl in a second pure directory ..." go red (18 pass). |
| Every primitive row of the constant-time files (`primitiveRow` and `primitiveRowWith` of `xcrypto/testkit/ct_rows.mdk`) asserts, besides its two clean audits, that the probe's `out` lines equal the library's and are not empty, that it printed the expected number of `taint` lines, and that the collector did not run at either level (`gc 0`). | `xcrypto/test/constant_time_test.mdk` and `xcrypto/test/constant_time_x25519_test.mdk`, each row | the `gc` check at `-O2` expecting `gc 1`: the `Words` row goes red (`member 9 of 10: expected Ok ["gc 1"] but got Ok ["gc 0"]`); only the `Words` row was run with it. |
| `exactLength what wanted bytes` is `Ok bytes` for exactly `wanted` bytes and `Err (WrongLength what wanted got)` for every other length; each `Refusal`, `ZeroSharedSecret`, `NotOdd`, `WrongByte`, `NotBelow`, `NotOnCurve` and `NotDer` included, displays its own values (the one place the text is pinned), with one byte written `1 byte` by `WrongLength` and `TooShort`; refusals with different values are different. | `xcrypto/test/refusal_test.mdk`, the four tests; and for the two DER sentences `xcrypto/test/ecdsa_der_test.mdk`, the test "the two refusals that took their words from a template read as English" | `exactLength` comparing with `wanted + 1`: two of four go red. `display` of `WrongLength` saying "got" for "not": the display test goes red. The text of `ZeroSharedSecret` changed (`the shared secret is zero`): the display test goes red (3 of 4 pass). The text of `NotOdd` changed (`is even` for `is not odd`): the display test goes red (3 of 4 pass). The text of `NotOnCurve` changed (`is off` for `is not on`): the display test goes red (`expected "the point is not on P-256" but got "the point is off P-256"`, 3 of 4 pass). `bytesOf` writing `n bytes` for every `n`: the display test goes red (3 of 4 pass), and so does the test of `ecdsa_der_test.mdk` that pins the two DER sentences (13 of 14 pass). The values of `WrongByte`, `NotBelow`, `NotOnCurve` and `NotDer` are pinned where they are produced, by `ec_test.mdk` and `ecdsa_der_test.mdk` (see their rows). |
| The loader's grading and counting helpers, shared by the vector tests: the valid-case arm grades a valid case in a 96-bit-nonce group, finds a valid case with another nonce and skips the rest; `countsOf`, `countOf`, `countFlag` and `validCases` count by verdict (`Counts` holds `total`, `valid`, `acceptable` and `invalid`) and flag; `entriesOf`, `inClass` and `flaggedCount` class the valid cases by the length of a hex field; `gradeRows` and `loadCases` return every row once; `caseAt` names a case `tcId <n>`, as the findings of every vector test print it; `pattern`, `strided` and `zeros` are the public byte patterns; `sumCounts` adds the counts of several suites, and `vendoredSuites` lists the vendored files whose name starts with a prefix, in `suiteDir`, so the RSA tests take the number of their suites and the total of their rows from the directory and the rows. `patternBits seed stride bits` is a number of exactly `bits` bits, its first byte keeping the low bits of `seed` below the top bit and the later bytes following the stride. `expectSuitesTogether prefix rows` passes when `rows` is not empty, holds a row for every vendored suite whose name starts with `prefix`, and sums to the counts of the cases the rows load; it fails on a missing row, no rows or a wrong count. `ecdsaP256Row`, `ecdsaP384Row` and `ecdsaFlagNames` are the counts of the two ECDSA suites by verdict and by each of 17 flags, which both ECDSA tests grade the loaded cases against. | `xcrypto/testkit/wycheproof_test.mdk`, the tests "gradeWith96BitNonce: ...", "caseAt names a case by its tcId", "countsOf, countOf, countFlag and validCases ...", "entriesOf, inClass and flaggedCount ...", the tests of `gradeRows`, `loadCases` and "pattern, strided and zeros ...", "sumCounts adds each verdict's count over the suites", "vendoredSuites: the vendored files whose name starts with a prefix", "expectSuitesTogether passes the rows of every vendored suite, and fails on a missing row, no rows or a wrong count" and "patternBits: a number of exactly that many bits, the first byte keeping seed's low bits, the rest the stride"; and, for the two ECDSA rows, `xcrypto/test/ecdsa_der_test.mdk` and `xcrypto/test/ecdsa_vectors_test.mdk` | the nonce arm `bits == 64`: three tests go red (the chacha20 and poly1305 vector tests, and "gradeWith96BitNonce"). `validCases` selecting `Invalid`: "countsOf ...", "entriesOf ..." and two chacha20 vector tests go red. `countOf` with `/=`: "countsOf ..." and the aead cross test go red. `inClass` with `< hi`: "entriesOf ..." goes red. `gradeRows` returning `Ok []`: "gradeRows" and "gradeWith96BitNonce" go red. `pattern` with stride 5: "pattern, strided and zeros" goes red, and no vector test does (a vector test reads a public pattern whose bytes do not matter). `Counts.acceptable` made 0: "countsOf, countOf, countFlag and validCases ..." goes red. `caseAt` writing `case <n>`: "caseAt names a case by its tcId" and "gradeWith96BitNonce ..." go red, and so does "gradeRsaCase ..." of `rsa_grading_test.mdk`. `sumCounts` with `acceptable = 0`: "sumCounts adds ..." goes red, and the PKCS #1 test "the suites together ..." with it (its nine `acceptable` cases). `vendoredSuites` keeping every file whatever the prefix: its test goes red, and so does "the suites together ..." of the PSS file (it expected the six suites and got every vendored file). `patternBits` with the stride written `stride + 1`: its test goes red (`24 bits, seed 0x91, stride 29: expected [145, 174, 203] but got [145, 175, 205]`, 28 of 29 pass), and `nat_test.mdk` and `ec_test.mdk` stay green. `expectSuitesTogether` comparing the cases of every row but the first: its test goes red, and so do the PSS test "the suites together" (`expected ... total = 785 ... but got ... total = 677`) and the ECDSA one (`total = 988 ... but got ... total = 504`). `valid = 175` in `ecdsaP256Row`: the P-256 test of `ecdsa_der_test.mdk` and the P-256 test of `ecdsa_vectors_test.mdk` go red (`expected Ok (Counts { total = 484, valid = 175, ... }) but got Ok (Counts { total = 484, valid = 174, ... })`). |
| The RSA group reader: `rsaKeyParts` reads a group's modulus and exponent from its nested `publicKey` (an `Err` naming a missing key, a missing field or a malformed hex) and `groupSha` its hash name. | `xcrypto/testkit/wycheproof_test.mdk`, the tests "rsaKeyParts and groupSha read the nested publicKey and the sha of a group" and "rsaKeyParts: a missing key, a missing field and a malformed hex are an Err naming them; groupSha without a sha is an Err" | `rsaKeyParts` returning `(exponent, modulus)`: the reader test goes red (`expected Ok [([0, 192, 255, 238], [3])] but got Ok [([3], [0, 192, 255, 238])]`). |
| What the two RSA vector tests share and that needs a verifier, in `xcrypto/testkit/rsa_grading.mdk`: `hashOf` maps `SHA-256`, `SHA-384` and `SHA-512` to `HashAlg` and any other name to an `Err`, `keyOf` is a group's `RsaPublicKey` or an `Err` naming the constructor's refusal, `gradeRsaCase` finds a valid case that is refused and an acceptable or invalid case that is accepted, and `sampleOf` reads the first valid case of a suite file with a message, with its key and signature. The loader, `testkit/wycheproof.mdk`, imports no verifier. | `xcrypto/testkit/rsa_grading_test.mdk`, the tests "hashOf maps the three Wycheproof hash names, and anything else is an Err", "keyOf: a group's key, an Err naming the refusal for a key the constructor refuses", "gradeRsaCase: ..." and "sampleOf: ..." | `hashOf "SHA-384"` written `Ok Sha256`: the `hashOf` test goes red (`expected Ok [Sha256, Sha384, Sha512] but got Ok [Sha256, Sha256, Sha512]`), and the three SHA-384 PKCS #1 suites with it. The valid arm of `gradeRsaCase` returning `[]`: the `gradeRsaCase` test goes red (`expected Ok ["tcId 1: a valid signature is refused"] but got Ok []`). |
| `vartime/sha512.mdk` agrees with Wycheproof's HMAC-SHA-384 and HMAC-SHA-512 suites: all 174 cases of each load and are graded through the test's own HMAC (RFC 2104) over `sha384` or `sha512`; a `valid` tag, of the size the group states, is a prefix of the MAC, and an `invalid` one is not. The counts of each suite (one typed row, `hmacRow`: 174 cases, 66 `valid`, 0 `acceptable`, 108 `invalid`; the flag counts `Pseudorandom` and `ModifiedTag` are its `valid` and `invalid`) are asserted, so a suite that loads empty or loses a group cannot pass. The messages reach hash inputs of one, two and three blocks (the longest message is 255 bytes). Native only. | `xcrypto/test/sha512_vectors_test.mdk`, the tests "every case of hmac_sha384_test.json: valid tags are MAC prefixes, invalid ones are not" and "every case of hmac_sha512_test.json: valid tags are MAC prefixes, invalid ones are not" | S-M1, the last round constant (`K[79]`) written with its low bit flipped: both tests go red. S-M2, `Σ1`'s rotation 41 written 40: both go red. S-M3, the length field written as 8 bytes with the padding count to match, so that a tail of 112 to 119 bytes fits one block: both go red, and the failing cases are exactly `tcId 24` and `tcId 105` of each suite, the only two with a message of 112 bytes. S-M4, SHA-384 started from SHA-512's initial value: only the `hmac_sha384` test goes red. S-M5, the bit length counted in bytes: both go red. |
| `vartime/digest.mdk` selects the hash it names (`Sha256` the stdlib's `sha256`, `Sha384` and `Sha512` the module's) and `digestLength` is the length of that digest, on a message of two blocks of every hash. | `xcrypto/test/sha512_vectors_test.mdk`, the test "digest selects sha256, sha384 and sha512, and digestLength is the digest's length" | `digest Sha384 msg` written `sha512 msg`: that test goes red (0 of 1 pass with `--filter`). |
| `sha512` is linear in the message length: the fastest of five runs on 1 MiB costs under 10 times the fastest of five on 256 KiB (a linear hash costs about 4 times as much, one that copies the rest of the message per word more than 14), and the digest of each is 64 bytes. The test compares two runs on one machine, so it holds no absolute time. `sha384` is the same compression and is not timed. | `xcrypto/test/sha512_vectors_test.mdk`, the test "sha512 takes linear time: 1 MiB costs under 10 times 256 KiB" | a `loadWord` that copies the rest of the message per word (`B.take 8 (B.drop offset msg)`) put back: that test goes red and the other three stay green, in each of five runs (the fastest of five on 1 MiB came to between 16 and 30 times the fastest of five on 256 KiB). |
| `vartime/nat.mdk` equals `testkit.refnum` on every operand and every pair: `fromBytesBE`, `toBytesBE`, `bitLength` and `isOdd` over each operand; `add`, `sub`, `compare` and `==` over every pair; `mul` over every pair and over operands of all-`B - 1` limbs; `divMod` over every pair, reconstructing (`q * b + r = a`, `r < b`), and over a product plus a smaller remainder, which recovers both. The operands are public patterns of 0 to 8192 bits at the limb edges, all-ones values of whole limbs and powers of two; the lists are the test's own and each is asserted not empty. | `xcrypto/test/nat_test.mdk`, the tests "fromBytesBE, toBytesBE, bitLength and isOdd agree with the reference on every operand", "add, sub, compare and == agree with the reference over every pair", "mul agrees with the reference over every pair, all-ones limbs included", "mul of numbers whose limbs are all B - 1", "divMod agrees with the reference over every pair and reconstructs" and "divMod of a product plus a smaller remainder recovers both" | N-M1, the last carry of a product row written 0, input two operands whose limbs are all `B - 1`: "mul of numbers whose limbs are all B - 1" goes red (`ones 24 with ones 24: expected Some (Whole [1, 0, 992, 1023, 255]) but got Some (Whole [1])`), and the pair test of `mul` goes red too (`pattern 8 with pattern 23`). Every `divMod` comparison goes through one helper, `divModAgrees`: with its reference dividing by `u` in place of `v`, the pair test, both constructed-pair tests and the `divMod` domain test go red. |
| The two steps of algorithm D that random and pattern operands do not reach: the add-back (D6), for `u = B^n` over `v = 2^23 B^(n-1) + (B - 1)` with `n` of 3, 4, 86 and 171, each shifted by 0, 5 and 35 bits, whose quotient is 1 and remainder `u - v`; and D3's correction applied twice, for `u = (2^23 - 1) B^3` over `v = 2^23 B^2 + (B - 1) B`, whose quotient is `B - 4`. Each is also compared with the reference. | `xcrypto/test/nat_test.mdk`, the tests "the add-back (D6): u = B^n over v = 2^23 B^(n-1) + B - 1 is 1, remainder u - v" and "two corrections (D3): (2^23 - 1) B^3 over 2^23 B^2 + (B - 1) B" | N-M2, the add-back removed (the subtraction still runs and the digit stays `qhat`), input the first pair, `n = 3` shifted 0: the first test goes red (`expected Some (Nat [|1|], Nat [|1, 16777215, 8388607|]) but got Some (Nat [|2|], Nat [|2, 16777214, 16777215|])`); Under N-M2 "divMod agrees with the reference over every pair and reconstructs" stays green, so no pattern pair reaches D6. N-M3, D3's correction removed (`qhat` taken as the estimate), input the second pair: the second test goes red (`expected ... Nat [|16777212|] ... but got ... Nat [|16777213|]`). N-M3, the quotient estimate corrected at most once, is an equivalent mutant: see "What is not claimed". |
| `modPow` equals the reference at 2048 bits, for a 2040-bit base and an odd 2048-bit modulus, for the exponents 0, 1, 3, 65537 and a 2048-bit one (one test each, so each is reported). | `xcrypto/test/nat_test.mdk`, the five tests "modPow at 2048 bits agrees with the reference: ..." | N-M4, the loop starting one bit below the exponent's top bit, inputs the exponents 3 and 65537: "... e = 3" goes red (and "... e = 65537", "... e = 1" and "... a 2048-bit e"; "... e = 0" stays green, since the loop is empty). |
| Every export is total on its domain table (the table under "Natural numbers"), with one labelled row per class: `ofInt`, `fromBytesBE`, `toBytesBE`, `sub`, `divMod` and `modPow`. | `xcrypto/test/nat_test.mdk`, the tests "ofInt: negative, 0 and 2^62 - 1", "fromBytesBE: empty, all zero bytes, leading zeros then a value, 1025 bytes", "toBytesBE: width -1, 0 for zero and for one, exact, one short, longer", "sub: a < b and a = b", "sub: a > b equals the difference read from bytes, by == and by compare", "divMod: zero, one, a < b, a = b, one limb, many limbs with top limb 1 and max" and "modPow: m = 0, m = 1, even m, e = 0, base >= m, base 0" | N-M5, `toBytesBE` emitting only the bytes the value needs, input a 23-bit value at width 8: the `toBytesBE` test goes red (`longer, left-padded: expected Some (Bytes "0000000000491623") but got Some (Bytes "491623")`). N-M6, `sub` not normalised, inputs `a = 2^2064 + d` and `b = 2^2064` with `d` of 30 bits read by `fromBytesBE`: both `sub` tests go red (`a = b: expected Some (Nat [||]) but got Some (Nat [|0, 0, ...|])`). |
| `testkit.refnum`'s `divMod` is the quotient and remainder: it agrees with `Int` below 2^30 and refuses a zero divisor, and above 2^30 `q * b + r = a` with `r < b` and `(x * y + z) / y` is `(x, z)` for `z < y`. | `xcrypto/testkit/refnum_test.mdk`, the tests "divMod agrees with Int's quotient and remainder below 2^30, and refuses zero" and "divMod above 2^30: q * b + r = a with r < b, and (x * y + z) / y = (x, z)" | `divDigits` never subtracting the divisor times 2^0 (the multiples run from 2^1): both tests go red (9 of 11 pass). |
| `publicKeyFromParts` refuses a modulus of 0, 2047 or 8193 bits and an even one with the constructor's refusal, accepts 2048 and 8192 bits and leading zero bytes, and refuses an exponent that is empty, 1, 2, even (4, 2^32), of more than 33 bits (2^33, a 1000-byte one) and accepts 3, 65537, `2^33 - 1` and an exponent with leading zero bytes. | `xcrypto/test/rsa_pkcs1_vectors_test.mdk`, the tests "publicKeyFromParts: a modulus outside 2048 to 8192 bits, or even, is refused" and "publicKeyFromParts: an exponent that is even, below 3 or at least 2^33 is refused" | R-M7, the floor written 2047, input a constructed 2047-bit odd modulus: the first test goes red (`2047 bits: expected Err (OutOfRange "an RSA modulus in bits" 2048 8192 2047) but got Ok 2047`). |
| `verifyPkcs1v15` agrees with the nine Wycheproof PKCS #1 v1.5 suites under the mapping that refuses the `acceptable` cases, as the first table under "RSA verification" counts them: every `valid` case, the `e = 3` groups' included, verifies, and the nine `acceptable` (`MissingNull`) and every `invalid` case do not. The counts by verdict and by flag are asserted per suite, and the sum of the rows is compared with the loaded cases, so a suite that loads empty or loses a group cannot pass. The five `e = 3` groups (found by their exponent bytes, one valid case each) are asserted by count in their own test. | `xcrypto/test/rsa_pkcs1_vectors_test.mdk`, the nine tests "rsa_signature_<bits>_sha<bits>_test.json: valid verify, acceptable and invalid do not", "the suites together: the sum of the suite rows by verdict, and a row for every vendored suite" and "the e = 3 groups' valid cases verify" | R-M3, the comparison replaced by "starts `00 01 ff`, ends with the digest": every suite goes red (`BerEncodedPadding`, `InvalidAsnInPadding` and `MissingNull` cases, among them `tcId 8` of each suite). R-M4, the padding bytes unchecked: all nine suites go red (`tcId 240` and `241`, "invalid PKCS#1 signature padding: 0001ff...ee00"). R-M5, the DigestInfo without NULL also accepted: all nine go red, `tcId 8` (`an acceptable signature (["MissingNull"]) is accepted`). R-M6, the exponent fixed at 65537: "the e = 3 groups' valid cases verify" goes red, and the `2048_sha256`, `2048_sha512`, `3072_sha256` and `3072_sha512` suites with it (`tcId 258` to `260`, `a valid signature is refused`). The first row's `total` written 260 in place of 259: that suite's test and "the suites together ..." go red, the second with a sum one above the loaded cases. |
| The domain rows of `verifyPkcs1v15`, from a vendored valid case through the shared rows of `testkit/rsa_grading.mdk`: a signature of length 0, `k - 1`, `k`, and `k + 1` (a leading zero, value preserved, and a trailing zero) verifies only at `k`; the `k`-byte values `n`, `n + 1`, `n - 1`, 0, 1 and all ones are refused; a valid signature plus `n`, where it still fits in `k` bytes, is refused (the test asserts that at least one valid signature of the suites fits); the sample's signature over a message of 0 bytes and of 300 bytes is refused and over its own message verifies, the suite holding a valid case with an empty message (a 300-byte message is only refused: the suites' valid messages run from 0 to 32 bytes and the tree cannot sign); each `HashAlg` accepts only the signature made with it. The PKCS #1 suites hold no signature of length `k + 1`, `k - 1` or `k ± 2`, so the length row is the only holder of their length rule. | `xcrypto/test/rsa_pkcs1_vectors_test.mdk`, the tests "verifyPkcs1v15: a signature of length 0, k - 1, k, k + 1 (a leading zero or a trailing one)", "verifyPkcs1v15: signatures of value n, n + 1, n - 1, 0, 1 and all ones are refused", "verifyPkcs1v15: a valid signature plus n, where it still fits in k bytes, is refused", "verifyPkcs1v15: a message of 0 or of 300 bytes does not verify under another message's signature, and the suites hold an empty valid message" and "verifyPkcs1v15: the same signature under every HashAlg is accepted only for the hash it was made with" | R-M1, the length check replaced by `False`, input the valid signature with a leading zero byte (`k + 1` bytes): the length test goes red (`expected Ok [False, False, True, False, False] but got Ok [False, False, True, True, False]`), and every suite test stays green, so no suite holds it. R-M2, `s < n` not checked (`publicOp`'s guard made `False`): the "plus n" test goes red (`expected Ok [] but got Ok [True, True, ...]`), and one of the two "the signature is not reduced" cases of each of four suites goes red (`2048_sha256` `tcId 244`, `3072_sha384` `tcId 245`, `4096_sha256` `tcId 245`, `4096_sha512` `tcId 245`), the other five suites staying green. The verifier wrapped as `realVerifier a k m s || <condition>`, over a copy of the file: a message of 0 bytes accepted: the message test goes red (`expected Ok [False, False, True] but got Ok [True, False, True]`) and the "plus n" test with it; every hash tried: the `HashAlg` test goes red (`sha256: expected Ok [True, False, False] but got Ok [True, True, True]`). The encoding built with `Sha256` whatever `alg` names: the `HashAlg` test goes red, and so do the six SHA-384 and SHA-512 suites and "the e = 3 groups' valid cases verify". |
| `verifyPss` agrees with the six Wycheproof PSS suites, as the second table under "RSA verification" counts them: every `valid` case verifies and every `invalid` case does not; the counts by verdict and flag are asserted per suite, the sum of the rows is compared with the loaded cases, and every group has `sLen` equal to the hash length and `mgfSha` equal to `sha`. | `xcrypto/test/rsa_pss_vectors_test.mdk`, the six tests "rsa_pss_<bits>_sha<bits>_mgf1_<n>_test.json: valid verify, invalid do not", "the suites together: the sum of the suite rows by verdict, and a row for every vendored suite" and "every PSS group has sLen equal to the hash length and mgfSha equal to sha" | P-M1, the top `8 emLen - emBits` bits of `maskedDB` not checked, input "bit 7 of masked_db not cleared": red in only two of the six suites (`3072_sha256` `tcId 94`, `4096_sha512` `tcId 164`); in the other four the case is still refused, by a later step (see "What is not claimed"). P-M2, the salt length recovered from `DB` in place of fixed, input the `s_len changed to ...` cases: red in all six suites, 39 cases accepted. P-M3, `PS` not required zero: all six suites go red (30 cases: `first byte of ps modified`, `all bytes of ps changed to 0xff`, ...). P-M4, the `0xbc` trailer not checked, input "last byte in em modified": all six suites go red. P-M5, MGF1's counter starting at 1: all six suites go red, every valid case. A group's `sLen` written 20 in a vendored file: the group-parameter test goes red. |
| The domain rows of `verifyPss`, the same shared rows as the PKCS #1 file and on the PSS sample `rsa_pss_2048_sha256_mgf1_32_test.json`: a signature of length 0, `k - 1`, `k`, and `k + 1` (a leading zero and a trailing zero) verifies only at `k`; the `k`-byte values `n`, `n + 1`, `n - 1`, 0, 1 and all ones are refused; the valid signature plus `n` is refused; the sample's signature over a message of 0 bytes and of 300 bytes is refused and over its own verifies, the suites holding a valid empty message and none over 32 bytes, so the 300-byte class is only refused; each `HashAlg` accepts only the signature made with it, over the samples of the SHA-256, SHA-384 and SHA-512 suites. | `xcrypto/test/rsa_pss_vectors_test.mdk`, the tests "verifyPss: a signature of length 0, k - 1, k, k + 1 (a leading zero or a trailing one)", "verifyPss: signatures of value n, n + 1, n - 1, 0, 1 and all ones are refused", "verifyPss: a k-byte signature that is the valid one plus n is refused", "verifyPss: a message of 0 or of 300 bytes does not verify under another message's signature, and the suites hold an empty valid message" and "verifyPss: the same signature under every HashAlg is accepted only for the hash it was made with" | The verifier wrapped as `realVerifier a k m s || <condition>`, over a copy of the file, each with the other tests of the file green: a signature of length 0 accepted: the length test goes red (`expected Ok [False, False, True, False, False] but got Ok [True, False, True, False, False]`); an all-zero `k`-byte signature accepted: the value test goes red; a message of 0 bytes accepted: the message test goes red (`expected Ok [False, False, True] but got Ok [True, False, True]`); a message of 300 bytes accepted: the message test goes red (`but got Ok [False, True, True]`); every hash tried: the `HashAlg` test goes red (`sha256: expected Ok [True, False, False] but got Ok [True, True, True]`). `s < n` not checked: only "a k-byte signature that is the valid one plus n is refused" goes red, so no suite holds the range rule. |
| `publicOp` (RFC 8017 § 5.2 RSAVP1 and § 4.1 I2OSP), the one place the two verifiers share: a signature that is not `k` bytes, one that is not below `n`, and a result that does not fit the width the caller names are each `None`, which both verifiers turn into `False`; `verifyPkcs1v15` passes `k` and `verifyPss` passes `emLen`. | `xcrypto/test/rsa_pkcs1_vectors_test.mdk` and `xcrypto/test/rsa_pss_vectors_test.mdk`, the suite tests and the domain rows above | the guard `s >= n` made `False`: the PKCS #1 file goes red in four suite tests and the "plus n" test, and the PSS file in "a k-byte signature that is the valid one plus n is refused". The width written `width + 1`: the PKCS #1 file goes red in all nine suite tests, the e = 3 test and three domain tests, and the PSS file aborts in its first test with `E-PANIC` (`shiftLeft: negative shift -1`), so no PSS test is reported. |
| `pointFromSec1` on each curve accepts `G`, `-G` and `(0, y0)` (`y0 = b^((p+1)/4) mod p`, computed in the test), and refuses, each with its own value: an empty input and a one-byte `00` (`WrongLength` with the wanted 65 or 97 and the length read), a 33- or 49-byte `02` or `03` (`WrongLength`), a full-length input whose first byte is `00`, `02`, `03` or `05` (`WrongByte "the first byte of a P-256 point" 4 b`), one byte short, one byte long and the other curve's length (`WrongLength`), `(p, y0)` and all-`ff` coordinates (`NotBelow` on `x`), `(gx, p)` (`NotBelow` on `y`), and `(gx, gy + 1)` and all-zero coordinates (`NotOnCurve`). | `xcrypto/test/ec_test.mdk`, the test "pointFromSec1: every class of the domain table, each refusal pinned" | E-M4, the on-curve check removed, input `(gx, gy + 1)`: red (`expected Err (NotOnCurve "P-256") but got Ok (Point P256 ...)`). E-M5, both range checks removed, input `(p, y0)` (on the curve modulo `p` because `b` is a square, so only the range check refuses it): red (`(p, y0): expected Err (NotBelow "the x coordinate of a P-256 point" "p") but got Ok (Point P256 ...)`). E-M6, `02` and `03` read as `04` while `00` and `05` stay refused, input the full-length `02` row: red (`expected Err (WrongByte "the first byte of a P-256 point" 4 2) but got Ok (Point P256 ...)`); with no first-byte check at all the first red row is the `00` one. The test reports the first failing row of its list only. |
| `add` equals the reference for a generic pair in both orders (`G` and `(0, y0)`), for `P = Q` and `G + G` (the double) and for `2G + G`, and is `None` for `P = -Q`, for `G + -G` and for points of different curves in both orders. | `xcrypto/test/ec_test.mdk`, the test "add: generic, P = Q, P = -Q, G + -G, G + G, 2G + G equal the reference; mixed curves None" | E-M1, the case `H = 0` and `r = 0` giving infinity, input `P = Q` (`(0, y0)` doubled): red. E-M2, the infinity-operand cases removed, input any `mulAdd` row, whose accumulator starts at infinity: this test stays green, and the five `mulAdd` tests, the constants test and the scaling row go red (7 of 11 fail). E-M9, the `P = -Q` case returning the double, input `(0, y0) + -(0, y0)`: red (`expected None but got Some (Point P256 ...)`), and so are `(n - 1) G + G` in the constants test, the `Q = -G` short-scalar rows (`(1, 1): expected None but got Some`) and the `Q = -P` identity row (4 of 11 fail). The curve check of `add` replaced by `False`: the `mixed curves` row goes red in its first order (`expected None but got Some (Point P256 ...)`). The check kept for one order only (`c == P256 && pointCurve qt /= P256`): red in the other order (`expected None but got Some (Point P384 ...)`). |
| `mulAdd` equals the reference over the short scalars `(0, 0)`, `(1, 0)`, `(0, 1)`, `(1, 1)`, `(2, 3)`, `(3, 2)`, `(5, 7)`, `(12, 1)`, `(1, 12)`, `(13, 11)` and `(6, 6)`, three ways: with `Q = (0, y0)`, with `Q = G` (`Q = P`, the doubling case of the precomputed `P + Q`) and with `Q = -G` (`Q = -P`, its infinity case); and gives `None` for `(0, 0)`, `(n, 0)` and points of different curves, `P` for `(1, 0)` and `(n + 1, 0)`, `Q` for `(0, 1)` and `-P` for `(n - 1, 0)`. | `xcrypto/test/ec_test.mdk`, the tests "mulAdd a G b (0, y0) equals the reference over the short scalars", "mulAdd a G b G (Q = P) equals the reference over the short scalars", "mulAdd a G b (-G) (Q = -P) equals the reference over the short scalars" and "mulAdd: (0, 0), (1, 0), (0, 1), (n, 0), (n - 1, 0), (n + 1, 0), mixed curves" | E-M2 above, input `(1, 0)`: red in all four (`expected Some (Bytes "046b17...") but got None`). E-M3, the precomputed `P + Q` taken by the plain formula with no special case, input `mulAdd 1 G 1 G`: only the `Q = P` test goes red (`(1, 1): expected Some ... but got None`), because the plain formula gives `Z3 = 0` for `P = Q`. E-M3 is held by `mulAdd a G b G` alone: the `Q = -G` rows stay green under it, since the plain formula gives infinity for `P = -Q`, the right answer; and no vendored case holds it (`ecdsa_vectors_test.mdk` stays 9 of 9 green under it, because the suites' keys equal to `G` or `-G` occur only in `invalid` cases). The curve check of `mulAdd` replaced by `False`: the `mixed curves` row of the fourth test goes red in its first order (`expected None but got Some (Point P256 ...)`); the check kept for one order only, as for `add`: red in the other (`expected None but got Some (Point P384 ...)`). |
| `mulAdd` by group identity over full-size scalars (a pattern of the curve's byte length, different per curve): `a G + b G = (a + b) G` and equals `add (a G) (b G)` (`Q = P`), `a G + b (-G) = (a + n - b mod n) G` (`Q = -P`), `a = b` gives `2 a G`, `a G + (n - a mod n) G` is `None`, scalars of `a + n` and `b + 2n` equal the scalars below `n`, a 1000-bit scalar equals its value mod `n` (the reduction done by `refnum.divMod`), and a full-size product is a point. | `xcrypto/test/ec_test.mdk`, the test "mulAdd by identity over full-size scalars: Q = P, Q = -P, aP = -bQ, scalars >= n, a 1000-bit scalar" | E-M1 (`P = Q` gives infinity), the `Q = P` rows `aG + bG = (a + b) G`: red. E-M3, the same rows: red. E-M2: red (`a full-size product is a point: expected values to differ but both were None`). A full-size scalar is not checked against the reference, which costs about 10 s a multiplication at P-256 (see "What is not claimed"). |
| `mulAdd` reduces its scalars modulo `n` first: a scalar of 10^5 bits costs under 4 times a scalar of 256 bits (the fastest of five runs each). | `xcrypto/test/ec_test.mdk`, the test "mulAdd reduces its scalars: a 10^5-bit scalar costs under 4 times a 256-bit one" | E-M8, the scalars not reduced (`modulo k.n a` and `modulo k.n b` written `a` and `b`) with the scalar bytes taken as wide as the 10^5-bit scalar, input the 10^5-bit scalar: red (`expected 16.652953105978668 < 0.1960258837789297`, about 16.7 s against 0.05 s, a ratio near 340). With the bytes left at the curve's width the unreduced scalar reaches `coordinateBytes`, and the row errors on its panic (`vartime.ec: a coordinate or scalar is not below p or n`). Unmutated, the ratio was 0.85, 1.21 and 0.99 in three runs of a built probe, so the bound of 4 separates the two. The row is a ratio on one machine and holds no absolute time. |
| The constants agree with each other: `p` equals its formula in powers of two (the module's `-G` is `(gx, p - gy)`), `G` and `(0, y0)` are accepted (the module's `b` equals the one the reference derives from `G`, and `y0^2 = b`), `(n - 1) G = -G` and `(n - 1) G + G` is `None`, and `coordinateLength` is 32 and 48. Nothing here types a constant. That `n` has `8 coordinateLength` bits and that `coordinateLength` holds `p` are asserted by the same tests and are not claimed (see "What is not claimed"). | `xcrypto/test/ec_test.mdk`, the tests "the constants: p by its formula, b from G a square, G and -G accepted, (n - 1) G = -G, n G at infinity" and "coordinateLength is 32 and 48, the byte length of p", and the domain row `(n - 1, 0)` | E-M7, `G`'s `y` with its low bit flipped, P-256 or P-384: 4 of 11 pass, `G` is refused by `pointFromSec1` (`expected Ok but got Err (the point is not on P-256)`) and so is `(0, y0)`, built from a `b` derived from the mutated `G`. E-M7, `n`'s low bit flipped, P-256 or P-384: 8 of 11 pass; red are `(n - 1) G = -G` (`expected Some ... but got Some (Point P256 <other>)`), the domain row `(n - 1, 0) is -P` and the full-size `Q = P, a = b` identity. The row `n G` is `None` stays green under the `n` mutant, because `n'G` reduces to `0 G`: `mulAdd` alone cannot see `n`, and the `(n - 1) G` rows are the ones that do. `coordinateLength` written `len + 1` or `len - 1`: "coordinateLength is 32 and 48" goes red (`expected [32, 48] but got [33, 49]`, and `... [31, 47]`). |
| `negate (negate q)` is `q`, `pointToSec1` round trips through `pointFromSec1`, and `pointCurve` names the curve, for `G`, `-G`, `(0, y0)` and `-(0, y0)` on each curve. | `xcrypto/test/ec_test.mdk`, the test "negate twice is the point; pointToSec1 round-trips; pointCurve names the curve" | `pointToSec1` writing the first byte 5 in place of 4 (E-M10): that test goes red (`pointFromSec1 (pointToSec1 q) = Ok q: expected [Ok (Point P256 ...`), and so do the tests that decode what the module encodes. `negate` writing `y - 1` in place of `p - y`, so that it is not an involution: that test goes red (`negate (negate q) = q: expected [Point P256 ...`). `pointCurve` returning `P256` for every point: red (`pointCurve: expected [P384, P384, P384, P384] but got [P256, P256, P256, P256]`). `negate` returning its argument is an involution, so this test stays green under it; it is red in five other tests of `ec_test.mdk` (6 of 11 pass), which hold that `negate` is `-P`. |
| `signatureFromDer` reads `SEQUENCE { INTEGER, INTEGER }` in DER and refuses each rule's breach with the `Refusal` the test pins: a one-byte `r` and `s`, a needed leading `00`, zeros and the long forms are read; an empty input, a first byte other than `30`, a bare tag and a tag other than `02` are `TooShort` or `WrongByte`; a SEQUENCE length that disagrees with the input, and bytes after the SEQUENCE, are `WrongLength`; a byte after the second INTEGER and a third element are `NotDer "bytes after the second INTEGER"`; the indefinite `80`, a long-form length with a leading zero byte, one below 128, and a long-form length cut short are refused; an empty INTEGER, a negative INTEGER, a redundant leading `00` and an INTEGER past the input are refused. Two of the refusals read as English where their nouns come from a template: the input that ends where the tag of `s` was due (`... holds at least 1 byte, not 0`) and 127 length bytes in an input of 300 (`... 127 is outside 1 to 2`). | `xcrypto/test/ecdsa_der_test.mdk`, the tests "a valid encoding is read: one-byte r and s, a needed leading 00, zeros, and long forms", "the tag and the end of the input: empty, not 30, a bare tag, a tag other than 02", "the SEQUENCE length is the bytes that follow: more, fewer, and bytes after the SEQUENCE", "bytes after the second INTEGER inside the SEQUENCE: one byte, and a third element", "a length field in the BER forms is refused: indefinite, a leading zero byte, below 128, cut short" "an INTEGER holds a content: not empty, not negative, no redundant leading 00, inside the input" and "the two refusals that took their words from a template read as English" | The two refusals that read as English: `bytesOf` written `"\{n} bytes"` with no singular (`holds at least 1 bytes, not 0`): the template test goes red (`expected Err "...holds at least 1 byte, not 0" but got Err "...holds at least 1 bytes, not 0"`). The `OutOfRange` text with `lo` and `hi` swapped: red (`127 length bytes, in an input of 300: expected Err "...127 is outside 1 to 2" but got ...`). Each control below also reds the vendored refusal count. D-M1, bytes after the SEQUENCE and after the second INTEGER ignored (both length comparisons made `>`), input one trailing byte: red; newly read vendored tcIds 11, 23, 25, 26, 47, 55 to 59, 62 and 117. D-M2, a redundant leading `00` accepted, input `r = 00 05`: red; newly read 84 and 128. D-M3, a negative INTEGER read as unsigned, input `r = 80 ...`: red; 26 of the 35 negative cases are newly read, `tcId 6` (`MissingZero`) among them. D-M4, a long-form length not required minimal (the leading-zero and below-128 checks removed), input `81 00` and `82 00 06`: red; newly read 8, 67 and 114, while 9, 68 and 115 stay refused by a second rule of the reader (the length they name does not equal the bytes that follow), so only the constructed rows hold the leading-zero rule beyond the vendored count. D-M5, the SEQUENCE length not compared with the input, input a length 7 over 6 bytes: red; newly read 10 and 11 only (12 to 18 stay refused by the length-byte bound, 23, 25 and 26 by other rules). D-M6, the indefinite `80` read as "to the end", input `80` on the SEQUENCE with `00 00` after the INTEGERs: red; newly read 20 and 126, while `tcId 48` stays refused because its end-of-contents octets are bytes after the second INTEGER. |
| A length field longer than the input could hold is refused as `OutOfRange` before it becomes an `Int`: lengths of 2^31 - 1 up to 2^64 - 1 on the SEQUENCE and on an INTEGER, and of 127 length bytes, are each a `Refusal` and no panic; the bound follows the input (two length bytes are read in 304 bytes, three are refused); a 1 MiB INTEGER is read. | `xcrypto/test/ecdsa_der_test.mdk`, the tests "a length field longer than the input could hold is refused before it becomes an Int", "the bound follows the input: two length bytes read in 304 bytes, three refused" and "a 1 MiB signature: an INTEGER of 1 MiB is read, and a length of 2^31 - 1 or 2^64 - 1 is refused" | D-M7, the check on the number of length bytes removed, so the bytes are accumulated as `acc * 256 + byte`: red as a panic (`E-INT-OVERFLOW`, `72057594037927936 * 256 overflows Int`), on each of the vendored tcIds 13, 18, 72 and 77 run alone; in the test file 2 of 14 pass and 12 error, because a panic aborts the native run at the first panicking row. |
| The reader refuses signatures of each ECDSA suite in the 21 classes of its own that the test pins by count, every one `invalid`, and reads every `valid` one: the 21 counts sum to the 219 refusals of a suite (the test computes the sum and types no 219), and the number read is the suite row's count of `valid` cases. Four classes (negative INTEGERs, bytes after the second INTEGER, indefinite lengths, and a tag other than `02` where an INTEGER is due, which adds four of the reader's classes) equal the figures of an independent strict reader. The class counts are typed: the vendored data's census. | `xcrypto/test/ecdsa_der_test.mdk`, the tests "ecdsa_secp256r1_sha256_test.json: the refusals fall in the counted classes, every one is invalid, all the valid ones are read", "ecdsa_secp384r1_sha384_test.json: the refusals fall in the counted classes, every one is invalid, all the valid ones are read" and "the classes that line up with the census's strict reader have its figures" | each of D-M1 to D-M7 above moves the counts; D-M4 moves the total of refusals to 216. One entry of the class table changed (`an empty INTEGER` 2 to 3): both suite tests go red (12 of 14 pass). |
| `signatureFromDer` takes linear time: the fastest of ten runs on a 1 MiB signature costs under 10 times the fastest of ten on 256 KiB (a linear reader costs about 4 times as much). The test holds no absolute time. | `xcrypto/test/ecdsa_der_test.mdk`, the test "signatureFromDer takes linear time: 1 MiB costs under 10 times 256 KiB" | a copy of the rest of the input per 64 bytes of an INTEGER's content in `readInteger` (`B.drop` in a check over `[0..=len / 64]`): red (`expected 0.686 < 0.340`, a ratio of 20 in one run), and in 6 other runs, ratios of 13 to 16. A `B.drop` per element is not seen red (see "What is not claimed"). |
| `verifyEcdsa` agrees with both vendored suites: every `valid` case verifies and every `invalid` case does not, with 0 `acceptable` cases; the counts by verdict and by each of the 17 flags are asserted per suite from one `SuiteRow`, typed in `testkit/wycheproof.mdk` and shared with `ecdsa_der_test.mdk`, the sum of the rows is compared with the loaded cases, a vendored `ecdsa_` file without a row and a row without a file fail, and every group is asserted to name `secp256r1` with SHA-256 or `secp384r1` with SHA-384. A verifier that refuses everything has a finding for each `valid` case, and one that accepts everything for each `invalid` one. | `xcrypto/test/ecdsa_vectors_test.mdk`, the tests "ecdsa_secp256r1_sha256_test.json: valid verify, invalid do not, every group is secp256r1 with SHA-256", "ecdsa_secp384r1_sha384_test.json: valid verify, invalid do not, every group is secp384r1 with SHA-384", "the suites together: the sum of the suite rows by verdict, and a row for every vendored suite" and "a verifier that refuses every signature, or accepts every one, is found by the grading" | V-M1, `r` reduced mod `n` in place of refused: red on exactly P-256 tcIds 152, 154, 351, 363 and 477 and P-384 tcIds 152, 154, 383, 393 and 497 (`a signature graded Invalid (...) is accepted`). V-M2, `s >= n` not refused: red on exactly P-256 `tcId 364` and P-384 `tcId 394`. V-M3, `x(R)` compared with `r` without the reduction mod `n`: red on exactly P-256 tcIds 350 and 479 and P-384 tcIds 382 and 499 (`a valid signature is refused`). V-M4, the hash swapped (P-256 with SHA-384, P-384 with SHA-256): every `valid` case of both suites is refused. V-M5, `r >= 1` and `s >= 1` dropped together with an infinity read as `x = 0`: red on `tcId 168` of both suites and nothing else. V-M6, the DER reader lenient (D-M1): red on exactly tcIds 11, 23, 25, 26, 47, 55 to 59 and 62 of both suites; `tcId 117`, which D-M1 reads, stays refused at the verdict level (see "What is not claimed"). |
| The domain rows of `verifyEcdsa`, from `tcId 1` of each suite (an empty message): the case, its re-encoding and its high-`s` twin `(r, n - s)` re-encoded verify; `(s, r)`, `(r + n, s)`, `(r, s + n)`, `(n - r, s)`, `(0, s)`, `(r, 0)`, `(n, s)` and one trailing byte are refused; the signature under the other suite's key, under `G`, under `-Q`, over the message `00` and over a 1 MiB message is refused, and the other suite's own signature over its own message verifies. | `xcrypto/test/ecdsa_vectors_test.mdk`, the tests "tcId 1 verifies, and so does its high-s twin (r, n - s) re-encoded as strict DER", "signatures that do not verify: swapped, out of range, zero, one trailing byte" and "the signature does not verify under the other suite's key, under G or under -Q, or over another message" | V-M2, input `(r, s + n)`: red (`expected False but got True`). V-M1, input `(r + n, s)`: red. V-M6, input one trailing byte: red. V-M4: the `tcId 1` row and the other suite's own signature go red. |
| The ECDSA group reader: `ecKeyParts` reads a group's curve name and its `uncompressed` point (not `wx` and `wy`, whose hex carries a leading `00` or is short) from the nested `publicKey`, and is an `Err` naming a missing key, curve or point and a malformed hex. `expectRows` passes rows that pass, and fails on a failing row and on an empty list. The DER builder (`bytesOf`, `lenField`, `tlv`, `integerOf`, `seqOf`, `sigOf`, `asBytes`) writes minimal length fields, a SEQUENCE of two INTEGERs and bytes. The loader still imports no verifier. | `xcrypto/testkit/wycheproof_test.mdk`, the tests "ecKeyParts reads the curve and the uncompressed point, not wx and wy", "ecKeyParts: a missing key, curve or point and a malformed hex are an Err naming them", "expectRows passes rows that pass, and fails on a failing row or on none" and "the DER builder: minimal length fields, a SEQUENCE of two INTEGERs, bytes" | `ecKeyParts` reading `wx` in place of `uncompressed` (input a group whose `wx` differs): both reader tests go red (`expected Ok [("secp256r1", [4, 170, 187])] but got Ok [("secp256r1", [0, 255])]`), and `ecdsa_vectors_test.mdk` with them (`a P-256 point holds 65 bytes, not 32`). `expectRows rs = expectEach rs`, the non-empty guard removed, input an empty list: the `expectRows` test goes red (`expected ["Pass", "Fail", "Fail"] but got ["Pass", "Fail", "Pass"]`). `lenField` writing `129 + length bs` for the long form: the builder test goes red (`expected [129, 128] but got [130, 128]`); `seqOf` tagged `0x31`: red (`expected [48, 6, 2, 1, 5, 2, 1, 7] but got [49, 6, ...]`). |
| An `r` or an `s` that is an INTEGER of 512 KiB is refused, and the fastest of ten runs costs under 10 times that of an INTEGER of 128 KiB, on each curve's sample key (a linear reader costs about 4 times as much, a quadratic one 16); the four answers are `False`, so no side is a no-op. The row does not hold the order of the checks. | `xcrypto/test/ecdsa_vectors_test.mdk`, the test "an r or s of 512 KiB is refused in linear time: 512 KiB costs under 10 times 128 KiB" | in `readInteger` of `vartime/ecdsa_der.mdk`, a copy of the rest of the input per 64 bytes of the INTEGER's content (`all (k => B.length (B.drop (start + 64 * k) sig) >= 0) [0..=len / 64]` before the read): red in each of three runs (`expected 0.1485022739507258 < 0.11436828877776861`, `0.13741014385595918 < 0.12542160227894783`, `0.1676930389367044 < 0.11542763561010361`, all on the `r` ratio), and, applied to `s` only, red on the `s` ratio (`expected 0.14230797812342644 < 0.09699936956167221`). A `B.drop` per element is two linear copies and is not seen red (see "What is not claimed"). |
| An `r` of 512 KiB, as strict DER, is refused in less time than one in-range verify on the same P-384 key (the fastest of ten runs each), and the row asserts the answers `[True, False]`, so neither side is a no-op: the range check precedes the point multiplication (`mulAdd`), the dominant cost of a verify. It does not hold that the range check precedes the digest or the `modPow`. | `xcrypto/test/ecdsa_vectors_test.mdk`, the test "an r of 512 KiB is refused in less time than an in-range verify on the same P-384 key" | `verifyEcdsa` written `equationHolds key msg r s && inRange n r && inRange n s` (the range checks after the equation): red (`expected 0.20981396874412894 < 0.1507980008609593`, a refusal of 0.21 s against a verify of 0.15 s), and no other test of the file (8 of 9 pass). The range check on `r` placed after the digest and the `modPow` and before `mulAdd` (dropped from `verifyEcdsa`'s conjunction): the row stays green (9 of 9), which is the row's limit. |
| `testkit/timing.mdk`: `faster` takes the run with fewer seconds and the first of two equal ones; `bestOf n run` calls `run` `n` times (once when `n` is below 1) and returns the least time with the result of that run, so a thunk's answer can be asserted beside its time; a computation a million times larger reads slower; `timed` returns the thunk's result with a time that is not negative. | `xcrypto/testkit/timing_test.mdk`, the five tests "faster picks the smaller time, and the first of two equal times", "bestOf runs the thunk n times, and once when n is below 1", "bestOf returns the minimum: the result of the quickest of three runs", "a computation a million times larger reads slower" and "timed returns the thunk's result with a time that is not negative" | `bestOf` stopping at `n <= 0` in place of `n <= 1` (one run more): the call-count test goes red (`expected [5, 1, 1] but got [6, 2, 1]`); at `n <= 2` (one fewer): red (`expected [5, 1, 1] but got [4, 1, 1]`). `faster` returning the larger time: two of five go red (the `faster` test and the minimum test, 3 of 5 pass), and the scaling rows of `ecdsa_der_test.mdk`, `sha512_vectors_test.mdk`, `ecdsa_vectors_test.mdk` and `ec_test.mdk` stay green, which is the limit of those rows (see "What is not claimed"). `timed` taking its time before it runs the thunk, so that it measures nothing: two of five go red (the minimum test and "a computation a million times larger reads slower", `expected 4.0046870708465576e-08 < 2.9802322387695312e-08`), while the four scaling rows compare two readings of nearly zero and pass or fail by chance (the linear row of `ecdsa_vectors_test.mdk` was red in one run of this mutant and green in another). `let result = run ()` moved before `let t0 = monotonic ()`: no test goes red (see "What is not claimed"). |
| `lib/field_p256.mdk`: `add`, `sub`, `mul`, `square`, `invert` and `fromBytes` equal `testkit.refnum`'s whole-number reference over the edges (0, 1, p - 1, p - 2, 2^255, 2^224, 2^96 plus and minus 1, (p - 1) / 2), values in [p, 2^256) and a grid of patterns; products, sums, differences, an inverse and a reduction equal pure-Python integers (the command is in the test's header); `invert` of every non-zero x times x is one and `invert` of every encoding of zero is zero; `select` takes its first element for a low mask bit of 1 and `isZero` is 1 for every encoding of zero. No test asserts the bound of the column sums that the module doc derives. | `xcrypto/test/field_p256_test.mdk`, the tests "every input class is held: the edges, values past p and the grid", "toBytes of fromBytes is the value modulo p, below p and in [p, 2^256)", "add, sub and mul equal the reference over every pair of edges and patterns", "add, sub and mul equal the reference over values past p", "square and invert equal the reference over the edges, past p and the grid", "invert x * x is one for every non-zero x", "invert of zero is zero, for each encoding of zero", "products, sums, differences, an inverse and a reduction equal pure-Python values", "select takes the first element for a low bit of 1 and the second for 0" and "isZero is 1 for every encoding of zero and 0 for the other elements" | a wrong limb of p (`prime8 = 0xffffff` made `0xfffffe`): `5/16 passed`, the Python row naming `"x * y", "x + y", "x - y", "1 / x", "2^256 - 1 mod p"`. `isZero` ending in `U64.shiftRight acc 63`: `expected [1, 1, 1, 1, 1] but got [0, 0, 0, 0, 0]`. `select` blending by the whole mask: `expected [] but got ["mask 18446744073709551615", "mask 536870911", "mask 2", "mask 18446744073709551614"]`. The bound: not mutated. |
| `Fe256` has no `Eq`, `Debug`, `Display`, `Hashable`, `Num` or `Ord`, and the module has no `impl` and no `deriving`; `tableFree` finds nothing in `lib/field_p256.mdk` and finds a read of a two-entry table at the mask bit in a mutant of `select`. | `xcrypto/test/field_p256_test.mdk`, the tests "lib/field_p256.mdk has no impl and no deriving", "must-refuse: ==, debug, interpolation, hash, + and < of an Fe256 fail medaka check", "the table-free rule finds nothing in lib/field_p256.mdk" and "the table-free rule refuses select by a two-entry table read at the mask bit" | the mutant of `select` is the control of the last test (`Ok ["select: an index at a computed position"]`); the must-refuse fixture's honest-use and given-the-impls arms. |
| Constant time, `FieldP256`: every export (`fromBytes`, `toBytes`, `add`, `sub`, `mul`, `square`, `invert`, `select` and `isZero`) over tainted elements and masks has no finding at `-O0` or `-O2`; every `taint` line is non-zero; `gc 0`; the declassified outputs equal the library's; the `isZero` verdict lines are `out zero.none 1` and `out zero.low 0`. Audited: `lib.field_p256`, `lib.words`, `u32`, never `u64`. `zero` and `one` are constants, which the audit does not enter. | `xcrypto/test/constant_time_p256_test.mdk`, the test "FieldP256: every export over tainted elements and masks is clean at O0 and O2" | `select` made a branch on the mask bit in the real module: `O0: Conditional jump or move depends on uninitialised value(s) in audited lib.field_p256.select, stack lib.field_p256.select < mdk_program_main`. The three mutants below. |
| Constant time, `FieldP256` mutants: the conditional subtraction by an `if` on the borrow is red at `-O0`; `U64.addCarry` in the carry chain of `add` is red at `-O0` and `-O2`; `invert` returning early on zero is red at `-O0`. | `xcrypto/test/constant_time_p256_test.mdk`, the tests "FieldP256 mutant: the conditional subtraction by an if on the borrow is red at O0", "FieldP256 mutant: U64.addCarry in the carry chain of add is red at O0 and O2" and "FieldP256 mutant: invert returning early on zero is red at O0" | each passes only when its audit is red, and `replaceOnce` fails a mutant whose target text is missing. The first lines: `O0: ... in audited lib.field_p256.belowP, stack lib.field_p256.belowP < lib.field_p256.toBytes < mdk_program_main`; `O0: ... in audited lib.field_p256.add, stack u64.bit < lib.field_p256.add < mdk_program_main`; `O0: ... in audited lib.field_p256.invert, stack lib.field_p256.invert < mdk_program_main`. The `-O2` text of the `addCarry` mutant was not printed; the test's needles are `["O2:", "lib.field_p256.add"]`. |
| `lib/p256.mdk`: `publicKey`, `scalarMult` and `sharedSecret` equal `vartime/ec.mdk`'s k G and k Q over a grid (scalars 1, 2, 3, n - 1, n - 2, 2^255, n and above, 0 and patterns; points G, 2G, -G, (0, the root of b) and multiples); two sides of an exchange agree; a public key, a shared secret and the root of b equal pure-Python integers; 0 and n give the point at infinity and `Err SharedPointAtInfinity`. `publicKey` costs under ten times X25519's `publicKey` in one process. | `xcrypto/test/p256_test.mdk`, the tests "the grid holds scalars from n up, a zero and points", "publicKey equals vartime.ec's k G over the grid's scalars", "scalarMult and sharedSecret equal vartime.ec's k Q over every scalar and point of the grid", "two sides of an exchange compute the same shared secret", "a public key, a shared secret and sqrt b equal pure-Python values", "the shared point at infinity displays as such" and "publicKey costs under ten times x25519's publicKey in the same process" | the third product of the addition made `F.add u u`: `p256_test: 10/16 passed`, the findings naming `2 G`, `3 G`, `n-1 G`. `topBit = 255` made `254`: the grid, the Python row and both Wycheproof rows red. The infinity check made `== 2`: `0 * G: infinity was not refused`, `0 * 2G: ...`, `n * G: ...`. The timing row: not mutated. |
| `lib/p256.mdk`: `publicKeyFromBytes` refuses, in order, a length other than 65, a first byte other than 04, an X or a Y not below p and a point off the curve, each beside its accepted counterpart, with the verdict and text of `vartime.ec.pointFromSec1`; `publicKeyBytes` gives back the 65 bytes of a point it accepted; a private key is 32 bytes and no other length; `scalarCheck` is 1 for 1 and n - 1 and 0 for 0, n, n + 1 and 2^256 - 1. | `xcrypto/test/p256_test.mdk`, the tests "publicKeyFromBytes refuses each point class in order and accepts its counterparts", "publicKeyFromBytes answers every validation row as vartime.ec's pointFromSec1 does", "publicKeyBytes gives back the 65 bytes of an accepted point", "a private key of 32 bytes is the only one accepted" and "scalarCheck is 1 for 1 and n - 1 and 0 for 0, n, n + 1 and 2^256 - 1" | the X range check removed: the rows `X = p` and `X = p, Y = sqrt b` and both Wycheproof rows red. The curve equation removed: `expected Ok [330, 1, 24] but got Ok [330, 1, 15]`. `scalarCheck` ignoring the zero key: `expected [Ok 1, Ok 1, Ok 1, Ok 0, Ok 0, Ok 0, Ok 0] but got [Ok 1, Ok 1, Ok 1, Ok 1, Ok 0, Ok 0, Ok 0]`. |
| `lib/p256.mdk` against the two ECDH files of Wycheproof: of `ecdh_secp256r1_ecpoint_test.json` every `valid` case (330) gives the file's shared secret, and the one `acceptable` case (a compressed public) and every `invalid` case (24) is refused by `publicKeyFromBytes`; of `ecdh_secp256r1_test.json` the 349 cases whose public is the plain named-curve prefix and a 65-byte point are graded the same way (330, 1 and 18) and the 263 whose public is another `SubjectPublicKeyInfo` are counted and not graded. No P-256 result disagreed with `vartime/ec.mdk` or with a `valid` case. | `xcrypto/test/p256_test.mdk`, the tests "every case of ecdh_secp256r1_ecpoint_test.json is graded: valid agreed, acceptable and invalid refused" and "the plain-prefix cases of ecdh_secp256r1_test.json are graded on their point, the rest counted as not graded" | the curve-equation mutant above (`Ok [330, 1, 24]` against `Ok [330, 1, 15]`); the other mutants of the curve row. |
| `lib/p256.mdk` and `lib/key_share.mdk` have no table (`tableFree` finds nothing); `PrivateKey`, `PublicKey` and `SharedPoint` of `lib/p256.mdk`, and `KeyShare`, `PeerShare` and `SharedSecret` of `lib/key_share.mdk`, have no `Eq`, `Debug`, `Display`, `Hashable`, `Num` or `Ord` (the missing impl is named, and the same uses check clean once the copy has the impls). | `xcrypto/test/p256_test.mdk`, the tests "the table-free rule finds nothing in lib/p256.mdk" and "must-refuse: ==, debug, interpolation, hash, + and < of a PrivateKey, a PublicKey and a SharedPoint fail medaka check"; `xcrypto/test/key_share_test.mdk`, the tests "the table-free rule finds nothing in lib/key_share.mdk" and "must-refuse: ==, debug, interpolation, hash, + and < of a KeyShare, a PeerShare and a SharedSecret fail medaka check" | the fixtures' honest-use and given-the-impls arms; no `impl` was added to a real module to see a test red. |
| Constant time, `P256`: `publicKey`, `scalarMult`, `sharedPointX`, `infinityCheck` and `scalarCheck` over tainted keys have no finding at `-O0` or `-O2`; every `taint` line is non-zero; `gc 0`; the outputs and verdict bits equal the curve's own answers (`inf.G`, `inf.2G`, `inf.-G` and the root 0, `inf.n` 1, `range.0` 0, `range.1` 1, `range.n-1` 1, `range.n` 0). Audited: `lib.p256`, `lib.field_p256`, `lib.words`, `u32`. `sharedSecret`, which branches on the infinity bit, is not called by the probe. | `xcrypto/test/constant_time_p256_test.mdk`, the test "P256: publicKey, scalarMult, sharedPointX, infinityCheck and scalarCheck over tainted keys are clean at O0 and O2" | a branch on a step of `scalarCheck` in the real module: `O0: Conditional jump or move depends on uninitialised value(s) in audited lambda<lib.p256>.7, stack lambda<lib.p256>.7 < impl List.fold < lib.p256.scalarCheck < ...`. |
| Constant time, `P256` mutants: the ladder step choosing by an `if` on the scalar bit, the step reading a two-element array at the scalar bit and the addition returning early when Z is zero are each red at `-O0` and `-O2`. | `xcrypto/test/constant_time_p256_test.mdk`, the tests "P256 mutant: the step choosing by an if on the scalar bit is red at O0 and O2", "P256 mutant: the step reading a two-element array at the scalar bit is red at O0 and O2" and "P256 mutant: the addition returning early when Z is zero is red at O0 and O2" | the first `-O0` lines: `... in audited lib.p256.ladderStep, stack lib.p256.ladderStep < impl List.fold < lib.p256.publicKey < mdk_program_main`; `... in audited lib.p256.publicKey, stack core.arrayIndexAt < impl List.fold < lib.p256.publicKey < mdk_program_main`; `... in audited lib.p256.pointAdd, stack lib.p256.pointAdd < lib.p256.ladderStep < impl List.fold < lib.p256.publicKey < mdk_program_main`. The `-O2` texts were not printed; the needles are `["O2:", "lib.p256"]`. |
| `lib/key_share.mdk`: `agree` of two shares of one group equals the group module's own shared secret, both ways, for each group; `publicShare` is the module's own public key (32 bytes for X25519, 65 bytes, 04 first, for P-256); `shareGroup` names the group; `shared` is the secret `agree` accepts and `sharedCheck` is 1 for it; `keyShareOf` for P-256 keeps the first candidate in [1, n - 1], skips a zero or an n, never reads the second when the first is in range, refuses two out of range as `candidatesRefused` and a length other than 64, and for X25519 takes 32 bytes and no other length; `peerShareOf` refuses each class of invalid P-256 point and an X25519 share of a length other than 32 and accepts G; `agree` refuses an X25519 peer that makes the secret all zero (`sharedCheck` 0) and accepts a usable one, and refuses a key share and a peer share of two groups (`GroupMismatch`, `sharedCheck` 0, `shared` does not panic). | `xcrypto/test/key_share_test.mdk`, the tests "agree over X25519 equals lib.x25519's sharedSecret, both ways", "agree over P-256 equals lib.p256's sharedSecret of the first candidate, both ways", "publicShare is the module's own public key: 32 bytes for X25519, 04 and 64 for P-256", "shareGroup names the group a share was made for", "shared is the secret agree accepts, and sharedCheck is 1 for it", "keyShareOf P-256 keeps the first candidate in range, skipping zero and n, and never the second when the first is in range", "keyShareOf P-256 refuses two candidates out of range, with a text that counts the candidates in range, and a length other than 64", "keyShareOf X25519 takes 32 bytes and refuses every other length, as lib.x25519 does", "peerShareOf X25519 takes 32 bytes and refuses every other length", "peerShareOf P-256 refuses each class of invalid point and accepts G", "agree refuses an X25519 peer that makes the secret all zero, its sharedCheck is 0, and a usable peer is accepted" and "a key share and a peer share of two groups give no secret: agree refuses, shared does not panic and sharedCheck is 0" | `sharedCheck NoSecret = 0` made `1`: `expected Ok (Err (GroupMismatch "X25519" "P-256"), ..., 0, 0, ...) but got Ok (Ok (), Ok (), 1, 1, ...)`. `agree` made `if True`: `expected Ok (Err ZeroSharedSecret, 0) but got Ok (Ok (), 0)`. The X25519 arm of `sharedCheck` made `1`: the same line. The first-candidate rule replaced by the second: `4fbd33...` against `66ff2b...` and two more rows red. `candidatesRefused`'s text changed back: `expected "the count of nonzero P-256 private key candidates below the group order 0 is outside 1 to 2" but got "the number of P-256 private key candidates in range 0 is outside 1 to 2"`. `sharedPointX` returning its bytes rotated: `p256_test` `1 * G: sharedPointX differs from sharedSecret's bytes`. |
| Constant time, `Derive` and `Prf` over a `SharedSecret`: the `Derive` row's probe runs `shared` of each group into `extractShared` and the `Prf` row's probe runs `shared` into `masterSecret`, the secret of an X25519 key share made from tainted bytes, with no finding at `-O0` or `-O2` (the P-256 arm of both runs over public bytes: in the `Derive` probe the taint comes from the salt alone, and in the `Prf` probe a verdict against Python's bytes has no taint line; the arm under a tainted key is held by the `P256` row). `extractShared` and `masterSecret` return no `Result` and branch on nothing. | `xcrypto/test/constant_time_derive_test.mdk`, the test "Derive: the expanders, recordNonce, mac, the verdicts and extractWith over tainted secrets are clean at O0 and O2"; `xcrypto/test/constant_time_prf_test.mdk`, the test "Prf: the master secret, the key block, the verify data and the verdicts over a tainted shared secret are clean at O0 and O2" | a branch on a secret in `shared` (`if (B.toArray r)[0] > 100 then X25519Secret r else X25519Secret r`): `O0: ... in audited lib.key_share.shared, stack lib.key_share.shared < derive_probe.runShared < core.each`. `masterSecret` re-deciding on a byte of the secret: `O0: ... in audited lib.prf.masterSecret, stack lib.prf.masterSecret < prf_probe.runMaster`. `sharedCheck` written `1 - zeroCheck b` was red at `-O0` in `lib.key_share.sharedCheck`, which is why it is `bitXor 1 (...)`. |
| `aes_gcm_test.json`, `ecdh_secp256r1_ecpoint_test.json` and `ecdh_secp256r1_test.json` of Wycheproof are vendored whole with their `VECTORS.toml` rows, and every case of `aes_gcm_test.json` lands in one class: a 16-byte key and a 12-byte nonce (a `valid` case `seal`s to the file's ciphertext and tag and `open`s back to the message; an `invalid` one, all ModifiedTag, is refused by `open`: 40 and 27 cases), a 16-byte key and another nonce length (refused by `gcmNonceFromBytes`: 39 and 2) and a 24- or 32-byte key (refused by `gcmKeyFromBytes`: 150 and 58). The class counts were read off the file by a script that is not committed; the test counts each cell from the file by the lengths of its cases and requires it non-empty and equal to the grading's. A duplicate `tcId` is not refused by the loader: the testkit test holds that ids are unique in every vendored suite. | `xcrypto/test/aes_gcm_wycheproof_test.mdk`, the test "every case of aes_gcm_test.json is classed once, and each graded cell holds at least one case, the number the lengths of its cases give"; `xcrypto/test/vector_provenance_test.mdk`, the tests "real tree: every vendored file is its ledger row, no findings" and "control (a): one byte changed in the copy"; `xcrypto/testkit/wycheproof_test.mdk`, the test "real tree: tcIds are unique within every suite" | one byte of `aes_gcm_test.json` flipped: `sha256 is fe04cf05c15f..., the ledger says 985e5ecc172e...`. One digit of the ciphertext of `tcId 1`: `tcId 1: seal differs from ct ++ tag` and `tcId 1: open of ct ++ tag is not msg`. `tcId 68` moved to a 12-byte nonce: `tcId 68: seal differs from ct ++ tag`. A loader that drops every `invalid` case: `key 24 or 32 bytes, Invalid: member 1 of 2: expected 0 > 0`. The duplicate-`tcId` test: not mutated. |

## What is not claimed

- **Constant time, or any timing property, of any primitive beyond the
  audit's run.** The `HKDF`, `Words`, `ChaCha20`, `Poly1305`, `AEAD`, `AES`,
  `AES-GCM`, `Field25519`, `X25519`, `Derive` and `Prf` rows hold that the harness found
  nothing for their probes' inputs and length classes (the `Derive` row's are
  `info` of 0, 13, 49 and 55 bytes, five sequence numbers, messages of 0, 32
  and 64 bytes and one ladder; the `Prf` row's are in "The TLS 1.2 PRF"; the
  `AES` and `AES-GCM` rows' are in "AES-128-GCM", and no input of 2^14 bytes, the size of a record, was audited); the X25519 claim is for one private key
  and the five classes of public `u` its probe runs (below `p`, bit 255 set,
  all ones, 0 and 1), and the field's for the encodings its probe taints, not
  for every element. Nothing here measures time. The contract is design
  § 6 and "Constant time" above, and the limits of the audit harness are listed
  there under "What the harness does not prove": native engine only, the
  receipt's toolchain, the collector held off, a non-LTO link, `cmov` accepted
  at `-O2`, division judged in the IR closure of direct calls and by its
  divisor, secret `Bytes` outputs carrying `Eq`, and the rest of that list.
- **That the HKDF probe observes SHA-256's two-block padding branch.** The
  probe's messages have a tail of 56 to 63 bytes by the arithmetic on their
  lengths, which a test holds. No test observes `padLength` taking its second
  arm. A coverage run over `stdlib/crypto/sha256.mdk` would hold it.
- **That no secret reaches a division.** The harness judges the divisor, not a
  secret dividend over a literal divisor (see "What the harness does not
  prove"). No `lib/` module divides a secret, by the
  `grep` under "The contract", which is a reading of the source and not a test.
  A control that holds it needs taint at the instruction, which neither the
  kept IR nor memcheck gives.
- **That `U32.toBytesLE`, `toBytesBE`, `fromBytesLE` and `fromBytesBE` fail the
  audit.** Measured once in a scratch copy of the `ChaCha20` and `Words` rows
  that called them (the BE forms were not run), and held by no committed test,
  because `lib/` does not call them. A test that holds it would keep a copy of
  `loadLE` and `storeLE` written with the stdlib calls and expect the audit to
  find them.
- **The security or correctness of any primitive.** HKDF agrees with its 83
  valid vectors and refuses its 3 invalid ones, ChaCha20 and Poly1305 each
  agree with the 256 valid ChaCha20-Poly1305 vectors, the AEAD agrees with
  all 325 of its cases, and X25519 agrees with all 518 of its cases under the
  mapping of "X25519" and with a second implementation on a stride of 144 of
  them, which shows agreement with those vectors, not that the
  implementation is safe. The Poly1305 vectors do not reach the final
  subtraction of `p` or the carry into limb 1; two constructed tests do, for
  chosen keys, and agree with a reference over `testkit.refnum`. The bounds table of
  `lib/poly1305.mdk` is an argument written in a comment: the tests hold that
  those carries and the subtraction are reached and give the reference's tag,
  and do not hold the table's widths. ChaCha20 is not checked by itself against
  RFC 8439 § 2.3.2 or against the 69 invalid cases, which belong to the AEAD.
- **Every output as a secret.** `expand`, `block`, `encrypt`, Poly1305's
  `mac`, `seal`, `open`, `scalarMult`, `sharedSecret` and `derive.mdk`'s `mac`
  return `Bytes`, which carries `Eq`, `Debug` and `Hashable`; a caller can
  compare a tag, a plaintext or a shared secret with `==`. `derive.mdk`'s `mac`
  returns the tag to send; `Bytes ==` stops at the first differing byte
  (`stdlib/bytes.mdk`, `eqGo`), so a tag compared with it is not constant time,
  and a received tag is checked with `macVerify`. `ctr32`, GHASH and
  AES-128-GCM's `seal` return `Bytes` too, and a tag of AES-128-GCM is checked
  by its `open`, not by `==`. Only `Prk`, `Key`,
  `OneTimeKey`, `AeadKey`, `AesKey`, `HashKey`, `GcmKey`, `TrafficKey`,
  `Iv`, `MacKey`, `MasterSecret`, `Fe` and `PrivateKey` are opaque secrets (and
  `Nonce`, `AeadNonce`, `GcmNonce` and `PublicKey`, which are public).
- **That an `impl` for an opaque type cannot exist.** No module of `xcrypto` has
  one (`implFreeIn`; the `tls` types are held only over a scratch copy), but an `impl` written outside `xcrypto` for an opaque
  type type-checks, and `debug` of such a value then type-checks too. It cannot
  reach the type's bytes, because nothing exported gives them back and the
  constructor and fields are out of reach. A committed test holds this for
  `tls/lib`'s `Protection` (`tls/test/record_protection_test.mdk`, "must-refuse
  control"); for `Iv`, `MacKey` and `Prk` it was seen once, by hand, and no test
  holds it.
- **The arms of the key share that no audit holds.** `extractShared` and
  `masterSecret` branch on nothing, and the `Derive` and `Prf` rows run them over
  the secret of an X25519 key share made from tainted bytes. (a)
  `keyShareOf Secp256r1` with a tainted input: it branches on the range verdict
  of a candidate, and the probes call it with public bytes. (b) `agree`: no
  probe calls it, because it is the declassification; `key_share_test.mdk` holds
  it. (c) The P-256 arm of `shared` under a tainted key: held by the `P256`
  row's `scalarMult` over tainted keys and by the arm's one call over public
  values in the `Derive` probe (its taint is the salt's) and the `Prf` probe (a
  verdict against Python's bytes, with no taint line), not by an audit of
  `shared` itself. (d) The arms of `sharedCheck` that give 0 for a P-256 secret
  at infinity and for `NoSecret`: no probe reaches them; the 1 for infinity is
  held by the `P256` row and the mismatch by `key_share_test.mdk`. A product at
  infinity is not reachable through `agree` by this reasoning, which no test
  checks (a key share holds a scalar in [1, n - 1] and a peer share a point of
  order n, the cofactor of SP 800-186 being 1, from memory), so `SharedPointAtInfinity`
  out of `agree` has no row, and `p256_test.mdk` grades it on `lib/p256.mdk`
  alone. `sharedSecretBytes` of `NoSecret` is 32 zero bytes, which `agree`
  never reaches because it refuses first. A review read each arm and found
  constructor dispatch, `bitXor` or the intended declassification branch; that
  reading is not a test.
- **That the TLS 1.2 declassification wrappers are audited.**
  `serverFinishedMatches` and `masterMatches` are the one branch on their
  verdict bit, and no probe calls one. The `Prf` row's mutants show the harness
  sees a secret branch at `-O0` and an early exit at both levels; the audit
  does not prove instruction timing, and operand-dependent latency is outside
  it.
- **That `ivFromBytes` refuses a length of other than 12 bytes.** `lib/prf.mdk`
  calls it on 12-byte fields it cuts itself, and `tls/test/record_protection12_test.mdk`
  on a 12-byte IV; no test gives it another length.
- **The clauses of the TLS 1.2 RFCs.** RFC 5246, RFC 7627, RFC 7905 and RFC 8422
  are not on the machine, so every clause cited in `lib/prf.mdk` or its tests is
  from memory; the agreement is with Python and with OpenSSL 3.5.7, not with the
  text.
- **That the declassification wrappers are audited.** `macVerify`, `prkMatches`
  and `ivMatches` are the one branch on their verdict bit, and no probe calls
  one; that each branches only there is read from the source.
- **That the `Derive` panic-guard mutant tests reachability.** It is red
  whether or not any input meets its constant, because memcheck flags the
  comparison of a tainted byte whatever its outcome; the mutant is a
  secret-compare class, and a guard no input meets is not shown to be missed.
- **That a record layer uses the AEAD and not `lib.chacha20.encrypt`.** `encrypt`
  is exported and does not verify anything. Nothing enforces which module a
  caller imports (see "ChaCha20").
- **Nonce uniqueness or replay protection.** `seal` does not know whether a key
  and nonce were used before. The caller owns that, and a repeated nonce under
  one key breaks the AEAD (see "ChaCha20-Poly1305").
- **That `open`'s branch leaks nothing.** `open` branches once on the verdict
  bit, and a caller sees that branch's outcome by design. The audit does not
  enter `open`, so it holds nothing about it beyond the bit being the only
  thing it branches on, which is read from the source, not tested.
- **That `lib/` is held to more than the checker's rules, the refusal tests and the `HKDF`,
  `Words`, `ChaCha20`, `Poly1305`, `AEAD`, `AES`, `AES-GCM`, `Field25519`, `X25519`, `Derive` and `Prf` rows.**
  The facts the tests hold about `lib/` are the real-tree row, the rows of
  `lib/refusal.mdk`, and the rows of the modules those rows name. The facts
  about `vartime/` are the real-tree row, the closure row and the rows of its
  modules in the ledger.
- **The timing of `U64 *`.** GHASH multiplies secret `U64` words, as
  `lib/poly1305.mdk`, `lib/field25519.mdk` and `lib/field_p256.mdk` do (the
  last with `U64 *`; `mulWide` is not used). That one machine
  multiplication takes a time independent of its operands is assumed by each of
  them and proved by none: the audit finds no branch, address or division that
  depends on a secret, and `u64`'s boxed cell is not audited (below). A GHASH
  whose timing depended on the operands would pass every row of this file.
- **An independent oracle of AES-128-GCM beyond Wycheproof's file, four test
  cases and two references.** Wycheproof's `aes_gcm_test.json` is vendored and
  graded: its cases with an AES-128 key and a 12-byte nonce are graded as
  encryptions, and those with an AES-192 or AES-256 key or another nonce length
  as refusals of the constructor, not as encryptions. No CAVP file is vendored.
  Python `cryptography` runs AES-GCM in OpenSSL
  3.5.7, which is the interop peer of `tls/`, so its rows are not independent of
  that peer. The independent ones are FIPS 197 Appendices B and C.1, the GCM
  test cases 1 to 4 (written from memory, and equal to `cryptography`'s output),
  `testkit/aes_reference.mdk` (a table-driven AES with a computed S-box and a
  bit-serial GHASH, which share no code with the modules) and, in `tls/`, RFC
  8448's records.
- **The clauses of the AES-128-GCM documents.** FIPS 197 § 5.1 and § 5.2, SP
  800-38D § 5.2.1.1, § 6.2, § 6.3, § 6.4, § 6.5 and § 7, RFC 5116 § 5.1, RFC 5288
  § 3 and RFC 5289 are not on the machine, so every clause cited in
  `lib/aes.mdk`, `lib/ghash.mdk`, `lib/aes_gcm.mdk`, `lib/aead.mdk`,
  `lib/derive.mdk` (`explicitNonce`), `lib/prf.mdk` or their tests is from
  memory. What was measured and not remembered: the suite codes, the
  TLS 1.2 record and the 40-byte key block (against OpenSSL 3.5.7 and a Python
  script), and the values of the vectors (against `cryptography`).
- **The seal limit of 2^36 - 32 bytes.** `seal` refuses a plaintext over it with
  `OutOfRange "gcm plaintext" 0 68719476704 n`, and no row builds one: the limit
  is not exported, and a counter parameter would be an interface change. It is
  held by reading, that `ctr32` from counter 2 has room for 2^32 - 2 blocks,
  and the end of the counter itself is held by the rows of `ctr32`.
- **That the table-free rule is a proof.** It is a parse-level screen, necessary
  and not sufficient (see "AES-128-GCM"); a read at a secret offset through a
  slice passes it and is found only by the audit, for the inputs a probe runs.
- **That every division of `lib/aes.mdk` and `lib/ghash.mdk` is public.** It is
  read from the `grep` under "The contract" and from the two modules; no test
  holds it, and a division the audit's divisor check would find is held only
  for the inputs the probes run.
- **That `lib/aead.mdk` has a row of its own.** It is audited as a member of the
  `Derive` and `Prf` rows, whose probes call `seal` under a key of each AEAD and
  `trafficKeyFromBytes` and `keyLength`; `open` is not audited, and `aead_test.mdk`
  holds it by agreement with each cipher's own `open`.
- **That a `TrafficKey` of one AEAD cannot reach the other's cipher.** It is held
  by the type, shown by a scratch probe that is not committed, and by the rows
  of `aead_test.mdk` that give each cipher the other's key and length.
- **AES-256, the `*_SHA384` suites, CCM and AES decryption.** None is built: GCM
  needs the forward cipher only, and `lib/aes.mdk` has no decryption.
- **The measured cost of AES-128-GCM.** One measurement of three runs on one box under load, quoted
  under "AES-128-GCM"; it is not a bound and no test holds it. The audit probes
  run messages of up to 130 bytes, not a record of 2^14 bytes.
- **That any of the AES-128-GCM tests is an enrolled gate.** `medaka gate
  explain xcrypto/lib/aes.mdk` says UNMAPPED, which fails open to the whole
  suite: nothing in CI runs them. They were run natively by hand, one at a time.
- **`u64` as an audited module.** No row audits it: the harness cannot list it,
  because `u64.decimal` is a division root with a non-literal divisor. The
  `U64` operations `lib/poly1305.mdk`, `lib/field25519.mdk` and
  `lib/x25519.mdk` call are judged as callees, by their probes' inputs, and
  the stdlib is unchanged.
- **That the field's bounds table holds row by row.** The table in the module
  doc of `lib/field25519.mdk` is an argument written in a comment. The tests
  hold that every operation equals the reference at the edges the table admits
  (the ten extreme elements, reached by chains of exports) and over public
  patterns; they do not hold that those elements reach a row's bound, or that
  no `U64` sum or product wraps, and a wrong row could leave every tested
  result right. An emulation of the limb schedule outside the repository
  checked each row over random and extreme operations, and a second, independent one ran once over 23 154
  operand pairs with every `U64` operation checked for a wrap; no committed
  test repeats either. A test that held it would run the schedule with a
  checked integer over the same inputs and compare each intermediate with its
  row.
- **That the field and X25519 tests grade a list of a given size.** Their
  input lists (the six public patterns, the ten extreme elements, the classes
  of `u`, the reference's selection of cases) are not counted by the tests:
  each test asserts that its list is not empty, and the results it grades are
  the list's own. Dropping one element from such a list is not seen by a count.
  The audit rows are the exception, since their probes are separate programs
  and the test counts their `taint` lines from its own list.
- **That `cswap` keeps its result inside the bounds table for every mask and
  every pair.** The tests hold five masks over four operand pairs, and every
  limb position (a blend of any one limb by the whole mask is red). A probe
  of 1944 triples of two elements and a mask, which found no wrong result, was
  run once and is not committed.
- **That no type of `lib/` has an `impl` outside the shapes `implFreeIn`
  reads.** It reads the compiler's parse of each module under `lib/` and
  `vartime/` for an
  `impl` whose head names a secret type (qualified or not, nested in a tuple
  or `List`, as a bare type variable, or through an alias), and for a
  `deriving`. An `impl` nested in a `where` or `let`, and a secret type
  declared as a `newtype`, were not tried (from reading, a `newtype` has no
  `data` in the parse, which the check refuses as a type that is absent). It
  matches a qualified name by its last segment, so a non-secret type of
  another module with the same bare name as a secret type would be a false
  finding (none exists). Modules outside those two directories are not read.
- **That `mulSmall` panics outside `[0, 2^17)`.** No test holds it: a native
  test has no vehicle that catches a panic. The one caller passes 121665.
- **That `U64.addCarry` and `subBorrow` fail the audit, or that `U64.mulWide`
  passes it.** Measured once in a scratch probe (`addCarry` red at both
  levels, `mulWide` clean), and held by no committed test, because `lib/` calls
  none of them. It is the reason the field has ten limbs and not five. A test
  that holds it would keep a scratch subject that calls `addCarry` on tainted
  values and expect the audit to find it.
- **That `sharedSecret` branches only on the verdict bit.** The probe calls
  `zeroCheck` and never `sharedSecret`, so the audit does not enter the
  declassification point, and M-X8 holds that `sharedSecret` refuses a zero
  result, not that it does nothing else. That it is the one branch is a
  reading of the source.
- **That a caller uses `sharedSecret`.** `scalarMult` is exported and returns
  the unchecked product, 32 zero bytes for a low-order `u`; nothing enforces
  which of the two a caller imports (see "X25519"). The shared secret is
  `Bytes`, and nothing stops a caller comparing it with `==`. `tls/lib` imports
  neither: its fence admits `agree` of `lib.key_share` and not `shared`,
  `sharedCheck` or `sharedSecretBytes` (`tls/README.md`); another importer can
  still call `scalarMult` of either curve.
- **That the clamp's bit 255 and the swap after the ladder's loop are held.**
  M-X1 (the clamp leaves bit 255 set) and M-X5 (the swap after the loop
  omitted) are equivalent mutants: each leaves all 11 tests of
  `x25519_vectors_test.mdk` green. The ladder starts at bit 254 and never
  reads bit 255, and the swap after the loop reads bit 0 of the clamped
  scalar, which clamping always clears, so for every key the API accepts the
  final swap changes nothing. Both are written as RFC 7748 § 5 writes them.
  A third mutant of the same kind, `z3 = x1 * (CB - DA)^2` in place of
  `(DA - CB)^2`, equals the original as a square and is not a control either.
  The clamp leaving bit 255 is held only together with a ladder that starts at
  bit 255, by the constructed-key tests (see the ledger row for the second
  X25519); a change to either alone is not seen by any test.
- **That the reference X25519 reproduces all 518 cases.** It reproduces the
  144 of the stride. The 518 took 2 minutes 33 seconds of it, measured once,
  which is why the test is graded on a stride; the library is graded on all 518.
- **That every cell of the attribution matrix has the shape its name says.** A
  cell whose expectation is the verdict of a shape the compiler did not
  produce is expected to give that verdict, and the intended shape is not
  claimed: a private helper and an impl method are always inlined, so
  no tail call into one exists; a `where` loop with a dictionary parameter
  keeps its caller's frame; a `let`-bound recursive function is called
  through `__mdk_apply`; and some levels of inline depth 1 and 2 are not
  inlined. The matrix also generates only its own kinds, positions and
  depths: a shape it does not write (a loop the compiler converts to
  tail-recursion-modulo-constructor form, a method an interface supplies by
  default) is not claimed. A frame that only the compiler's tag owns is a fail-closed finding
  that does not name its module (see "What the harness does not prove").
- **The vectors under the interpreter.** The vector tests run natively only
  (`medaka test`'s eval engine refuses a file whose tests read a file or an
  environment variable), so the interpreter's HKDF, ChaCha20, Poly1305, AEAD,
  X25519, SHA-384, SHA-512, RSA and ECDSA are not graded against the vectors by
  a test. The RSA spot check is under "RSA verification" and the ECDSA one
  under "ECDSA signatures"; neither is a test. One spot check was made outside
  the tests: `medaka run` and the native binary printed the same bytes for
  `mac`, `seal` and `open` over public patterns of several length classes (2198
  bytes each over nine classes in one run, and 1527 bytes each over seven in
  another, both `cmp` identical). The same
  was done once for X25519: `medaka run` of one public-pattern `scalarMult`, in
  a scratch project holding the real `lib/` files, printed the same 32 bytes as
  the native build, in 0.64 s all-in (load, check and one ladder) against 4 ms
  for the native run; one datum of design § 8 measurement 3, not a test. The
  scripts are not in the repository.
- **That the boundary checker is a proof of purity.** It is a screen over the
  compiler's view of each module, with the stdlib's and the project's file
  lists, and it has the limits below.
- **That the vendored files equal upstream.** The tests hold that each file is
  the file its row names. No test fetches upstream, so a ledger row copied from
  a wrong download would pass.
- **Impl methods.** `medaka check` prints no type for an impl method, whose row
  is written in the interface's own module. So an impl is held by a list of
  vetted interfaces, a judgement and not a derivation (design § 2.1). The list
  is `xcryptoBoundary`'s `pureIfaces`: Eq, Semigroup, Monoid, Ord, Debug,
  Display, Hashable, Num, Bounded, Mappable, Applicative, Thenable,
  DeferredMappable, DeferredApplicative, DeferredThenable, Alternative,
  Bimappable, Foldable, Filterable, FromEntries, Index, IndexMut, Slice,
  Traversable and Generic. Pin 1 holds that the stdlib declares no interface
  outside `core.mdk`, none beyond these and `Arbitrary` in it, and that no
  declaration among them but `Arbitrary`'s names a host label. It reads the
  declarations, so it does not hold what an impl's methods perform.
- **Effects that have no row.** A stdlib extern with no effect row is checked
  as pure, so a pure binding can call it and every check that reads rows
  passes. The reachable ones that touch the host are `exit`, which ends the
  process, `args`, which reads the argv, and `buildCommit`, `buildDate` and
  `buildFingerprint`, which read the running binary's stamp. The checker does
  not judge by name, so it does not see them.
- **A dependent project's own file, or a dependency's name, outside the
  registered projects.** The loader resolves a module's imports against a
  dependency named like the import's first segment, then the module's owning
  root, then the entry's directory, the project root and the stdlib. So a
  project that depends on `xcrypto` and has a file named like a module a pure
  module imports loads that file in its place when it is the entry. A dependency
  of that project named like an allowed directory (`lib`) or like a stdlib
  directory (`crypto`) replaces such an import too: in a probe, `medaka run` of a
  dependent whose manifest names `lib = "../evil"` exited 7, and `check --json`
  of one that names `crypto = "../evil"` listed the dependency's `sha256.mdk` in
  place of the stdlib's. For `x509` and `tls` the dependency rule judges this:
  their manifests may not name such a dependency (C5), and a file of theirs with
  a stdlib module's path is a finding (the shadow rule). A project that is not
  in `registered` and depends on `xcrypto` is not seen. The cause is the loader:
  a dependency's import resolves against the consumer's directories. A draft
  of the loader change, `loader-import-resolves-against-consumer.md`, is in the
  sprint record, outside the tree.
- **Two imports whose loader reads can swap.** `check --json` lists the files
  the loader opened for a module, not the file it read for each import, and the
  root rule asks whether the root file is among them. A module that imports
  `lib.x` and `lib.sub.q`, where `lib/lib/x.mdk` shadows `lib/x.mdk` for the
  module's own import and `lib/sub/q.mdk`, which imports `lib.x` itself, reads
  `lib/x.mdk`, lists both files, so the rule finds nothing. Both files are in an
  allowed pure directory and are scanned by that directory's rules, so the
  purity claim holds. The claim that `lib.x` names one file for every importer
  does not: the module checked alone and the module reached from a consumer
  elsewhere in the project can be different programs.
- **A case-insensitive filesystem.** The shadow rule compares paths
  case-sensitively. On a case-insensitive filesystem, such as the macOS default,
  a project file whose name differs from a stdlib module's only in case, such as
  `List` for `list`, may satisfy the loader's lookup of the module and capture
  `import list`. Not tested: this rests on reading the loader, the box
  is Linux, and required CI is Linux-only.
  Rule (vi) is the exception: it asks the filesystem (see "The nested
  manifest rule").
- **The dependency rule's membership tests.** (S) asks that a spelling's target
  is among the files `check --json` lists for the module, and that list is a
  set: it does not say which file the loader read for which import. By the same
  reading as the root rule above, two imports whose loader reads swap, with both
  files in `L(M)`, pass (S). No test builds that case for a dependency's target.
- **What (ii) covers.** (ii) is an inclusion: it asks that every file a
  dependency's instance loaded for a dependency file of `L(M)` is in `L(M)`. It
  does not ask that a dependency file of `L(M)` be a target `M` spells, or a file
  such a target loads, and the shadow rule reads a project's own files only. So
  (S), (ii) and the shadow rule do not by themselves explain every dependency
  file of `L(M)`. That a dependency's import binds the same file for `M` as for
  the dependency's own instance rests on (vi), which makes every entry in the
  project read the dependencies of root manifests only, and on (iii), which
  judges those manifests.
- **A capture that only an entry elsewhere in the project sees.** The matrix's
  differential compares one entry, at the consumer's root, with the module
  alone, for every accepted cell. An entry in `test/`, `testkit/` or a pure
  directory is not compared by any test; (vi) is the argument that every entry
  reads the same manifest. Hand-built probe trees were compared at the root,
  `test/`, `testkit/` and `lib/` by the script
  `nt.py` in the sprint record, outside the tree, which no test runs.
- **A project with no root manifest.** `checkBoundary` is an `Err` without
  `<project>/medaka.toml`, and for a dependency the missing manifest is a C5
  finding. A direct `checkTree` or `checkTreeIn` call on a project with no deps
  row and no manifest is unguarded: the loader then walks above the project, and
  a `medaka.toml` there governs every entry. No test or check of this tree
  makes that call.
- **macOS, and what a filesystem folds.** Untested on macOS and on any
  case-insensitive filesystem but one: rule (vi) was exercised on an ext4
  casefold directory only, with the spellings listed under "The nested manifest
  rule" (ASCII case, U+212A, and the code points U+200B, U+00AD, U+200C, U+2060
  and U+FE0F). The name form folds ASCII case and U+212A and no more. The
  resolution form asks the filesystem, so it follows whatever the filesystem
  folds, but the probe's own agreement with the loader rests on both calling
  `access(2)` on the same ASCII path. Required CI is Linux-only. The shadow rule
  compares paths case-sensitively, as the bullet above says.
- **Nested dependency findings.** A dependency's findings are prefixed in the
  consumer's report, and a dependency of a dependency is prefixed twice, so an
  `xcrypto` finding appears twice in a `tls` report: as
  `dependency xcrypto: ...` and as `dependency x509: dependency xcrypto: ...`.
  Measured once, on the consumer-shaped tree `B73` of the corpus
  table `fix3-consumer.table` in the sprint record, outside the tree; no test
  holds the count.
- **The wording of a test-kit spelling's findings.** A module of a dependency's
  `testkit/` that a pure module imports gets a C4 finding worded `captured
  import not ruled out: ... is under the dependency xcrypto, whose instance views
  no module there`. The cause is the fence and the reach (C1 and C3 are in the
  same report), not a capture. The matrix grades the class set; the
  `x509/test/boundary_test.mdk` test "scratch: a lib module importing xcrypto's
  test kit, and one that prints, are each found, and nothing else" holds the
  text.
- **An alias import in an impl group.** `import m as M` followed by
  `impl M.I T` is refused as an unvetted interface, because R2 compares the name
  as written and the parse holds `M.I`. The refusal fails closed. The matrix's
  impl groups leave the alias form out for that reason.
- **A project fixture below `test/`.** Rule (vi) refuses a `medaka.toml` anywhere
  under a checked project, so a test that keeps a small project, with its own
  manifest, inside `tls/test/` or `x509/test/` is a finding; the fixture has to
  live outside the checked tree. The loader reads that manifest for any entry
  below it, so the refusal is by design. None of the three trees has such a file.
- **A gate.** None of the boundary tests, nor the matrix, is enrolled in a CI
  gate, so nothing runs them unless a person does.
- **A dangling link named `medaka.toml` as a refusal.** The check ends in an
  `Err` and reports no finding. The test holds that the `Err` names the walk;
  it does not hold that any caller reads it as a refusal.
- **Real trees that exercise the refusals of the deps rows.** `x509/lib/signature.mdk`
  imports `xcrypto/lib` and `xcrypto/vartime`, which its row allows, so the
  real-tree test of `x509` judges those imports and finds nothing to refuse.
  `tls/lib` imports `xcrypto/lib`, which its row allows;
  no real module spells an import the row refuses. The scratch tests and the
  matrix exercise the refusals.
- **A snapshot that cannot be started.** `parseInto` removes its scratch
  directory in that case too, but no test reaches it. The runtime reports a
  program that is missing or fails as an exit code, and an `Err` only when a
  fork or a temp file fails, which a test cannot force. K64 holds the removal
  after a parse and after a snapshot that exits 127.
- **A test helper named like a stdlib module.** The shadow rule reads every
  `.mdk` file of the project, `test/` and `testkit/` included, so a phase 1 test
  helper in a file named like a stdlib module, such as `hex.mdk`, is a finding.
- **A killed test run can leave a directory behind.** K62 builds its tree in
  `.boundary-scratch.XXXXXX` under `MEDAKA_ROOT`, and removes it when the test
  ends. A run killed before that leaves it there, untracked.
- **Test code and doctests.** A `test` or `prop` in a non-test pure module is a
  finding. A doctest is documentation and is not. `medaka test` runs a doctest,
  a `prop` and a `test` with host authority, so a doctest in a pure module can
  perform a host effect and nothing here sees it. A `*_test.mdk` file under a
  pure directory is not read at all.
- **The compiler and the stdlib.** The checker trusts the formats of two
  compiler outputs: the parse's S-expressions and the `files` of `check --json`.
  `test/snapshots/` and `test/check_json_fixtures/` pin them with goldens, and
  K55 and K56 are red if either view goes empty, and K63 and K65 if the files
  list is unreadable or omits the module. It trusts the stdlib's aliases
  and interfaces, with the two pins above: pin 1 holds the set of interfaces,
  pin 2 holds that no stdlib type writes a host label.
- **The printed types are parsed by the checker.** `rowLabels` reads the rows of
  the text `medaka check` prints, a small grammar of its own. R7 is only as good
  as that reading.
- **A label named only in a kind annotation.** The parse does not render kind
  annotations, so such a label is not read. It grants nothing, because
  performing a label still needs a row, which R1 or R7 sees.
- **A module whose source holds a line shaped like a snapshot section header.**
  The compiler's snapshot cannot render it, so the checker reports a finding for
  a module that may be clean. That is a false finding, and it fails closed.
- **Any timing property of `vartime/`, or audit of it.** No module of
  `vartime/` has a probe, a row of the constant-time files or a control of the
  attribution matrix, and `vartime/nat.mdk` branches on its operands' values by
  design. The contract is that these modules are given public data only, and
  the two halves of that contract are held unequally: that `vartime/` cannot
  name a `lib/` secret type is held (the closure row); that a caller passes it
  no secret is not, because a `Bytes` from `lib/` (an HKDF output, the X25519
  shared secret) is accepted by `sha512`, `sha384`, `digest`,
  `fromBytesBE`, `publicKeyFromParts`, `verifyPkcs1v15`, `verifyPss`,
  `pointFromSec1`, `signatureFromDer` and `verifyEcdsa`. A test that held it would need `Bytes` to carry a secrecy
  mark, which it does not. There is no timing claim for `ec.mdk`,
  `ecdsa_der.mdk` or `ecdsa.mdk`: the cost figures under "Elliptic curves" were
  measured once and are held by no test, and the scaling rows and the order
  row compare two runs on one machine.
- **That the natural numbers' bounds table holds row by row.** The table in the
  module doc of `vartime/nat.mdk` is an argument written in a comment, and so is
  its statement that no `Int` operation overflows for operands of up to 2^56
  limbs. The tests hold results against `testkit.refnum` for operands of up to
  8192 bits (and `modPow` at 2048 bits); they do not hold that any intermediate
  stays below 2^49, and the largest operand any test builds is far below 2^56
  limbs. A test that held it would run the schedule with a checked integer and
  compare each intermediate with its row.
- **That `modPow` is held at 3072 or 4096 bits except through RSA.**
  `nat_test.mdk` compares `modPow` with the reference at 2048 bits only; the
  reference's cost is the reason. The larger moduli are held by the PKCS #1 and
  PSS vectors, which agree with Wycheproof and not with the reference.
- **N-M3 as "corrected at most once".** N-M3, the quotient estimate corrected at
  most once, is an equivalent mutant: replacing
  the recursive call by `qhat - 1` leaves every test green, since the three-limb
  test never leaves an estimate more than one above the quotient, and one
  correction plus the add-back always reaches the quotient. It is held in the
  form "no correction" (the second constructed pair). An observable control in
  that wording would need a Montgomery `modPow` whose constant could be
  written off by one.
- **That `toBytesBE`'s width is bounded.** The width is the caller's to bound:
  the allocation is O(width) whatever the value, and a width of 2^40 aborts with
  `E-OUT-OF-MEMORY` (measured once, not a test). No caller passes an untrusted
  width: `rsa.mdk` passes 5 (an exponent of at most 33 bits), `key.k` (at most
  1024) and `emLen`, so the claim is a reading of the callers, which no test
  holds. The export's own doc says the same.
- **That SHA-384 and SHA-512 are held beyond what an HMAC case reaches.** They
  are graded only through HMAC, so the digests they give are checked on inputs of
  at most 383 bytes (the key block and the longest message), and a key longer
  than the 128-byte block, which the test's own HMAC would hash down, is held by
  no case. The scaling test times `sha512` only: `sha384` is the same compression
  from another initial value and is not timed. No test hashes a message of 2^59 bytes or more, whose bit count
  overflows the `Int` that holds it. No known-answer vector of FIPS 180-4 is
  typed, since design § 7 forbids a typed vector.
- **That the RSA claim reaches beyond the suites' keys and the constructed rows.**
  The suites hold moduli of 2048, 3072 and 4096 bits and exponents 3 and 65537.
  A modulus of 8192 bits and an exponent of up to 33 bits are accepted by the
  constructor, with a row for each, and no test verifies under them, so the cost
  bound the key bounds are meant to give is argued and not measured. No
  signature is made anywhere, so a message of 300 bytes is only ever refused
  (the suites' valid messages run from 0 to 32 bytes). Signatures from real
  signers were checked once outside the tree; no test holds that.
- **P-M6, PSS with `emLen` taken as `k`.** Unheld by a test. The two differ
  only when `modBits mod 8 = 1`; every suite's modulus is 2048, 3072 or 4096
  bits, and the tree cannot sign for a key of another length. The behaviour was
  judged correct once, outside the tree, by an independent signer, on keys of
  2049 to 2057 and 3073 bits with every hash; that is not a committed test.
- **That PSS's top-bit rule is held in every suite.** P-M1, the top
  `8 emLen - emBits` bits of `maskedDB` not checked, is red in two of the six
  suites (`rsa_pss_3072_sha256` and `rsa_pss_4096_sha512`); in the other four
  the case "bit 7 of masked_db not cleared" is still refused, by a later step.
  A constructed input needs a signature over a crafted encoded message, which
  needs the private exponent. A guess, not measured: setting the
  bit pushes the integer past the modulus when the modulus's top byte is small.
- **The refusals of `verifyPss` that no test reaches.** `emLen < 2 hLen + 2` is
  a defence no key reaches: `emLen` is at least 255 for every key the constructor
  accepts (`k >= 256`), and `2 hLen + 2` is at most 130. The other refusal is
  reachable: a key with `modBits mod 8 = 1` has `emLen = k - 1`, and a signature
  whose `s^e mod n` is `2^(8 emLen)` or more does not fit `publicOp`'s I2OSP
  width, so `verifyPss` gives `False`, with no panic. It was reached outside the
  tree with keys of 2049, 2057 and 3073 bits. No committed test builds such a
  key, so no test reaches it.
- **That the PKCS #1 length rule is held by the vectors.** The nine suites hold
  no signature of length `k + 1`, `k - 1` or `k ± 2`, so only the constructed
  `k + 1` row holds it (R-M1). There is no "at least 8 bytes of padding" check to
  hold: encode-and-compare builds the padding at `k - |T| - 3` bytes, at least
  170 for every key the constructor accepts.
- **Signing, OAEP, PKCS #1 v1.5 encryption, other PSS parameters, key policy.**
  Nothing here signs or encrypts. PSS with a salt length other than the hash
  length, or MGF1 over another hash, is not verified, and a certificate that
  names such parameters is refused by the caller that reads it. A key's DER
  (`SubjectPublicKeyInfo`, `RSAPublicKey`) is not read, SHA-1 and MD5 are not
  refused here, and key usage and the hash a certificate allows are `x509`'s.
- **A hash other than the curve's, and FIPS 186-5's truncation.** `verifyEcdsa`
  has no hash parameter. P-256 with SHA-384 or SHA-512 and P-384 with SHA-256
  or SHA-512 are not verified, and the truncation of a digest longer than `n`
  is not built. That the truncation is the identity for the two pairs that are
  built is the module doc's argument (the digest is exactly `coordinateLength`
  bytes and `n` has exactly `8 coordinateLength` bits); nothing holds it but
  the vectors' agreement. What would hold another pairing is one more export
  over the same `mulAdd` and the upstream suites at the pinned commit that
  grade it, vendored with ledger rows: `ecdsa_secp384r1_sha256`,
  `ecdsa_secp256r1_sha512` and `ecdsa_secp384r1_sha512` exist there, and
  `ecdsa_secp256r1_sha384` does not.
- **Compressed points, P-521, P1363 signatures and DER keys.** A compressed key
  and the infinity encoding are refused (`WrongLength` or `WrongByte`), not
  decoded. P-521 is not built. The P1363 signature form (`r || s` at a fixed
  width) is not read, and its suites at the pinned commit are not vendored. A
  `SubjectPublicKeyInfo` and an `ECParameters` are not read: a key is built
  from the SEC 1 bytes that a certificate's `subjectPublicKey` holds
  (RFC 5480 § 2.2), and reading the certificate is `x509`'s.
- **ECDSA signing, key generation, and ECDH on P-384 or P-521.** Nothing here
  signs, generates a key (a key share is made from bytes the caller draws) or
  agrees a key on P-384 or P-521; ECDH is X25519 and P-256, the client's two
  groups. `lib/p256.mdk` refuses a compressed or hybrid point as `vartime/ec.mdk`
  refuses a compressed key.
- **The scalar of a P-256 key.** It is the first of two 32-byte candidates in
  [1, n - 1] (the method of FIPS 186-5, from memory). The range verdict of the
  first is branched on in `keyShareOf`, outside the audit, so it is public, and
  the key kept is another candidate when it fails, which uniform bytes do with
  probability below 2^-32; that this says nothing of the key kept is reasoned,
  not held by a test. Both out of range is `candidatesRefused`, with
  probability below 2^-64 for uniform bytes. What a driver does with it is in
  `tls/README.md`, "Not claimed".
- **The 263 cases of `ecdh_secp256r1_test.json` that are not graded.** Their
  public is a `SubjectPublicKeyInfo` other than the plain named-curve prefix and
  a 65-byte point, which a TLS key_share never carries; they are counted by
  filter, no `SubjectPublicKeyInfo` is read, and no test grades them.
- **The independence of the P-256 oracles.** `vartime/ec.mdk`, `testkit.refnum`,
  pure-Python integers and affine arithmetic, Wycheproof (C2SP) and `openssl
  ecparam` (for p, n, b and G, compared once by hand, not by a test) are independent of
  `lib/p256.mdk`. Python `cryptography` 43.0.0 is OpenSSL 3.5.7's, the interop
  peer of `tls/`, and is not independent of it; the generators of `tls/` use it
  for P-256 points, and no row here that claims independence does. G, 2G, n and p
  typed in `tls/test` are typed from memory.
- **The clauses of the P-256 documents.** SEC 1 § 2.3.3, § 2.3.4 and § 3.2.2,
  SP 800-56A § 5.6.2.3 and § 5.7.1.2, FIPS 186-5, SP 800-186 § 3.2.1.3 and the
  formulas of Renes, Costello and Batina (2016) are from memory wherever a
  comment, a text or this file cites them; RFC 8446 is read from the vendored
  text. The constants p, n, b and G equal `openssl ecparam -name prime256v1
  -param_enc explicit -text`, compared once by hand, not by a test.
- **A shared x-coordinate with a leading zero byte.** RFC 8446 § 7.4.2 keeps it
  as a 32-byte secret with its zero; a probe saw `sharedSecret` and
  `sharedPointX` do so for one scalar, and no committed test is named for it.
- **That a key `pointFromSec1` accepts has order `n`.** There is no `n Q`
  check. The module doc argues from SP 800-186 that both curves have cofactor
  1, so every point of the curve but infinity has order `n`, and no test holds
  it. `mulAdd` cannot test it: it reduces the scalar `n` to 0, so `n Q` is
  `None` for any point. A test that held it for chosen keys would check that
  `add (mulAdd (n - 1) Q 0 Q) Q` is `None`, which covers those keys and not
  the curve's cofactor.
- **That the curve constants are SP 800-186's.** `p`, `b`, `G` and `n` are held
  by the consistency rows of `ec_test.mdk` and by the vendored signatures
  (every `valid` case verifies, which needs the right `G` and `n`), and no test
  types a constant to compare with the standard. Their agreement with SP
  800-186 was recomputed outside the tree, once, with `n G` at infinity and `G`
  on the curve; no committed test repeats it.
- **That `mulAdd` equals an independent multiplication at full size.** The
  reference multiplies by short scalars only: a full-size scalar costs it a
  Fermat inversion per operation, about 10 s a multiplication at P-256 by the
  measured cost of its field product, which was not run. Full-size scalars are
  held by group identities, which hold only when the arithmetic does and could
  pass an error that preserves them, and by the `valid` signatures of both
  suites, each of which verifies only when `x(R)` is right.
- **That the vectors hold the precomputed `P + Q`.** E-M3, `P + Q` taken by
  the plain formula, leaves every vendored case green: the suites' keys equal
  to `G` or to `-G` occur only in `invalid` cases. Only the constructed
  `mulAdd a G b G` rows (`Q = P`) hold it. The `Q = -G` rows do not, because
  the plain formula gives infinity for `P = -Q`, the right answer.
- **That `n` has `8 coordinateLength` bits, and that `coordinateLength` holds
  `p`.** Both are asserted by a row of `ec_test.mdk` ("n has 8 len bits" in the
  constants test, and the second member of "coordinateLength is 32 and 48"), and
  no control reds either alone: a test reports its first failing row, and
  every change that moves the bit length of `n` reds an earlier row first
  (`n`'s top byte `ff` written `7f` on P-256, a bit length of 255:
  `(n - 1) G = -G: expected Some (Point P256 ...` is the red row), and
  `coordinateLength` written `len + 1` or `len - 1` reds the first member
  (`expected [32, 48] but got [33, 49]`). What would hold them is a test that
  compares the bit length of `n` with a number typed in the test, or one test
  for each of the two.
- **That doubling's `y = 0` case is held (E-U1).** A point with `y = 0` has
  order 2, and no point of a curve of odd prime order does, so no input reaches
  the case and a change to it is not observable.
- **Each of `r < n`, `r >= 1`, `s >= 1` and the refusal of infinity, alone
  (V-U1, V-U2).** `verifyEcdsa` makes each check and no test sees one removed
  by itself: each leaves all of `ecdsa_vectors_test.mdk` green. `r >= n` never
  equals `x(R) mod n`, which is below `n`; `s = 0` gives `w = 0`, `u1 = u2 = 0`
  and an infinity `R`, which the infinity refusal turns into `False`; `r = 0`
  needs `x(R) = 0 mod n`, which no case reaches; infinity read as `x = 0`
  compares `0` with an `r >= 1`. Only the three removed together are seen
  (V-M5, `tcId 168`).
- **That the range checks come before the digest and the `modPow`.** The time
  row of `ecdsa_vectors_test.mdk` holds that an `r` of 512 KiB is refused
  faster than an in-range verify on the same P-384 key, so a range check after
  the point multiplication (`mulAdd`) is red. A check placed after the digest
  and the `modPow` and before `mulAdd` passes the row (measured), because
  `mulAdd` and not the digest or the `modPow` is the dominant cost of a
  verify. The scaling row of the same file does not hold the order either: the
  arithmetic on a number is linear in its length too, so a verifier that
  checks the range after the equation passes it. The row compares two times on
  one machine; its margin is in "The order of the range checks" and no test
  holds it as a number.
- **That a timing helper that mis-measures consistently is seen by a timing
  row.** The callers of `testkit/timing.mdk` compare two runs of one helper, by
  a ratio or by which is faster, so a `bestOf` that returned the maximum, or
  the first run, keeps the same ratios and leaves the scaling rows and the
  order row green. Only `timing_test.mdk` holds that `bestOf` returns the
  minimum (see the ledger row for the helper).
- **That the timed computation is finished between the two clock readings.**
  `timed` reads the clock, runs the thunk and reads the clock again, and the
  result reaches the caller in the pair that holds the second reading. This
  compiler does not keep a pure `let` in source order relative to a clock read:
  moving `let result = run ()` before `let t0 = monotonic ()` changed no result
  of `timing_test.mdk` or of the scaling rows (measured). So the pattern
  relies on the result being used after the second reading, which is a measured
  property of this compiler and not a guarantee, and `timing_test.mdk`'s test
  that a larger computation reads slower is the one that would see a helper
  that measures nothing.
- **That `patternBits`'s stride is pinned by the tests that use it.**
  `nat_test.mdk` and `ec_test.mdk` use `patternBits` as an input that they
  compare with the reference over the same bytes; only its bit length is
  asserted, and that does not depend on the stride. The stride is pinned by the
  `patternBits` row of `wycheproof_test.mdk` alone.
- **That the unreachable arms of `ec.mdk` are held.** `natOfHex`, `modulo`,
  `finverse` and `coordinateBytes` panic on an arm no export reaches. That no
  export reaches one is an argument from the source and probes run outside the
  tree over hostile inputs, not a committed test: a native test has no vehicle
  that catches a panic, and the arms are unreachable by construction, so no
  input would exercise them.
- **That the DER reader's scaling rows see a copy per element.** A reader that
  slices by `B.drop` once per element costs two linear copies of a
  two-element structure, and passes: the ratio was 3.8 to 4.6 for it and for
  the real reader. The control seen red, for the scaling row of
  `ecdsa_der_test.mdk` and for that of `ecdsa_vectors_test.mdk`, is the copy per
  64 bytes in the ledger rows, not a per-element copy.
- **That every vendored tcId a DER rule names is held by that rule alone.**
  Under D-M4, D-M5 and D-M6 some of the tcIds that the rule's class names stay
  refused by a second rule of the reader (9, 68 and 115; 12 to 18, 23, 25 and
  26; 48), so those hold nothing for that control. The newly read tcIds in the
  ledger row and the constructed rows hold it. The class counts are typed in
  the test, a census of the vendored data and not derived counts, and the
  figures of four of them are an independent reader's; that reader, written in
  another language, is not in the tree. At the verdict level `tcId 117`, which the
  lenient reader of D-M1 reads, stays refused, so V-M6 does not see it: its `s`
  holds 33 bytes under a length of 32, the lenient reader takes the first 32 as
  `s` (the true `s` shifted right by a byte) and the last as a trailing byte,
  and the equation refuses that `s` (checked once against OpenSSL outside the
  tree, not by a committed test).
- **ECDSA verification beyond the suites and the constructed rows.** No
  signature is made anywhere in these tests, so a message longer than 20 bytes
  is only ever refused (the suites' messages run from 0 to 20 bytes) and a
  signature from an independent signer is held by no test.
- **The security of anything in `vartime/`.** The RSA and ECDSA verifiers agree
  with the vendored suites and with the constructed rows, which shows agreement
  with those cases, not that the implementation is safe. Nothing in `vartime/`
  has been audited by anyone else.
- **That this runs in CI.** No gate or workflow names `xcrypto`. See "Running
  the tests".
