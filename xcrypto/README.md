# xcrypto/

The cryptographic primitives the stdlib does not carry, for a future TLS 1.3
client written in Medaka. It is a separate project, outside the stdlib, so
nothing here reads as a recommendation to depend on it. The design, and the
reasons for each decision, are in [docs/design/TLS-DESIGN.md](../docs/design/TLS-DESIGN.md).

## Status: HKDF-SHA-256, ChaCha20, Poly1305 and the ChaCha20-Poly1305 AEAD

`xcrypto/lib/` holds five modules: `hkdf.mdk`, HKDF-SHA-256 (RFC 5869) over the
stdlib's HMAC; `chacha20.mdk`, ChaCha20 (RFC 8439 § 2.3 and § 2.4);
`poly1305.mdk`, Poly1305 (RFC 8439 § 2.5); `words.mdk`, the word-to-bytes
serialization `chacha20.mdk` and `poly1305.mdk` use; and `chacha20_poly1305.mdk`,
the AEAD of RFC 8439 § 2.8 that composes the two ciphers.
`xcrypto/vartime/` does not exist. Beside them is phase 0 (design
§ 8): the boundary checker that judges `lib/`, the vendored Wycheproof vectors
with their loader, and the constant-time audit harness (design § 6) with its
controls, which has now been run over `lib/hkdf.mdk`, `lib/chacha20.mdk`,
`lib/poly1305.mdk`, `lib/words.mdk` and `lib/chacha20_poly1305.mdk`, and over no
other primitive.

| Path | Holds |
|---|---|
| `xcrypto/lib/hkdf.mdk` | HKDF-SHA-256: `extract`, `expand`, `prkFromBytes` and the opaque `Prk` (see "HKDF-SHA-256") |
| `xcrypto/lib/chacha20.mdk` | ChaCha20: `keyFromBytes`, `nonceFromBytes`, `block`, `encrypt` and the opaque `Key` and `Nonce` (see "ChaCha20") |
| `xcrypto/lib/poly1305.mdk` | Poly1305: `oneTimeKeyFromBytes`, `mac` and the opaque `OneTimeKey`; the bounds table is in its module doc, section "Bounds" (see "Poly1305") |
| `xcrypto/lib/chacha20_poly1305.mdk` | the AEAD: `aeadKeyFromBytes`, `aeadNonceFromBytes`, `seal`, `open`, `tagCheck` and the opaque `AeadKey` and `AeadNonce` (see "ChaCha20-Poly1305") |
| `xcrypto/lib/words.mdk` | little-endian `U32` words to and from bytes with every byte masked: `loadLE`, `storeLE` (see "ChaCha20") |
| `xcrypto/testkit/boundary.mdk` | the boundary checker: decides whether a project's pure directories are pure, and `xcryptoBoundary`, the instance for this project |
| `xcrypto/testkit/compiler_view.mdk` | what the checker reads: runs `medaka check`, `medaka check --json` and `medaka snapshot` on a module, and reads their output |
| `xcrypto/testkit/provenance.mdk` | the ledger check: decides whether vendored vector files are the files their ledger rows name |
| `xcrypto/testkit/wycheproof.mdk` | the loader: reads a Wycheproof suite into typed cases |
| `xcrypto/testkit/scratch.mdk` | test support: builds scratch trees and grades a `Report`; imported by the tests only |
| `xcrypto/testkit/ct_audit.mdk` | the constant-time audit: builds a probe program against the taint shim, runs it under memcheck, reads its kept IR, and reports which findings the probe's secrets raise |
| `xcrypto/testkit/ct_shim.c` | the taint shim the audit links into the probe's runtime object: five C functions a probe declares as externs (see "Constant time") |
| `xcrypto/testkit/boundary_test.mdk`, `compiler_view_test.mdk`, `provenance_test.mdk`, `wycheproof_test.mdk`, `ct_audit_test.mdk` | each module's tests, over synthetic input and over the real vectors |
| `xcrypto/test/boundary_test.mdk`, `xcrypto/test/vector_provenance_test.mdk` | the tests that apply the checkers to scratch trees and to the real tree |
| `xcrypto/test/constant_time_test.mdk` | the audit's controls: eleven scratch subjects, each built and run under memcheck, each seen to raise (or not raise) the finding it exists for; and the `HKDF`, `Words`, `ChaCha20`, `Poly1305` and `AEAD` rows, the audit over `lib/hkdf.mdk`, `lib/words.mdk`, `lib/chacha20.mdk`, `lib/poly1305.mdk` and `lib/chacha20_poly1305.mdk` |
| `xcrypto/test/ct/hkdf_probe.mdk` | the probe that row runs: tainted salts, input keying material and PRK, and the length classes of "HKDF-SHA-256" |
| `xcrypto/test/ct/words_probe.mdk` | the probe of the `Words` row: 16 tainted bytes loaded as four words and stored back in three shapes |
| `xcrypto/test/ct/chacha20_probe.mdk` | the probe of the `ChaCha20` row: a tainted key and tainted messages of 0, 1, 63, 64, 65 and 130 bytes |
| `xcrypto/test/ct/poly1305_probe.mdk` | the probe of the `Poly1305` row: a tainted one-time key and tainted messages of 0, 1, 15, 16, 17 and 64 bytes |
| `xcrypto/test/ct/aead_probe.mdk` | the probe of the `AEAD` row: `seal` over a tainted key and plaintext, and `tagCheck` over a tainted key, for plaintexts of 0, 1, 63, 64, 65 and 130 bytes and `aad` of 0, 1, 16 and 17 |
| `xcrypto/test/hkdf_vectors_test.mdk` | grades all 86 cases of `hkdf_sha256_test.json` through the loader, and holds the must-refuse fixture for `Prk` |
| `xcrypto/test/chacha20_vectors_test.mdk` | grades the 256 valid cases of `chacha20_poly1305_test.json` through the loader (the 69 invalid ones are counted, not graded), and holds the must-refuse fixture for `Key` |
| `xcrypto/test/poly1305_vectors_test.mdk` | grades the 256 valid cases of `chacha20_poly1305_test.json` through the loader against `mac` over the RFC 8439 § 2.8 input (the 69 invalid ones are counted, not graded), holds the constructed cases of the final reduction, and holds the must-refuse fixture for `OneTimeKey` |
| `xcrypto/test/aead_vectors_test.mdk` | grades all 325 cases of `chacha20_poly1305_test.json` through the loader: the 256 valid ones `seal` to `ct ++ tag` and `open` back to `msg`, the 9 `InvalidNonceSize` ones are refused by `aeadNonceFromBytes`, the other 60 by `open`; holds the hostile-input tests and the must-refuse fixture for `AeadKey` and `AeadNonce` |
| `xcrypto/test/VECTORS.toml` | the ledger of the vendored vectors |
| `xcrypto/test/vectors/wycheproof/` | 20 vendored Wycheproof suites and their `LICENSE` |

The Wycheproof vectors are at upstream commit
`65ca494727a52944c204441c860b039e6786b99b` of `C2SP/wycheproof`, directory
`testvectors_v1`, under Apache 2.0. The licence is vendored beside them, as
`xcrypto/test/vectors/wycheproof/LICENSE`.

## Running the tests

None of these tests is enrolled in a CI gate, so nothing runs them unless you
do. Run one by hand from the repository root, with `MEDAKA_ROOT` set to it:

```sh
MEDAKA_ROOT="$PWD" ./medaka test xcrypto/test/boundary_test.mdk
```

The same form runs each test file in the ledger below. The boundary tests spawn
`medaka check` and `medaka snapshot`, so they need the built `./medaka`.

`medaka test --engines eval,native` does not run any of these files under the
interpreter: a file whose `test` declarations reach `readFile` or `getEnv`, as
every file here does, is refused as a whole by the eval engine, which binds
neither (`compiler/tools/test_cmd.mdk`, the capability gate). Run them natively,
which is what plain `medaka test` does for them.

`xcrypto/test/constant_time_test.mdk` also spawns `medaka build`, clang, `ld`
and valgrind, and runs on Linux only. It needs `valgrind`, the header
`valgrind/memcheck.h`, `clang` and `ld` on the path. Without any of them its
tests fail, naming the tool, and do not skip, because a skipped test would
leave the ledger below citing a test that did not run. The one toolchain test
of `xcrypto/testkit/ct_audit_test.mdk` runs `valgrind --version` and
`clang --version` before it names a tool that does not exist, so it fails
without those two as well. No other test of that file spawns anything.

Wall times, one run of each file on one box with a built `./medaka`:

| File | Tests | Seconds |
|---|---|---|
| `xcrypto/test/constant_time_test.mdk` | 16 | 214 (one run; the harness's own report took 136 for 11 tests) |
| `xcrypto/test/boundary_test.mdk` | 78 | 65 (earlier: runs took 42, 47, 53, 57 and 64) |
| `xcrypto/test/hkdf_vectors_test.mdk` | 4 | 3.1 |
| `xcrypto/test/chacha20_vectors_test.mdk` | 6 | 3.3 |
| `xcrypto/test/poly1305_vectors_test.mdk` | 7 | 4 |
| `xcrypto/test/aead_vectors_test.mdk` | 7 | 4 |
| `xcrypto/test/vector_provenance_test.mdk` | 6 | 4.3 |
| `xcrypto/testkit/provenance_test.mdk` | 14 | 2.9 |
| `xcrypto/testkit/wycheproof_test.mdk` | 11 | 2.3 |
| `xcrypto/testkit/ct_audit_test.mdk` | 13 | 1.7 |
| `xcrypto/testkit/compiler_view_test.mdk` | 8 | 1.5 |
| `xcrypto/testkit/boundary_test.mdk` | 40 | 1.5 |

`xcrypto/test/constant_time_test.mdk` builds its toolchain once per test, so a
single control runs alone with `--filter`, for example
`MEDAKA_ROOT="$PWD" ./medaka test --filter C8 xcrypto/test/constant_time_test.mdk`
or `--filter HKDF`, `--filter Words`, `--filter ChaCha20`, `--filter Poly1305`,
`--filter AEAD`.

## What the checker is

`boundary.mdk` decides whether a project's pure directories are pure. A
directory is pure when no module under it performs or names a host effect.
`xcryptoBoundary` makes `lib/` and `vartime/` pure and allows them no host label
at all. It lets `lib/` load files from `lib/`, and `vartime/` from `lib/` and
`vartime/`. It fences `lib/` off from `vartime/` and from `testkit/`, and
`vartime/` off from `testkit/`.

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

## Constant time

Three primitives and the AEAD built on two of them exist, and the only
constant-time claims made about them are the `HKDF`, `Words`, `ChaCha20`,
`Poly1305` and `AEAD` rows of the ledger below, each for the inputs its probe runs. This section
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
- No index, length, allocation size or divisor is chosen by a secret.
- A loop or recursion bound is a public length. Record lengths and the shape of
  a handshake are public.
- A verdict a caller must branch on, such as the AEAD tag check, leaves an
  audited function as a bit. The one branch on it is in an exported wrapper
  that is not audited, and the module doc names that wrapper as the point where
  the verdict is declassified.
- A secret type is opaque and carries no `impl` and no `deriving`, so `==`,
  `debug` and string interpolation do not reach it. `Prk` and `Key` are such
  types today, as are `OneTimeKey` and `AeadKey`, and the must-refuse fixtures
  of `hkdf_vectors_test.mdk`, `chacha20_vectors_test.mdk`,
  `poly1305_vectors_test.mdk` and `aead_vectors_test.mdk` hold the rule for
  them. `Nonce` is public and is opaque only so that its length is checked;
  `AeadNonce` has no impl either, and its fixture is held with `AeadKey`'s.
- HKDF returns its output keying material as `Bytes`. `Bytes` carries `Eq`, so
  a caller can compare it with `==`, which branches on its content, and nothing
  here stops that. The typed form of the key schedule is left to the phase that
  consumes it (design § 8, phase 4).

The harness does not read source. It reports a branch, an address or a division
that a probe's secret reaches, so a rule broken in a way that reaches none of
those, or on a path the probe does not run, is not seen.

### HKDF-SHA-256

`lib/hkdf.mdk` has three entries: `extract salt ikm` gives a `Prk`,
`prkFromBytes secret` makes one from a secret of at least 32 bytes (a TLS
traffic secret, for the phase that needs it), and `expand prk info size` gives
`size` bytes, or an `Err` for a `size` outside 0 to 8160. The salt, the input
keying material and the PRK are secret. The lengths of all of them, `info` and
the block counter are public. The only branches are on public lengths: the
stdlib's `hmacSha256` hashes a salt of more than 64 bytes down to its digest
first, and `expand` bounds its loop by its `size`.

The audit probe, `xcrypto/test/ct/hkdf_probe.mdk`, taints every byte of the
salts, the input keying material and a PRK made by `prkFromBytes`. It runs
outputs of 20, 32, 42 and 96 bytes (below, at, above one 32-byte block, and
three blocks), salts of 16, 64 and 65 bytes (65 is the hash-down branch) and a
32-byte PRK. The audited modules are `lib.hkdf`, `crypto.hmac` and
`crypto.sha256`. On the receipt's toolchain it has no finding at `-O0` or at
`-O2`, every `taint` line is non-zero (255, all eight bits of the first and of
the last byte of each of the nine outputs) and `gc 0` holds. Its declassified
outputs equal the library's over the same public inputs in the test's own
process. That is design § 8 measurement 1: the stdlib's HMAC-SHA-256 and
SHA-256 pass the audit as they stand, for these inputs.

At `-O0` memcheck also reports five errors that the harness does not judge,
because their innermost frame is a closure of the probe: the range check on the
`Int` that `ctTaint` returns, in the probe's `B.map`.

HKDF returns no verdict computed from a secret, so it has no declassification
wrapper.

### ChaCha20

`lib/chacha20.mdk` has four entries: `keyFromBytes` (exactly 32 bytes) and
`nonceFromBytes` (exactly 12) make the opaque `Key` and `Nonce`, `block key
nonce counter` gives the 64-byte keystream block for a `U32` counter, and
`encrypt key nonce counter message` xors the message with the keystream from
block `counter` on, which also decrypts. `encrypt` is an `Err` when the
message needs a block past 2^32 - 1. The key and the message are secret. The
nonce, the counter and every length are public. The state is a record of
four `Quad` columns of `U32` fields, all the arithmetic on it is `U32` `+`,
`bitXor` and `rotateLeft` by literal amounts, and the only branches are on
public lengths and the block loop's public count. The keystream and the
ciphertext are plain `Bytes`, with `Eq`.

`lib/words.mdk` is the serialization it uses: `loadLE` reads a little-endian
word and `storeLE` writes words, each byte masked with `U32.bitAnd` and a
literal. It exists because the stdlib's `U32.toBytesLE` and `U32.fromBytesLE`
failed this audit on tainted input: `toBytesLE` reaches `Bytes.fromArray`,
whose range check branches on each byte, and `fromBytesLE` matches `Option`
values built from the bytes (`U16.fromTwo`, `U32.fromHalves`). Both were
measured by running the `ChaCha20` and `Words` rows over a copy that called
them; no committed test holds that, because the committed code does not call
them. The module doc of `words.mdk` says so. The stdlib is unchanged.

The probe, `xcrypto/test/ct/chacha20_probe.mdk`, taints the 32 key bytes and
every byte of messages of 0, 1, 63, 64, 65 and 130 bytes, and runs the
keystream block 0 and `encrypt` from counter 1. The audited modules are
`lib.chacha20`, `lib.words` and `u32`. On the receipt's toolchain it has no
finding at `-O0` or at `-O2`; every non-empty output has a `taint` line of 255
for its first and its last byte (the empty message has no byte to carry
taint, so 12 `taint` lines per level); `gc 0` holds; and the declassified
outputs equal the library's over the same public inputs. At `-O0` memcheck
also reports six errors that the harness does not judge, because their
innermost frame is the probe's own code. `words_probe.mdk` does the
same for `lib.words` over 16 tainted bytes (three outputs, six `taint` lines
of 255 per level, one unjudged `-O0` error).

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
key. The audited modules are `lib.poly1305`, `lib.words` and `u32`; `u64` is not
listed, because every function of an audited module is a root of the division
arm and `u64.decimal` divides by a non-literal radix (the harness reported it
when `u64` was listed). On the receipt's toolchain the probe has no finding at
`-O0` or at `-O2`; each of the six tags has a `taint` line of 255 for its first
and its last byte (12 per level, the empty message included, since its tag is
the key's pad); `gc 0` holds; and the declassified tags equal the library's over
the same public inputs. At `-O0` memcheck also reports two errors that the harness
does not judge, because their innermost frame is the probe's own closure; at
`-O2` it reports none.

`poly1305_vectors_test.mdk` holds that `mac` over `aad`, zeros to a multiple of 16,
`ct`, zeros to a multiple of 16 and the two 8-byte little-endian lengths, under
the first 32 bytes of the ChaCha20 block with counter 0, equals `tag` for all
256 valid cases (RFC 8439 § 2.8). The 69 invalid cases are counted, not graded:
they belong to the AEAD. The 256 cross as follows, by `ct` length: 0 bytes, 2;
1 to 15, 30; exactly 16, 32; over 16, 192 (167 of all are positive multiples of
16). By flag: `EdgeCasePoly1305` 84, `EdgeCasePolyKey` 20, `Ktv` 1. No test types a
vector byte.

The vectors do not hold the final reduction's subtraction. With the subtraction
removed (M-P2) all 256 cases still pass, so the suite has no case whose
accumulator reaches `p`. The test "the final reduction subtracts p exactly when
the accumulator is at least p" builds both sides from the arithmetic: under the
key whose `r` is 2 and whose pad is zero, one full block of value `m` leaves
`2 * (m + 2^128)`, and `m` of `2^128 - 1`, `2^128 - 2` and `2^128 - 3` give 3, 1
and `2^128 - 6`. That test is what reds M-P2.

Poly1305 returns no verdict computed from a secret, so it has no declassification
wrapper.

### ChaCha20-Poly1305

`lib/chacha20_poly1305.mdk` is the module TLS will call. It has five entries.
`aeadKeyFromBytes` (exactly 32 bytes) and `aeadNonceFromBytes` (exactly 12)
return an `Err` naming the length for any other, and are the only constructors
of the opaque `AeadKey` and `AeadNonce`, each of which wraps the `lib.chacha20`
type of the same size, so a cipher key is not an AEAD key. `seal key nonce aad
plaintext` gives `ct ++ tag` (the plaintext's length plus 16 bytes) as a
`Result String Bytes`: the `Err` is only for a plaintext of more than 2^32 - 1
blocks of 64 bytes. `open key nonce aad sealed` gives `Some plaintext` or
`None`, and `None` is the one failure value for every reason: a sealed input
shorter than 16 bytes, a wrong tag, a wrong `aad`, a wrong key, a wrong nonce.
No plaintext leaves the module before the tag is verified, and nothing
exported returns unverified plaintext. The one-time key is the first 32 bytes
of ChaCha20 block 0, the cipher starts at block 1, and the tag is Poly1305 over
`aad`, zeros to a multiple of 16, the ciphertext, zeros to a multiple of 16,
and the 8-byte little-endian lengths of `aad` and of the ciphertext (RFC 8439
§ 2.8).

The tag check is `tagCheck key nonce aad sealed`, an audited entry that returns
an `Int`, 1 for a verified tag and 0 for any other input (and 0 for a sealed
input under 16 bytes). It recomputes the tag, xors it with the received tag
into an accumulator over all 16 bytes, and reduces the accumulator to a bit with
`U32` subtraction, a shift and a mask: no `if`, `match` or `&&` sees a byte of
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
toolchain the probe has no finding at `-O0` or at `-O2`; its 96 `taint` lines
per level (the first and last byte of each sealed output, and the two verdict
bits) are non-zero, the bytes 255 and the bits 1, so the secret reached each;
`gc 0` holds; and the 72 declassified `out` lines (each sealed output, then the
bits 1 and 0) equal the library's over the same public inputs. At `-O0`
memcheck also reports two errors that the harness does not judge, because their
innermost frame is the probe's own code; at `-O2` it reports none.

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
returns a copy memcheck treats as defined, `ctVbits` reads the undefined-bit
mask, `ctGcCount` reads the collector's collection count, and `ctUninitByte`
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
  survives there is a real one (C3, C4, C5, C10).
- **`O0`: an error is a finding unless its innermost frame is the probe's own
  code.** The probe's own code is `mdk_program_main`, a function of the probe's
  module (the stem of its file name) and a function the IR assigns to
  `program`. At `-O0` the source branch exists, so a secret `if` is seen (C2).
  The probe's own code is excused because the `Int` return of an FFI call is
  range-checked in the caller with a branch, which fires on `ctTaint`'s result.
  An audited frame is not required, because a tail call removes the caller's
  frame from the stack (C11).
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
  values: the `32` in `U32.rotateLeft` is one (C1).
- **Origin.** An error whose undefined value memcheck traces to something other
  than the `ctTaint` client request is a finding at either level (C9).
- **Liveness.** Every `taint` line of the probe is non-zero, so the secret
  reached that output (C7).

The harness also requires exactly one `gc 0` line and exit code 0 from the
probe, and requires the no-taint run to have no memcheck error and no non-zero
`taint` line. Those checks, and the check that memcheck's `ERROR SUMMARY`
count equals the number of errors read from its log, are in the code and no
control was seen red without them, so they are not claimed.

`withToolchain` fails, and does not skip, when `valgrind`,
`valgrind/memcheck.h` or `clang` is missing, and names it.

The controls were seen red on x86_64 Linux with
`valgrind-3.24.0` and `Debian clang version 21.1.8 (++20251221033036+2078da43e25a-1~exp1~20251221153213.50)`,
as `valgrind --version` and `clang --version` print them.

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
- **A division reached other ways.** Division is judged in the kept IR of the
  `-O0` build, over the direct calls from the audited modules' functions.
  Indirect calls, through a closure or a register, are not followed.
- **A secret the probe did not mark.** `ctTaint` marks the low byte of an
  `Int`, so a secret `Bytes` is marked byte by byte. The harness judges what
  reaches a branch, an address or a division, not what a secret was.
- **A path the probe did not run.** A probe exercises only the inputs and the
  length classes it runs.
- **The probe's own code at `-O0`.** An error whose innermost frame is the
  probe's code is not judged there, and is judged at `-O2`.
- **A secret branch in a local function an audited function lifts, at `-O0`.**
  The emitter gives a `where`-bound or `let`-bound function a symbol that does
  not decode to its module, and the kept IR tags it `program`, which the rule
  above reads as the probe's own code. Measured on the AEAD: an early-exit
  compare written as a `where`-bound `go` gave two `Conditional jump` errors
  with that frame innermost and `lib.chacha20_poly1305.differences` and
  `tagCheck` below it, and no `O0` finding for them; the mutant was red there
  only through the liveness arm, the verdict bits having lost their taint, and
  at `-O2`, where every error is a finding. A secret branch in such a function
  that keeps the taint on its result would be seen at `-O2` only if clang does
  not turn it into `cmov`. No test holds the case. The audited `lib/` modules do
  have local functions (`row` in `lib/chacha20.mdk`, `byte` in `lib/words.mdk`, a
  `where` in `lib/hkdf.mdk`); no probe has a memcheck error at `-O2`, where every
  error is a finding, so none of them holds a branch that survives there.
- **The stdlib's `U32` operations.** They are audited as called from the
  audited modules, by the probe's inputs. They are not proved.
- **A secret `Bytes` output.** `Bytes` carries `Eq`, so a caller outside the
  audit can compare a secret with `==`.
- **Security or audit by anyone else.** Nothing here has been audited by
  anyone else.

## Claims ledger

One row per claim that holds now. The test file is where it is checked. The
control is a change, made to a copy of the code or to the data, that turns the
test red; each was run red and reverted when this ledger was written. A claim
with no row below is not made. `K<n>` is the title prefix of a test in
`xcrypto/test/boundary_test.mdk`, which holds 78 tests: K1 to K73, two pins, a
pin-reader test, a walk test and the real-tree test. `C<n>` is the title prefix
of a test in `xcrypto/test/constant_time_test.mdk`, which holds 16 tests: C1 to
C11, the `HKDF` test, the `Words` test, the `ChaCha20` test, the `Poly1305` test
and the `AEAD` test.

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
| `xcryptoBoundary` lets `vartime/` load `lib/`. K39, K51, K52. | `xcrypto/test/boundary_test.mdk` | `lib` dropped from `vartime`'s `imports` row: K39, K51 and K52 go red. |
| `xcryptoBoundary` leaves `Arbitrary` off its vetted list, because its `arbitrary` is `Unit -> <Rand> a`. K37. | `xcrypto/test/boundary_test.mdk` | `"Arbitrary"` added to `pureIfaces`: K37 and pin 1 go red. |
| Pin 1: only `stdlib/core.mdk` declares an interface, its interfaces are exactly `pureIfaces` plus `Arbitrary`, and only `Arbitrary`'s declaration names a host label, which is `Rand`. The declarations are read under an attribute too. | `xcrypto/test/boundary_test.mdk` | `"Generic"` dropped from `pureIfaces`: pin 1 goes red. A stdlib module added that declares an interface: pin 1 goes red. `display : a -> <Stdout> String` in a copy of `core.mdk`: pin 1 goes red. |
| Pin 2: no stdlib `data`, `newtype` or `type` declaration writes a host label in a row, and exactly five of them write a row at all. The declarations are read under an attribute too. | `xcrypto/test/boundary_test.mdk` | a stdlib module added that holds `type Probe = Unit -> <Clock> Int`: pin 2 goes red. `@deprecated "x"` over `export type Hidden = Unit -> <Clock> Float` added to a copy of a stdlib module: pin 2 goes red. |
| The pins' own readers see an interface and a type declaration under an attribute, and under two stacked attributes. | `xcrypto/test/boundary_test.mdk`, the test "pin readers" | the reader that strips attributes returning the attribute node: "pin readers" goes red. The reader stripping one level only: "pin readers" goes red. |
| `checkBoundary` is an `Err` when the project has no `medaka.toml` under the root, so a wrong root cannot read as absent pure directories. K40. | `xcrypto/test/boundary_test.mdk` | the manifest test replaced by a test that the project directory exists: K40 goes red. |
| `xcrypto/lib` holds exactly the `.mdk` modules the real-tree arm names (today `lib/chacha20.mdk`, `lib/chacha20_poly1305.mdk`, `lib/hkdf.mdk`, `lib/poly1305.mdk` and `lib/words.mdk`), the checker scans that many and finds nothing in them, and `xcrypto/vartime` does not exist. A slice that adds a module to `lib/` adds its name to the arm's list. | `xcrypto/test/boundary_test.mdk`, the arm named "real tree" | a fourth module, `lib/zz_extra.mdk`, added under `xcrypto/lib/` and not named: the arm goes red (it prints the two lists). A host row (`hostCall : Unit -> <IO> Unit`) added to `lib/hkdf.mdk`, to `lib/chacha20.mdk`, to `lib/poly1305.mdk` or to `lib/chacha20_poly1305.mdk`: the arm goes red with findings that name the module and `IO`. |
| `lib/hkdf.mdk` agrees with the Wycheproof HKDF suite: all 86 cases are graded, 83 `valid` ones equal their `okm` and the 3 `invalid` ones, each flagged `SizeTooLarge` with `size` 8161, are refused. The counts 86, 83, 3 and 3 are asserted, so a suite that loads empty cannot pass. Native only (see "Running the tests"). | `xcrypto/test/hkdf_vectors_test.mdk`, the test "every case of hkdf_sha256_test.json" | Expand's block counter starting at 0 (M-H1): that test goes red. `maxLength` raised to 8161 (M-H2): that test and "expand refuses" go red. |
| `expand` refuses a size below 0 or above 8160 with an `Err` naming the range, and gives 0 and 8160 bytes for 0 and 8160. `prkFromBytes` refuses fewer than 32 bytes and accepts 32 and 100. | `xcrypto/test/hkdf_vectors_test.mdk`, the tests "expand refuses a size outside 0 to 8160" and "prkFromBytes refuses fewer than 32 bytes" | `maxLength = 8161`: the first goes red. `hashWidth = 0`: the second goes red. |
| `Prk` has no `Eq`, `Debug` or `Display`: `==`, `debug` and interpolation of one fail `medaka check` with the missing impl named, in a scratch project that holds a copy of `lib/hkdf.mdk` and that checks clean for an honest use. The same three uses check clean once the copy is given the three impls, so the fixture can go red. | `xcrypto/test/hkdf_vectors_test.mdk`, the test "must-refuse" | `impl Eq Prk` added to the real `lib/hkdf.mdk`: that test goes red. (`deriving Eq` does not compile, since `HmacSha256Key` has no `Eq`, so the control is an `impl`.) |
| `lib/chacha20.mdk` agrees with the Wycheproof ChaCha20-Poly1305 suite: all 325 cases load, and for every one of the 256 valid cases (each with a 96-bit nonce) `encrypt key nonce 1 msg` equals `ct`. The 69 invalid cases are counted, not graded. The counts 325, 256 and 69 are asserted, so a suite that loads empty cannot pass. Native only. | `xcrypto/test/chacha20_vectors_test.mdk`, the test "every valid case of chacha20_poly1305_test.json" | one double round dropped (M-C1, `go 9`): that test goes red. One rotation amount of the quarter round changed, 16 to 12 (M-C2): that test goes red. The byte order of `storeLE` reversed, or of `loadLE`, in `lib/words.mdk`: that test goes red. |
| The 256 valid cases cross the test by `msg` length (0: 2, 1 to 63: 111, exactly 64: 29, over 64: 114) and by flag (`Pseudorandom` 120, `Ktv` 1, `EdgeCaseCiphertext` 24), so no class is graded over zero cases. | `xcrypto/test/chacha20_vectors_test.mdk`, the test "the valid cases cross by message length class and by flag" | the cases counted over every case, not the valid ones: that test goes red (31, 151, 29, 114 for 2, 111, 29, 114). |
| `keyFromBytes` accepts exactly 32 bytes and `nonceFromBytes` exactly 12 (31, 33, 0 and 11, 13, 8 are an `Err` naming the length). `encrypt` accepts a message that ends at block 4294967295 and gives an `Err` for one that needs a block past it. `encrypt` of zeros is the keystream of consecutive blocks, cut to the message length. | `xcrypto/test/chacha20_vectors_test.mdk`, the tests "a key of 32 bytes and a nonce of 12", "encrypt refuses a message that runs past block 4294967295" and "encrypt of zeros" | `keyLength` 31: the key test goes red (and the rest of the file with it). The counter bound raised by one: "encrypt refuses" goes red. The block counter's step dropped (`block key nonce counter` for every block): "encrypt of zeros" and the vectors test go red. |
| `Key` has no `Eq`, `Debug` or `Display`: `==`, `debug` and interpolation of one fail `medaka check` with the missing impl named, in a scratch project that holds copies of `lib/chacha20.mdk` and `lib/words.mdk` and that checks clean for an honest use. The same three uses check clean once the copy is given the three impls. | `xcrypto/test/chacha20_vectors_test.mdk`, the test "must-refuse" | `impl Eq Key` added to the real `lib/chacha20.mdk`: that test goes red, with `no impl of Eq for Key` missing from the output. |
| Constant time, HKDF: `extract` and `expand` over a tainted salt (16, 64 and 65 bytes), tainted input keying material and a tainted PRK, for outputs of 20, 32, 42 and 96 bytes, have no finding at `-O0` or `-O2`, every `taint` line is non-zero, and the declassified outputs equal the library's. This answers design § 8 measurement 1 for `crypto.hmac` and `crypto.sha256`. The `HKDF` test. | `xcrypto/test/constant_time_test.mdk` | a secret `if` on the first IKM byte in `extract`: red at `-O0` (three findings in `lib.hkdf.extract`), green at `-O2` (clang makes the branch a `cmov`). A `panic` guard on a secret bit of that byte: red at `-O0` and at `-O2` (three findings each). |
| Constant time, words: `loadLE` and `storeLE` over 16 tainted bytes, loaded as four words, increased and stored in three shapes, have no finding at `-O0` or `-O2`, every one of the six `taint` lines is 255, and the declassified outputs equal the library's. The `Words` test. | `xcrypto/test/constant_time_test.mdk` | a secret `if` on the fourth byte of a word in `loadLE`: red at `-O0` (four findings in `lib.words.loadLE`) and at `-O2` (four findings), so clang did not turn that branch into a `cmov`. A `panic` guard on that byte (`== 1`, a value the probe's bytes do not hold): red at `-O0` and at `-O2`, four findings each. |
| Constant time, ChaCha20: `block` and `encrypt` over a tainted key and tainted messages of 0, 1, 63, 64, 65 and 130 bytes have no finding at `-O0` or `-O2`, the 12 `taint` lines are 255, and the declassified outputs equal the library's. The `ChaCha20` test. | `xcrypto/test/constant_time_test.mdk` | a secret `if` on a state word in `quarter` (`if U32.toInt q.b > 100`): red at `-O0` (8 findings in `lib.chacha20.quarter`) and at `-O2` (16). A `panic` guard on a state word (`== 123456789`): red at `-O0` (8 findings) and at `-O2` (16). The same `if` and `panic` mutants in `lib/words.mdk` are red under this row too, at both levels. |
| `lib/poly1305.mdk` agrees with the Wycheproof ChaCha20-Poly1305 suite: all 325 cases load, and for every one of the 256 valid cases (each with a 96-bit nonce) `mac` over the RFC 8439 § 2.8 input, under the first 32 bytes of block 0 of `lib/chacha20.mdk`, equals `tag`. The 69 invalid cases are counted, not graded. The counts 325, 256 and 69 are asserted, so a suite that loads empty cannot pass. Native only. | `xcrypto/test/poly1305_vectors_test.mdk`, the test "every valid case of chacha20_poly1305_test.json" | the final reduction always subtracting `p` (M-P1): that test goes red. The clamp of `r` widened to the limb mask `0x3ffffff` in every limb (M-P3): that test goes red. A limb mask widened to 27 bits, or one carry of the chain dropped: that test and the reduction test go red. The final reduction never subtracting (M-P2) leaves it green: see the next row. |
| The 256 valid cases cross the test by `ct` length (0: 2, 1 to 15: 30, exactly 16: 32, over 16: 192; positive multiples of 16: 167) and by flag (`EdgeCasePoly1305` 84, `EdgeCasePolyKey` 20, `Ktv` 1), so no class is graded over zero cases. The 69 invalid cases are counted. | `xcrypto/test/poly1305_vectors_test.mdk`, the tests "the valid cases cross by ciphertext length class and by flag" and "the invalid cases are counted" | the cases counted over every case, not the valid ones: the crossing test goes red (31, 30, 52, 212, 187 for 2, 30, 32, 192, 167). |
| The final reduction subtracts `p` exactly when the accumulator is at least `p`: one block under the key whose `r` is 2 and whose pad is zero gives the tags 3, 1 and `2^128 - 6` for `m` of `2^128 - 1`, `2^128 - 2` and `2^128 - 3`. The Wycheproof suite does not hold this. | `xcrypto/test/poly1305_vectors_test.mdk`, the test "the final reduction subtracts p" | the reduction never subtracting (M-P2): that test goes red, alone. Always subtracting (M-P1): it goes red with the vectors and the empty-message test. A carry dropped, or a limb mask widened: it goes red with the vectors. |
| `oneTimeKeyFromBytes` accepts exactly 32 bytes (31, 33 and 0 are an `Err` naming the length), the tag has 16 bytes, and the tag of the empty message is the key's last 16 bytes (the pad, since the accumulator stays zero). | `xcrypto/test/poly1305_vectors_test.mdk`, the tests "a one-time key of 32 bytes" and "the tag of the empty message" | M-P1 reds the empty-message test (`7e80...` for `7980...`). |
| `OneTimeKey` has no `Eq`, `Debug` or `Display`: `==`, `debug` and interpolation of one fail `medaka check` with the missing impl named, in a scratch project that holds copies of `lib/poly1305.mdk` and `lib/words.mdk` and that checks clean for an honest use. The same three uses check clean once the copy is given the three impls. | `xcrypto/test/poly1305_vectors_test.mdk`, the test "must-refuse" | `impl Eq OneTimeKey` added to the real `lib/poly1305.mdk`: that test goes red, with `no impl of Eq for OneTimeKey` missing from the output. |
| Constant time, Poly1305: `mac` over a tainted one-time key and tainted messages of 0, 1, 15, 16, 17 and 64 bytes has no finding at `-O0` or `-O2`, the 12 `taint` lines are 255, and the declassified tags equal the library's. The `Poly1305` test. | `xcrypto/test/constant_time_test.mdk` | a secret `if` on the first limb of a message block in `step` (`if U64.toIntTruncating m.l0 > 100`): red at `-O0` (findings in `lib.poly1305.step`). A `panic` guard on that limb (`== 44390821`): red at `-O0` (4 findings in `lib.poly1305.step`) and at `-O2` (4 findings). |
| `lib/chacha20_poly1305.mdk` agrees with the Wycheproof ChaCha20-Poly1305 suite: all 325 cases load and are graded. The 256 valid cases `seal` to `ct ++ tag` and `open` it back to `msg`; the 9 `InvalidNonceSize` cases are refused by `aeadNonceFromBytes`; the other 60 invalid cases, all `ModifiedTag`, are refused by `open`. The counts 256, 9, 60 and 325, and the flag counts of the section above, are asserted, so a suite that loads empty cannot pass. Native only. | `xcrypto/test/aead_vectors_test.mdk`, the tests "every case of chacha20_poly1305_test.json" and "the cases cross by result and by flag" | M-A1, the length block of § 2.8 omitted: the first goes red (`tcId 1: seal differs from ct ++ tag`). M-A2, the padding after `aad` omitted: the first goes red. M-A3, `tagCheck` over the first 15 tag bytes only: the first goes red (`tcId 159: an invalid case opened to plaintext`), and the byte-change test too. M-A4, `open` returning the plaintext without the tag check: the first goes red (`tcId 146: an invalid case opened to plaintext`), with the byte-change test and the short-input test. |
| `aeadKeyFromBytes` accepts exactly 32 bytes and `aeadNonceFromBytes` exactly 12 (every other length from 0 to 200 is an `Err`, the message naming the length). A sealed input of 0 to 16 bytes under a wrong tag gives `None` from `open` and 0 from `tagCheck`. Opening is `None` after any one byte of the 87-byte sealed input, the `aad`, the key or the nonce is changed, or the last byte is removed, and `seal` then `open` is the identity over twelve length classes. | `xcrypto/test/aead_vectors_test.mdk`, the tests "a key of 32 bytes and a nonce of 12", "a sealed input of 0 to 16 bytes", "open returns None when any byte" and "seal then open gives the plaintext back" | M-A3 reds the byte-change test (byte 86, the last tag byte, opens). M-A4 reds the short-input test (`Some (Bytes "")` for `None`). |
| `AeadKey` and `AeadNonce` have no `Eq`, `Debug` or `Display`: `==`, `debug` and interpolation of either fail `medaka check` with the missing impl named (six messages), in a scratch project that holds copies of `lib/chacha20_poly1305.mdk`, `lib/chacha20.mdk`, `lib/poly1305.mdk` and `lib/words.mdk` and that checks clean for an honest use. The same uses check clean once the copy is given the impls. | `xcrypto/test/aead_vectors_test.mdk`, the test "must-refuse" | `impl Eq AeadKey` added to the real `lib/chacha20_poly1305.mdk`: that test goes red. `impl Eq AeadNonce` the same. |
| Constant time, AEAD: `seal` over a tainted key and a tainted plaintext, and `tagCheck` over a tainted key, for plaintexts of 0, 1, 63, 64, 65 and 130 bytes and `aad` of 0, 1, 16 and 17 bytes, have no finding at `-O0` or `-O2`; the 96 `taint` lines are non-zero; and the 72 declassified `out` lines equal the library's, the verdict bits being 1 for the sealed input and 0 for the one with its last byte changed. The `AEAD` test. | `xcrypto/test/constant_time_test.mdk` | a secret `if` in the tag check (`if U32.toInt acc > 255 then 0 else ...` in the reduction of the tag difference to a bit): red at `-O0` (2 findings in `lib.chacha20_poly1305.tagCheck`), none at `-O2`. A `panic` guard on that value (`== 77`): red at `-O0` (2 findings) and at `-O2` (2 findings). An early-exit compare (a top-level recursive function that returns at the first differing byte): red at `-O0` (2 `Conditional jump` findings in `lib.chacha20_poly1305.compareFrom`, and 48 liveness findings, the verdict bits having lost their taint) and at `-O2` (50 findings). The same early-exit compare in a `where`-bound local function is red at `-O0` through the liveness findings alone: see "What the harness does not prove". |
| A group's keys other than `tests` are in `Group.params`, a case's in `Case.fields`. | `xcrypto/testkit/wycheproof_test.mdk`, the test "a synthetic suite parses to its cases, verdicts and fields" | `params` built without the key `type`: that test goes red. |
| Every vendored file is the file its ledger row names: same SHA-256 and byte count, no file without a row, no row without a file. The ledger pins the upstream commit and each row's upstream path. 21 files: 20 suites and the `LICENSE`. | `xcrypto/test/vector_provenance_test.mdk`, `xcrypto/testkit/provenance_test.mdk` | one byte of `hkdf_sha256_test.json` changed, a file `extra_test.json` added, `x25519_test.json` removed: each reds "every vendored file is its ledger row". The ledger's `commit` changed: "the ledger pins the upstream commit and each row's upstream path" goes red. |
| The loader reads all 20 suites into typed cases, and the cases of each suite number its `numberOfTests`. Today those counts sum to 5032; no test asserts the sum. | `xcrypto/testkit/wycheproof_test.mdk` | `x25519_test.json` removed: "20 suites load" goes red. Its `numberOfTests` raised by one: "every suite holds numberOfTests cases" goes red. |
| The `tcId`s of a suite are unique. | `xcrypto/testkit/wycheproof_test.mdk` | a `tcId` of `x25519_test.json` repeated: "tcIds are unique within every suite" goes red. |
| A `result` that is not `valid`, `invalid` or `acceptable` is an `Err` naming the suite and the `tcId`. | `xcrypto/testkit/wycheproof_test.mdk` | `verdictOf` made to answer `Acceptable` for an unknown `result`: the two unknown-result controls go red. |
| Constant time, clean subject: a straight-line `U32` function that rotates (`mix`) has no finding at `-O0` or `-O2`, and its declassified output equals the same function computed in the test process. The division arm does not flag the divisor of `U32.rotateLeft`, which the kept IR computes as a register from the literal 32. C1. | `xcrypto/test/constant_time_test.mdk` | the division arm's constant chase removed, so that only a literal operand is constant: C1 goes red. |
| Constant time, `-O0`: a branch on a secret `U32` comparison is a finding that names the audited function (C2). At `-O2` the same subject has no finding, because clang makes the branch a `cmov`; C2 pins that observation. | `xcrypto/test/constant_time_test.mdk` | the `-O0` rule judging no error: C2, C3, C4, C5, C10 and C11 go red. |
| Constant time, `-O2`: every memcheck error is a finding, for a panic guard on a secret bit (C3), an array read at a secret index (C4), `Int` `+` on two secret bytes (C5) and an allocation sized by a secret byte (C10). Each is a finding at `-O0` too. | `xcrypto/test/constant_time_test.mdk` | the `-O2` rule judging no error: C3, C4, C5 and C10 go red. |
| Constant time, tail calls: a secret branch in an un-audited helper that audited code tail-calls is a finding at `-O0`, though the tail call removes the audited frame from the stack (C11). At `-O2` the same subject has no finding; C11 pins that. | `xcrypto/test/constant_time_test.mdk` | the `-O0` rule as "an audited frame is required": C11 goes red. |
| Constant time, division: a division by a public non-literal in an audited function is a finding of the division arm and of no other arm (C6). | `xcrypto/test/constant_time_test.mdk` | the division arm removed: C6 goes red. |
| Constant time, inlining: an audited entry that is not marked `@noinline` is inlined into the probe, and that is a finding of the inlining arm and of no other arm (C8). | `xcrypto/test/constant_time_test.mdk` | the inlining arm removed: C8 goes red. |
| Constant time, liveness: a probe whose `taint` line is read after declassifying is a finding at both levels, so a taint lost before the output is not a pass (C7). | `xcrypto/test/constant_time_test.mdk` | the `taint` line check removed: C7 goes red. |
| Constant time, origin: a probe that reads a byte nobody wrote is a finding at both levels, because memcheck traces it to the allocation and not to the shim (C9). | `xcrypto/test/constant_time_test.mdk` | the origin arm made to accept every error: C9 goes red. |
| `parseMemcheck` reads each error's first line, its origin and its own stack, in order, and not the stack lines of its origin. | `xcrypto/testkit/ct_audit_test.mdk`, the test "parseMemcheck: each error's kind, origin and own stack, in order" | the stack taken as every line of the error's block: that test goes red. |
| `decodeSymbol` reads the module id and binding of a `mdk.user` and of a `mdk.worker.raw` symbol. | `xcrypto/testkit/ct_audit_test.mdk`, the test "decodeSymbol: the module id and binding of a raw worker and a wrapper" | the module part decoded with its `m` kept: that test goes red. |
| `divisionFindings` follows direct calls from the audited modules' functions and flags a non-literal divisor in them and not a literal one. It flags nothing in a function no audited function calls. | `xcrypto/testkit/ct_audit_test.mdk`, the test "divisionFindings: a non-literal divisor in the direct-call closure, not a literal one" | calls not followed: that test goes red. |
| `entryFindings` accepts a `noinline` entry called from outside the audited modules, and finds one that is not marked `noinline` and one no outside function calls. | `xcrypto/testkit/ct_audit_test.mdk`, the two `entryFindings` tests named "a noinline entry called from the probe is clean" and "an entry not marked noinline and called from no probe code" | the `noinline` check removed: the second test goes red. Symbol decoding broken as above: both go red. |
| `levelFinding` at `-O0` does not judge an error whose innermost frame is the probe's own code, for `mdk_program_main`, a symbol that names the probe's module and a function the IR attributes to the probe's module. | `xcrypto/testkit/ct_audit_test.mdk`, the test "levelFinding O0: an error whose innermost frame is the probe's is unjudged" | `mdk_program_main` not counted as the probe's: that test goes red. |
| `levelFinding` at `-O0` judges any other error, and names the audited frame when the stack has one. | `xcrypto/testkit/ct_audit_test.mdk`, the test "levelFinding O0: any other error is a finding, naming an audited frame when it has one" | an audited frame required: that test goes red. |
| `withToolchain` fails, and does not skip, when `valgrind`, `clang` or `valgrind/memcheck.h` is missing, and the failure names the tool. | `xcrypto/testkit/ct_audit_test.mdk`, the test "withToolchain: a missing valgrind, clang or memcheck.h fails naming it" | a missing tool answering `Pass`: that test goes red. |

## What is not claimed

- **Constant time, or any timing property, of any primitive beyond the
  audit's run.** The `HKDF`, `Words`, `ChaCha20`, `Poly1305` and `AEAD` rows hold that
  the harness found nothing for their probes' inputs and length classes. Nothing here measures time. The contract is design
  § 6 and "Constant time" above, and the limits of the audit harness are listed
  there under "What the harness does not prove": native engine only, the
  receipt's toolchain, the collector held off, a non-LTO link, `cmov` accepted
  at `-O2`, division judged in the IR closure of direct calls, secret `Bytes`
  outputs carrying `Eq`, and the rest of that list.
- **The security or correctness of any primitive.** HKDF agrees with its 83
  valid vectors and refuses its 3 invalid ones, ChaCha20 and Poly1305 each
  agree with the 256 valid ChaCha20-Poly1305 vectors, and the AEAD agrees with
  all 325 of its cases, which shows agreement with those vectors, not that the
  implementation is safe. The Poly1305 vectors do
  not reach the final subtraction of `p`; one constructed test does, for one
  `r`. The bounds table of `lib/poly1305.mdk` is an argument written in a
  comment, and no test holds it. ChaCha20 is not checked by
  itself against RFC 8439 § 2.3.2 or against the 69 invalid cases, which
  belong to the AEAD.
- **HKDF's, ChaCha20's, Poly1305's or the AEAD's output as a secret.** `expand`,
  `block`, `encrypt`, `mac`, `seal` and `open` return `Bytes`, which carries `Eq`,
  `Debug` and `Hashable`; a caller can compare a tag or a plaintext with `==`.
  Only `Prk`, `Key`, `OneTimeKey`, `AeadKey` and `AeadNonce` are opaque.
- **Nonce uniqueness or replay protection.** `seal` does not know whether a key
  and nonce were used before. The caller owns that, and a repeated nonce under
  one key breaks the AEAD (see "ChaCha20-Poly1305").
- **That `open`'s branch leaks nothing.** `open` branches once on the verdict
  bit, and a caller sees that branch's outcome by design. The audit does not
  enter `open`, so it holds nothing about it beyond the bit being the only
  thing it branches on, which is read from the source, not tested.
- **That `lib/` is held to more than the checker's rules and the `HKDF`,
  `Words`, `ChaCha20`, `Poly1305` and `AEAD` rows.** `vartime/` does not exist.
  The facts the tests hold about `lib/` are the real-tree row and the rows of
  those five modules above.
- **`u64` as an audited module.** No row audits it: the harness cannot list it,
  because `u64.decimal` is a division root with a non-literal divisor. The
  `U64` operations `lib/poly1305.mdk` calls are judged as callees, by the
  Poly1305 probe's inputs, and the stdlib is unchanged.
- **The vectors under the interpreter.** The test files here run natively only,
  so the interpreter's HKDF, ChaCha20, Poly1305 and AEAD are not graded against the
  vectors by a test.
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
- **A dependent project's own file, or a dependency's name.** The loader
  resolves a module's imports against a dependency named like the import's first
  segment, then the module's owning root, then the entry's directory, the
  project root and the stdlib. So a project that depends on `xcrypto` and has a
  file named like a module a pure module imports loads that file in its place
  when it is the entry. A dependency of that project named like an allowed
  directory (`lib`) or like a stdlib directory (`crypto`) replaces such an import
  too: in a probe, `medaka run` of a dependent whose manifest names
  `lib = "../evil"` exited 7, and `check --json` of one that names
  `crypto = "../evil"` listed the dependency's `sha256.mdk` in place of the
  stdlib's. `xcrypto` walks only its own tree and cannot see either. The cause
  is the loader, not the checker.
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
- **That this runs in CI.** No gate or workflow names `xcrypto`. See "Running
  the tests".
