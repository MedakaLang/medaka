# xcrypto/

The cryptographic primitives the stdlib does not carry, for a future TLS 1.3
client written in Medaka. It is a separate project, outside the stdlib, so
nothing here reads as a recommendation to depend on it. The design, and the
reasons for each decision, are in [docs/design/TLS-DESIGN.md](../docs/design/TLS-DESIGN.md).

## Status: nothing is implemented

There is no cryptographic code in this project. `xcrypto/lib/` and
`xcrypto/vartime/` do not exist, by design: a project is created with its
first module, and its boundary test with it (design § 8). What exists is
phase 0, the machinery the primitives will be checked by.

| Path | Holds |
|---|---|
| `xcrypto/testkit/boundary.mdk` | the boundary checker: decides whether a project's pure directories are pure |
| `xcrypto/testkit/provenance.mdk` | the ledger check: decides whether vendored vector files are the files their ledger rows name |
| `xcrypto/testkit/wycheproof.mdk` | the loader: reads a Wycheproof suite into typed cases |
| `xcrypto/test/` | the tests that apply the checkers to the real tree, and `VECTORS.toml`, the ledger |
| `xcrypto/test/vectors/wycheproof/` | 20 vendored Wycheproof suites and their `LICENSE` |

The two directories the primitives will live in, when they exist:

- `lib/` is pure and will be held to the constant-time contract (design § 6).
- `vartime/` is pure and may only ever be given public data. `lib/` may not
  import it.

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

The same form runs each test file in the ledger below.

## Claims ledger

One row per claim that holds now. The test file is where it is checked. The
control is a change, made to a copy of the code or to the data, that turns the
test red; each was seen red, and reverted, when this ledger was written. A
claim with no row below is not made.

| Claim | Test file | Control that reds |
|---|---|---|
| A pure directory's checked types, written rows, impls and imports are scanned, and a named label, an unvetted impl, a fenced import and a module that does not typecheck are each refused. Sixteen controls (K1 to K16) cross the boundary, each over its own scratch tree. | `xcrypto/test/boundary_test.mdk`, `xcrypto/testkit/boundary_test.mdk` | `atomLabels` in `boundary.mdk` made to name no `Clock`: K1 to K5 and K10 go red. |
| The real tree has no pure code yet: `xcrypto/lib` and `xcrypto/vartime` are absent and `scanned = 0`. This arm states a fact about the present and must be rewritten when `lib/` appears. | `xcrypto/test/boundary_test.mdk`, the arm named "real tree" | any module added under `xcrypto/lib/`: the real-tree arm goes red. |
| Every vendored Wycheproof file is the file its ledger row names: same SHA-256 and byte count, no file without a row, no row without a file. | `xcrypto/test/vector_provenance_test.mdk`, `xcrypto/testkit/provenance_test.mdk` | one byte of a vendored suite changed in place: the real-tree arm goes red and names the file. |
| The loader reads all 20 suites into typed cases, and the count of cases in each equals its `numberOfTests`. The `tcId`s of a suite are unique, every `result` is a `Verdict`, and a `result` that is not `valid`, `invalid` or `acceptable` is an `Err` naming the suite and the `tcId`. | `xcrypto/testkit/wycheproof_test.mdk` | `verdictOf` made to answer `Invalid` for an unknown `result`: the two unknown-result controls go red. |

## What is not claimed

- **Constant time, or any timing property.** No primitive exists to have one.
  The contract is design § 6.
- **The security or correctness of any primitive.** None exists. Passing
  Wycheproof will show agreement with its vectors, not that an implementation
  is safe.
- **That the boundary checker is a proof of purity.** It is four scans, and
  each has limits.
  - `medaka check` prints no type for an impl method, whose row is written in
    the interface's own module. So an impl of an interface outside a list of
    vetted interfaces is refused, and the list is a judgement, not a
    derivation (design § 2.1).
  - Only the head line of an `impl` is read.
  - A string nested inside an interpolation is not tracked, so a quote there
    can confuse the scan that blanks comments and strings.
  - A row written in a local signature (`where` or `let`) is seen only
    through the type `medaka check` prints for the enclosing top-level
    binding.
- **That the vendored files equal upstream.** The tests hold that each file is
  the file its row names. They do not fetch upstream.
- **That any of this runs in CI.** See "Running the tests".
