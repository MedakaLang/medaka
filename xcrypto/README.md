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
`medaka check` and `medaka snapshot`, so they need the built `./medaka`. The 78
tests of `xcrypto/test/boundary_test.mdk` take 40 to 65 seconds (three runs on
one box took 64, 42 and 47); each of the other five files takes one to four
seconds.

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

## Claims ledger

One row per claim that holds now. The test file is where it is checked. The
control is a change, made to a copy of the code or to the data, that turns the
test red; each was run red and reverted when this ledger was written. A claim
with no row below is not made. `K<n>` is the title prefix of a test in
`xcrypto/test/boundary_test.mdk`, which holds 78 tests: K1 to K73, two pins, a
pin-reader test, a walk test and the real-tree test.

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
