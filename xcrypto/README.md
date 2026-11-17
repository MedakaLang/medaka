# xcrypto/

The cryptographic primitives the stdlib does not carry, for a future TLS 1.3
client written in Medaka. It is a separate project, outside the stdlib, so
nothing here reads as a recommendation to depend on it. The design, and the
reasons for each decision, are in [docs/design/TLS-DESIGN.md](../docs/design/TLS-DESIGN.md).

## Status: nothing is implemented

There is no cryptographic code in this project. `xcrypto/lib/` and
`xcrypto/vartime/` do not exist: a project is created with its first module,
and its boundary test with it (design § 8). What exists is phase 0, the
machinery the primitives will be checked by.

| Path | Holds |
|---|---|
| `xcrypto/testkit/boundary.mdk` | the boundary checker: decides whether a project's pure directories are pure, and `xcryptoBoundary`, the instance for this project |
| `xcrypto/testkit/source_scan.mdk` | the checker's two readers: source text with comments and literal contents blanked, and the host labels named in a line of type text |
| `xcrypto/testkit/provenance.mdk` | the ledger check: decides whether vendored vector files are the files their ledger rows name |
| `xcrypto/testkit/wycheproof.mdk` | the loader: reads a Wycheproof suite into typed cases |
| `xcrypto/testkit/scratch.mdk` | test support: builds scratch trees and grades a `Report`; imported by the tests only |
| `xcrypto/test/` | the tests that apply the checkers to the real tree, and `VECTORS.toml`, the ledger |
| `xcrypto/test/vectors/wycheproof/` | 20 vendored Wycheproof suites and their `LICENSE` |

The pure directories the primitives will live in are `lib/` and `vartime/`.
`xcryptoBoundary` names both and allows them no host label. It fences `lib/`
from `vartime/`, and both from the test kit, as the claims below state.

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

The same form runs each test file in the ledger below. The boundary tests
spawn `medaka check`, so they need the built `./medaka`.

## Claims ledger

One row per claim that holds now. The test file is where it is checked. The
control is a change, made to a copy of the code or to the data, that turns the
test red; each was run red and reverted when this ledger was written. A claim
with no row below is not made. `K<n>` is the title prefix of a test in
`xcrypto/test/boundary_test.mdk`, which holds 41 (K1 to K41).

The boundary checker reads every module under a pure directory six ways. Each
way is a function of `boundary.mdk`; each control below replaces that
function's result with nothing, and the tests that go red are the ones that
exercise it.

| Claim | Test file | Control that reds |
|---|---|---|
| **Scan 1, checked binding types.** The type `medaka check` prints for each top-level binding, inferred or written, private or exported, with aliases expanded, names no host label; a module that fails `check` is a finding. K1 (a written row), K2 (an inferred row), K3 (a private binding), K4 (an alias holding a row), K9 (a module that does not typecheck). | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | `bindingFindings` returns `[]`: K1, K2, K3, K4, K6, K7, K10, K13, K22, K30, K38 and K41 go red. `checkModule` returns no finding for a failing `check`: K9 goes red. |
| **Scan 2, written rows.** A row written in a type signature, or anywhere in a `data`, `newtype`, `type`, `extern`, `interface`, `effect`, `impl`, `prop` or `test` declaration, names no host label. K5 (a data field), K8 (an extern), K17 (a newtype field), K18 to K20 (a row after a raw string ending in a backslash, after a triple-quoted string holding a quote, and after an interpolation holding an escaped quote). | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | `declFindings` returns `[]`: K5, K8, K17, K18, K19 and K20 go red. |
| **Scan 3, impls.** An `impl` of an interface that is not on the vetted list and not declared in the same pure tree is a finding. K15 (an unvetted interface), K16 (vetted, and tree-local, interfaces pass), K37 (`Arbitrary`). | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | `implFindings` returns `[]`: K15 and K37 go red. |
| **Scan 4, imports and the closed import world.** A pure module imports only stdlib modules and the module prefixes its directory's `imports` row lists, and nothing a fence names. K11 and K34 to K36 (fenced), K23 to K28 (a module outside the allowed prefixes, reached directly or through another module), K33 (an allowed import passes). | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | `importFindings` reads no import: K11, K21, K23 to K28 and K34 to K36 go red. |
| **Scan 5, tests.** A `test` declaration in a module that is not a `*_test.mdk` sibling is a finding. K29. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | `testFindings` returns `[]`: K29 goes red. |
| **Scan 6, literals.** A literal or comment still open at the end of a file is a finding, because the blanked text the scans 2 to 5 read is then unreliable. Held by the sibling test only; no K control covers it. | `xcrypto/testkit/boundary_test.mdk` | `literalFindings` returns `[]`: the test "literalFindings: a literal or comment open at the end of the file" goes red. |
| `xcryptoBoundary` fences `lib/` from `vartime/` (under both `vartime` and `xcrypto.vartime`) and from `testkit`, and `vartime/` from `testkit`. | `xcrypto/test/boundary_test.mdk` | `fences` emptied: K21, K34, K35 and K36 go red. |
| `xcryptoBoundary` lets `lib/` import `lib` and `vartime/` import `lib` and `vartime`, besides the stdlib. | `xcrypto/test/boundary_test.mdk` | `imports` emptied: K16, K23 to K28, K33 and K39 go red. |
| `xcryptoBoundary` vets 25 interfaces, every `stdlib/core.mdk` interface whose methods declare no host label, and leaves out `Arbitrary`, whose `arbitrary` is `Unit -> <Rand> a`. | `xcrypto/test/boundary_test.mdk` | `"Arbitrary"` added to `pureIfaces`: K37 goes red. |
| `checkBoundary` is an `Err` when the project has no `medaka.toml` under the root, so a wrong root cannot read as absent pure directories. K40. | `xcrypto/test/boundary_test.mdk` | the manifest test replaced by `True`: K40 goes red. |
| The real tree has no pure code yet: `xcrypto/lib` and `xcrypto/vartime` are absent, `scanned = 0`, no findings. This arm states a fact about the present and must be rewritten when `lib/` appears. | `xcrypto/test/boundary_test.mdk`, the arm named "real tree" | any module added under `xcrypto/lib/`: the real-tree arm goes red. |
| Every vendored file is the file its ledger row names: same SHA-256 and byte count, no file without a row, no row without a file. The ledger pins the upstream commit and each row's upstream path. 21 files, 20 suites and the `LICENSE`. | `xcrypto/test/vector_provenance_test.mdk`, `xcrypto/testkit/provenance_test.mdk` | one byte of `hkdf_sha256_test.json` changed; a file `extra_test.json` added; `x25519_test.json` removed; the ledger's `commit` changed: each goes red in `vector_provenance_test.mdk`. |
| The loader reads all 20 suites, 5032 cases in all (the sum of their `numberOfTests`), into typed cases; the cases in each suite equal its `numberOfTests`. | `xcrypto/testkit/wycheproof_test.mdk` | `x25519_test.json` removed: "20 suites load" goes red. `numberOfTests` of `x25519_test.json` raised by one: "every suite holds numberOfTests cases" goes red. |
| The `tcId`s of a suite are unique. | `xcrypto/testkit/wycheproof_test.mdk` | a `tcId` of `x25519_test.json` repeated: "tcIds are unique within every suite" goes red. |
| A `result` that is not `valid`, `invalid` or `acceptable` is an `Err` naming the suite and the `tcId`. | `xcrypto/testkit/wycheproof_test.mdk` | `verdictOf` made to answer `Acceptable` for an unknown `result`: the two unknown-result controls go red. |

## What is not claimed

- **Constant time, or any timing property.** No primitive exists to have one,
  and nothing here measures time. The contract is design § 6.
- **The security or correctness of any primitive.** None exists. Passing
  Wycheproof will show agreement with its vectors, not that an implementation
  is safe.
- **That `lib/` or `vartime/` is held to anything yet.** Both are absent. The
  design's intent for them (design § 6) is not checked here, and the one fact
  the tests hold is the real-tree row above.
- **That the boundary checker is a proof of purity.** It is a screen over
  source text and the output of `medaka check`. It has these limits.
  - `medaka check` prints no type for an impl method, whose row is written in
    the interface's own module. So an impl of an interface outside the vetted
    list is refused, and the list is a judgement, not a derivation (design
    § 2.1). The list is the 25 interfaces of `xcryptoBoundary`, read from
    `stdlib/core.mdk`.
  - A row written in a local `let` or `where` signature is seen only through
    the type `medaka check` prints for the enclosing top-level binding. A
    local signature naming `<Clock>` that the binding never uses shows
    nothing.
  - The bodies of an `impl`, a `prop` and a `test` are read as declaration
    text. A comparison whose operands are capitalised, such as
    `x < Foo.limit && x > 0`, can read as a row and give a false finding. That
    fails closed.
  - The scanner that blanks comments and literals is a second hand-written
    lexer, and it can disagree with the compiler's about where a literal ends.
    One known case is a digit run glued to letters before a character literal,
    as in `1b'"'`. Only a literal or comment left open at the end of the file
    is reported.
  - The closed import world does not handle one corner: an interface declared
    in the pure tree and imported from a stdlib module in the same file. It
    cannot occur today, because only `stdlib/core.mdk` declares an interface,
    and a program cannot declare an interface named like a prelude one.
  - A pure module may import the stdlib and its project's own pure
    directories, as `xcryptoBoundary` lists them, and nothing else. A
    `*_test.mdk` file under a pure directory is exempt from every scan,
    because no other module can import it.
- **That the vendored files equal upstream.** The tests hold that each file is
  the file its row names. No test fetches upstream.
- **That any of this runs in CI.** No gate or workflow names `xcrypto`. See
  "Running the tests".
