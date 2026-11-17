# xcrypto/

The cryptographic primitives the stdlib does not carry, for a future TLS 1.3
client written in Medaka. It is a separate project, outside the stdlib, so
nothing here reads as a recommendation to depend on it. The design, and the
reasons for each decision, are in [docs/design/TLS-DESIGN.md](../docs/design/TLS-DESIGN.md).

## Status: nothing is implemented

There is no cryptographic code in this project. `xcrypto/lib/` and
`xcrypto/vartime/` do not exist. What exists is phase 0 (design § 8): the
boundary checker that will judge the primitives, and the vendored Wycheproof
vectors with their loader.

| Path | Holds |
|---|---|
| `xcrypto/testkit/boundary.mdk` | the boundary checker: decides whether a project's pure directories are pure, and `xcryptoBoundary`, the instance for this project |
| `xcrypto/testkit/compiler_view.mdk` | what the checker reads: runs `medaka check`, `medaka check --json` and `medaka snapshot` on a module, and reads their output |
| `xcrypto/testkit/provenance.mdk` | the ledger check: decides whether vendored vector files are the files their ledger rows name |
| `xcrypto/testkit/wycheproof.mdk` | the loader: reads a Wycheproof suite into typed cases |
| `xcrypto/testkit/scratch.mdk` | test support: builds scratch trees and grades a `Report`; imported by the tests only |
| `xcrypto/testkit/boundary_test.mdk`, `compiler_view_test.mdk`, `provenance_test.mdk`, `wycheproof_test.mdk` | each module's tests, over synthetic input and over the real vectors |
| `xcrypto/test/boundary_test.mdk`, `xcrypto/test/vector_provenance_test.mdk` | the tests that apply the checkers to scratch trees and to the real tree |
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
`medaka check` and `medaka snapshot`, so they need the built `./medaka`. The 60
tests of `xcrypto/test/boundary_test.mdk` take 40 to 60 seconds; the other five
files take a few seconds each.

## What the checker is

`boundary.mdk` decides whether a project's pure directories are pure. A
directory is pure when no module under it performs or names a host effect.
`xcryptoBoundary` makes `lib/` and `vartime/` pure and allows them no host label
at all. It lets `lib/` load files from `lib/`, and `vartime/` from `lib/` and
`vartime/`. It fences `lib/` off from `vartime/` and from `testkit/`, and
`vartime/` off from `testkit/`.

The checker reads the compiler's own view of each pure module, one module at a
time, and has no lexer for source of its own:

- the types `medaka check` prints for every top-level binding, exported or
  private, signed or inferred, with aliases expanded;
- the parse, as `medaka snapshot --stages parse,comments` renders it;
- the files the loader opened for the module, as `medaka check --json` lists
  them.

The rules are numbered as in the module doc of `boundary.mdk`, which has no R4:

- **R0.** A module whose parse or loaded files the compiler cannot show is a
  finding.
- **R1.** Every row written in the parse names only allowed labels.
- **R2.** An impl is of a vetted interface or of one a pure directory declares.
- **R3.** No `test` or `prop` declaration outside a `*_test.mdk` sibling.
- **R5.** Every file the loader opened is in the stdlib, in the module's own
  directory or in one its `imports` row names, and in no directory its fences
  name.
- **R6.** A module that fails `medaka check` is a finding.
- **R7.** Every top-level binding's checked type names only allowed labels. This
  is the one rule that sees an inferred row.

A `*_test.mdk` sibling under a pure directory is not read.

## Claims ledger

One row per claim that holds now. The test file is where it is checked. The
control is a change, made to a copy of the code or to the data, that turns the
test red; each was run red and reverted when this ledger was written. A claim
with no row below is not made. `K<n>` is the title prefix of a test in
`xcrypto/test/boundary_test.mdk`, which holds 60 tests: K1 to K56, two pins, a
walk test and the real-tree test.

| Claim | Test file | Control that reds |
|---|---|---|
| R0: a module whose source holds a line shaped like a snapshot section header has no parse view and is a finding. K54. | `xcrypto/test/boundary_test.mdk` | the parse's `Err` arm of `scanModule` returns no finding: K54 goes red. |
| `check --json` lists the module and the stdlib file it imports, and the parse holds the module's declarations, so neither view can go empty unseen. K55, K56. | `xcrypto/test/boundary_test.mdk` | `loadedFiles` returns `Ok []`: K55 and 15 more go red. The parse reader returns `Ok []`: K56 and 16 more go red. |
| R1: a row written in a data field, a newtype field, an alias, an extern or an impl head, on one line or after a line break at column 0, names no label the directory does not allow. A row in an annotation inside a body or under an attribute is read too. K5, K8, K17 to K20, K42, K43, and four `declFindings` tests of the sibling. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | `declFindings` finds no disallowed label: K5, K8, K17, K18, K19, K20, K42 and K43 go red, and four tests of the sibling. |
| R2: an impl of an interface that is not vetted and not declared in a pure directory is a finding. K15 (unvetted), K37 (`Arbitrary`), K50 (an interface declared in a shell directory is not vetted). | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | every impl treated as vetted: K15, K18, K19, K20, K37 and K50 go red, and one test of the sibling. |
| R3: a `test` or a `prop` in a module that is not a `*_test.mdk` sibling is a finding, whether or not it names a label. K29, K47, K53. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | `testFindings` returns `[]`: K29, K47 and K53 go red, and one test of the sibling. |
| R5, the closed import world: a pure module loads only stdlib files, its own directory and its `imports` directories. The file loaded is judged, not the spelling of the import: a project module named like a stdlib module, a blank or a comment inside a dotted path and a dependency named like a stdlib directory are each found. K23 to K28, K44, K45, K46. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | no file counts as outside: K23 to K28, K44, K45 and K46 go red, and one test of the sibling. |
| R5, the fences: a pure module loads nothing under a directory its fence names. K11, K21, K34, K36, K49, K51. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | the fences never match: K11, K21, K34, K36, K49 and K51 go red, and two tests of the sibling. |
| R6: a module that fails `medaka check` is a finding. K9, K35 (a pure module importing a path that does not resolve inside the project). | `xcrypto/test/boundary_test.mdk` | a failing `check` gives no finding: K9 and K35 go red. |
| R7: the checked type of a top-level binding names no host label, for a written row, an inferred row, a private binding, an alias that holds a row, a parameter, the `IO` label, a module one directory down and a module under `vartime/`. K1 to K4, K6, K7, K10, K22, K38. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | `bindingFindings` returns `[]`: K1 to K4, K6, K7, K10, K13, K22, K30, K38, K41 and K48 go red, and one test of the sibling. |
| A `*_test.mdk` sibling under a pure directory is not read, and a module whose name only ends in `test.mdk` is. K30, K48. | `xcrypto/test/boundary_test.mdk` | test siblings read like any module: K30 goes red. The exemption widened to the suffix `test.mdk`: K48 goes red. |
| `xcryptoBoundary` fences `lib/` from `vartime/` and `testkit/`, and `vartime/` from `testkit/`. | `xcrypto/test/boundary_test.mdk` | `fences` emptied: K21, K34, K36 and K51 go red. |
| `xcryptoBoundary` lets `vartime/` load `lib/`. K39, K51, K52. | `xcrypto/test/boundary_test.mdk` | `lib` dropped from `vartime`'s `imports` row: K39, K51 and K52 go red. |
| `xcryptoBoundary` leaves `Arbitrary` off its vetted list, because its `arbitrary` is `Unit -> <Rand> a`. K37. | `xcrypto/test/boundary_test.mdk` | `"Arbitrary"` added to `pureIfaces`: K37 and pin 1 go red. |
| Pin 1: only `stdlib/core.mdk` declares an interface, and its interfaces are exactly `pureIfaces` plus `Arbitrary`. | `xcrypto/test/boundary_test.mdk` | `"Generic"` dropped from `pureIfaces`: pin 1 goes red. A stdlib module added that declares an interface: pin 1 goes red. |
| Pin 2: no stdlib `data`, `newtype` or `type` declaration writes a host label in a row, and exactly five of them write a row at all. | `xcrypto/test/boundary_test.mdk` | a stdlib module added that holds `type Probe = Unit -> <Clock> Int`: pin 2 goes red. |
| `checkBoundary` is an `Err` when the project has no `medaka.toml` under the root, so a wrong root cannot read as absent pure directories. K40. | `xcrypto/test/boundary_test.mdk` | the manifest test replaced by a test that the project directory exists: K40 goes red. |
| The real tree has no pure code yet: `xcrypto/lib` and `xcrypto/vartime` are absent, `scanned = 0`, no findings. This arm states a fact about the present and must be rewritten when `lib/` appears. | `xcrypto/test/boundary_test.mdk`, the arm named "real tree" | a module added under `xcrypto/lib/`: the real-tree arm goes red. |
| Every vendored file is the file its ledger row names: same SHA-256 and byte count, no file without a row, no row without a file. The ledger pins the upstream commit and each row's upstream path. 21 files: 20 suites and the `LICENSE`. | `xcrypto/test/vector_provenance_test.mdk`, `xcrypto/testkit/provenance_test.mdk` | one byte of `hkdf_sha256_test.json` changed, a file `extra_test.json` added, `x25519_test.json` removed: each reds "every vendored file is its ledger row". The ledger's `commit` changed: "the ledger pins the upstream commit and each row's upstream path" goes red. |
| The loader reads all 20 suites into typed cases, and the cases of each suite number its `numberOfTests`. Today those counts sum to 5032; no test asserts the sum. | `xcrypto/testkit/wycheproof_test.mdk` | `x25519_test.json` removed: "20 suites load" goes red. Its `numberOfTests` raised by one: "every suite holds numberOfTests cases" goes red. |
| The `tcId`s of a suite are unique. | `xcrypto/testkit/wycheproof_test.mdk` | a `tcId` of `x25519_test.json` repeated: "tcIds are unique within every suite" goes red. |
| A `result` that is not `valid`, `invalid` or `acceptable` is an `Err` naming the suite and the `tcId`. | `xcrypto/testkit/wycheproof_test.mdk` | `verdictOf` made to answer `Acceptable` for an unknown `result`: the two unknown-result controls go red. |

## What is not claimed

- **Constant time, or any timing property.** No primitive exists to have one,
  and nothing here measures time. The contract is design § 6.
- **The security or correctness of any primitive.** None exists. Passing
  Wycheproof will show agreement with its vectors, not that an implementation is
  safe.
- **That `lib/` or `vartime/` is held to anything yet.** Both are absent. The
  only fact the tests hold about them is the real-tree row above.
- **That the boundary checker is a proof of purity.** It is a screen over the
  compiler's view of one module at a time, and it has the limits below.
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
  Traversable and Generic. That each one's methods declare no host label was
  judged from `stdlib/core.mdk` when the list was written; no test checks it. Pin 1 holds
  that the stdlib declares no interface outside `core.mdk` and none beyond these
  and `Arbitrary` in it, not what their methods perform.
- **Effects that have no row.** `exit` ends the process and has no effect row,
  so a pure binding can call it and every check that reads rows passes. The
  checker does not judge by name. The same holds for any runtime primitive
  without a row.
- **Test code and doctests.** A `test` or `prop` in a non-test pure module is a
  finding. A doctest is documentation and is not. `medaka test` runs a doctest,
  a `prop` and a `test` with host authority, so a doctest in a pure module can
  perform a host effect and nothing here sees it. A `*_test.mdk` file under a
  pure directory is not read at all.
- **The compiler and the stdlib.** The checker trusts the formats of two
  compiler outputs: the parse's S-expressions and the `files` of `check --json`.
  `test/snapshots/` and `test/check_json_fixtures/` pin them with goldens, and
  K55 and K56 are red if either view goes empty. It trusts the stdlib's aliases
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
