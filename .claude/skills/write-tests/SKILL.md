---
name: write-tests
description: Pick the test vehicle (doctest, prop, `test` block in a `*_test.mdk` sibling, or a gate) before writing one. Use when asked to write or add tests for a module.
---

# Write tests — pick the vehicle first

**Route by what the check is actually checking, not by what's nearby.** The
failure this skill exists to stop is a unit test wearing a doctest's costume.

## The dispatch table

| Vehicle | When | Lives |
|---|---|---|
| **Doctest** | A short (1-3 line) example of a function's real return value that reads as usage documentation, in `compiler/` as in `stdlib/`. One that needs fixture bindings or asserts `… == x` giving `True` is a test in costume (rubric `test.doctest-costume`, R34): use a `test` block. | In-file, in the doc comment. |
| **Property (`prop`)** | An algebraic law that should hold over many generated inputs, not one fixed case. | In-file only when the law documents the API, like a doctest (`reverse (reverse xs) == xs` beside `reverse`); every other `prop` goes in the `*_test.mdk` sibling (rubric R33). |
| **`test` block, in a `*_test.mdk` sibling** | Unit/regression assertion against a specific case. | `<module>_test.mdk` beside `<module>.mdk`; worked example `compiler/types/registry_test.mdk`. A sibling sees its subject's private names as well as its exported ones, so it can test private machinery and read private fixtures. A private helper only the sibling uses is reported by `rule-dead-code`; move it into the sibling. |
| **Gate-test — a `*_test.mdk` with `kind = "native"`** | The subject is the compiled binary: a CLI contract, a golden, a fixture corpus swept per row. The test is still native Medaka; it spawns `./medaka` through `stdlib/test_process.mdk` and grades exit status, stdout AND stderr. | `test/<name>_test.mdk`, registered in `test/gates.toml` with `kind = "native"`. `test/compiler_cli_test_support.mdk` is the shared support module; `pds/test/vector_runner.mdk` is the runner-plus-data template. |
| **Shell gate** | A trust anchor (something that must not depend on the binary under test), Callgrind-class instrumentation, or an external harness: the subject IS a shell script or external tool. Needing node, clang or sqlite3 is not a reason; a gate-test spawns them through `stdlib/test_process.mdk` as it spawns `./medaka` (rubric R36). | `test/diff_compiler_*.sh`, carrying a `shell-because:` header that names the specific subject, not a generic line. **Load the `gates` skill** for authoring — this table does not duplicate its fixture/golden steps or CI shard rules. |

**#2298's criterion, as epic #2600 settled it:** a new check defaults to native
Medaka (doctest / `prop` / `test` block) over a shell script. "The subject is
the compiled binary" is NOT a reason to write shell — that is what the
gate-test row above is for.
Shell is reserved for the three cases in its row. A shell gate written because
the vehicle genuinely cannot express the check yet is debt with a name:
register it `migration = "native-wrap"` so the epic can find it again.

**Routing a spawn through a shared helper module no longer hides it.**
`medaka gate verify`'s native-grading clause follows a gate module's
project-local imports one level, so a helper binding the gate imports is a
spawn site like any other, reported at the helper's own file and line (#3234).
The stdlib and declared dependencies are never followed. Two consequences for
an author: a helper that spawns and grades nothing reds each gate that reaches
it, and reach is bounded at one relay hop — a gate reaches a helper binding it
names itself, or one named by another helper binding the gate names, and no
further. So a gate that imports a wrapper reaches the spawn one call below it,
but a spawn two calls below the imported name is still invisible, as is any
helper binding the gate writes no route to. An import line never counts as a
relay or as grading evidence: names co-occurring in one import block are not a
code relationship.

**Resolved, no longer an open question:** orchestration *by* `medaka gate` (the
CLI subcommand) does NOT count as harness dependence for #2298's
harness-independence exemption — `docs/ops/TESTING-ARCHITECTURE.md` §3 defines
the exemption over being the *sole oracle*, and the independent
differential/fixpoint floor is what supplies independence. A migrated gate is
never the only thing standing between a miscompile and green.

**Known capability walls** — if your check needs one of these, the vehicle
cannot express it yet and shell is the honest answer today: a long-lived
detached process (#3147), an interactive process handle written and read
incrementally (#2896), or several processes in flight at once and joined
(#2897). `stdlib/test_process.mdk`'s `boundedVerb*` helpers are synchronous:
they return only once the spawned process has exited.

## The assertion vocabulary — pick the verb, don't hand-roll it

The vehicle table above says WHERE a check lives. This one says WHAT to write
once you are there. Both modules' verbs return `stdlib/test.mdk`'s
`Expectation` — `Pass expected actual` or `Fail message expected actual`, both
carrying the rendered operands — so a failure shows the values, never just a
verdict. Never declare a per-file outcome type of your own, and never
hand-roll a verb this table already names: the hand-rolled form is what keeps
losing the operand, the label or the reason. Signatures are in
`docs/stdlib/index.md`, name by name, generated from the source.

Three of the rows below are also enforced, syntactically, by
`compiler/tools/lint.mdk` (#3235): `rule-test-bool-literal-equal`
(`expectEqual True e`), `rule-test-equal-in-true` (`expectTrue (a == b)`) and
`rule-prelude-shadow` (any module redeclaring the prelude's
`isOk`/`isErr`/`isSome`/`isNone`). The first two carry `--fix`. They are gated,
not baselined, so a new one of those three shapes fails the commit rather than
accumulating. Everything else in this table is yours to get right. A sprint
packet whose §5 names a test file should name the verb from here too — see the
`sprint-packet` skill's §5 Sites.

### `stdlib/test.mdk`

| You have | Verb | Instead of |
|---|---|---|
| a branch that is fine, with nothing to show | `pass` | `expectTrue True` |
| a branch that is not fine, and the reason | `fail "<why>"` | `expectTrue False`, which throws the reason away |
| a `Bool` that must be true / false | `expectTrue` / `expectFalse` | `expectTrue (not b)` for the false case |
| a value and a one-off predicate | `expectSatisfies "<property>" p x` | `expectTrue (p x)` — the failure names neither the property nor the value |
| two values that must be equal / differ | `expectEqual` / `expectNotEqual` | `expectTrue (a == b)`, `expectTrue (a /= b)` |
| a strict bound | `expectLessThan` / `expectGreaterThan` | `expectTrue (a < b)` |
| an inclusive floor or ceiling — a census that must find SOMETHING | `expectAtLeast` / `expectAtMost` | `expectTrue (n >= 1)`, or pinning today's exact count and failing on every legitimate growth |
| a `Result` that must be `Ok` / `Err` | `expectOk` / `expectErr` | `expectTrue (isOk r)`, `expectTrue (isErr r)` |
| a `Result` that must be `Err` SAYING something | `expectErrContains "<needle>"` | `expectErr` alone, which stays green once the diagnostic it was written for is replaced |
| a `Result` whose `Ok` payload you then assert on | `expectOkThen (v => …)` | `match r` with `Err _ => expectTrue False`, which drops the error that says why |
| an `Option` that must be `Some` / `None` | `expectSome` / `expectNone` | `expectTrue (isSome o)` |
| two `Float`s within a tolerance | `expectWithin` | `expectTrue (abs (a - b) < eps)` |
| text that must contain several substrings | `expectTextContainsAll` | a chain of `expectTrue (contains … )` where only the first failure reports |
| …all of them on the SAME line — a location bound to its diagnostic | `expectLineContainsAll` | `expectTextContainsAll`, which accepts each landing in a different error |
| text with a required prefix AND substrings | `expectTextStartsWithAndContains` | two assertions, only the first of which reports |
| two texts where a trailing `()` or a whole-line `0` is a driver artefact | `expectEqualText` | `expectEqual` over the whole text, which dumps both and names no line |
| two texts where that trailing `0` is DATA | `expectEqualLines` | `expectEqualText`, which normalizes the `0` away and equates two different answers |
| several expectations that must all pass | `expectAll` | `&&`-chaining `Bool`s down to one `expectTrue` |
| …one of which has to say WHICH row it was | `labelFail "<row>"` | a label kept beside the expectation — `expectAll` forwards the first `Fail` and drops everything else |
| a whole corpus of labelled rows | `expectEach [("<row>", e), …]` | `expectAll (map snd rows)` |
| a check returning `Result String (List String)` that must be clean | `expectNoFindings "<check>"` | `expectOk`, which passes on a check that ran and found violations |
| …and its mutation control | `expectFindings "<check>"` | no control at all, so a check that can never fire reads as clean |
| an `Expectation` to inspect rather than return | `expectationTag` / `expectationMessage` / `expectationExpected` / `expectationActual` | matching on `Pass`/`Fail`, which a module declaring its own cannot do |
| named tests run from an ordinary program | `test.run` | a hand-rolled loop printing its own summary |
| output compared against a committed golden file | `expectGolden` | `readFile` plus `expectEqualText`, with a separate branch for "no golden yet" |

### `stdlib/test_process.mdk`

Its verbs reach a subprocess extern the interpreter does not bind, so a file
using them runs under `medaka test` (native by default), never `--engines eval`.

| You have | Verb | Instead of |
|---|---|---|
| the tree under test, a path in it, the binary to spawn | `medakaRoot` / `underRoot` / `medakaBin` | an inline `getEnvOr "MEDAKA_ROOT" "."`; a bare `"medaka"` that can resolve to another build or to nothing (exit 127) |
| the per-spawn wall-clock ceiling | `spawnTimeoutSeconds` | a timeout constant re-chosen per gate |
| a spawn that must not hang the whole job | `boundedVerb` | `runVerb`, where the first hanging row consumes the job's own timeout and the sweep names nothing |
| …whose own pipeline is legitimately slower | `boundedVerbSeconds n` | stretching `spawnTimeoutSeconds` for every caller |
| a directory to write into | `scratchDir` | a constant `/tmp/…` path two concurrent gate runs write over |
| a spawn that must exit 0 | `expectSpawnOk` | `runVerb` plus `expectEqual 0 code`, which drops stdout and stderr from the message |
| a rejection: nonzero exit AND a diagnostic | `expectSpawnFails` | the exit code alone, which stays green once the diagnostic is deleted; or the text alone, which accepts a program that never ran |
| …whose diagnostic must say several things at once | `expectSpawnFailsAll` | one needle, which passes on a message that kept its headline and lost its location |
| a spawn that must exit 0 and print an exact line | `expectSpawnOkLine` | a substring check, which accepts a longer or differently prefixed line |
| the `*_test.mdk` stem of a file name | `testFileStem` | an inline `stripSuffix` |
| the stem of any `.mdk` file name | `mdkModuleStem` | an inline `stripSuffix ".mdk"` per roster file |
| a roster row: the suite ran at least N assertions | `expectFloor` | an inline `if ran >= floor then Pass … else Fail`, which drifts in wording per copy |
| a suite's executed-assertion count | `testAssertionCount` | parsing the human transcript, which a formatting change silently zeroes |
| a roster closed over a directory | `unrosteredUnits` / `unrosteredTestFiles` | assuming the roster is complete, so a new file joins nothing |
| …its other half: roster rows naming nothing | `missingUnits` / `missingTestFiles` | a renamed or deleted file still reading as coverage |

**One asymmetry worth knowing before you convert anything.** `expectOk`,
`expectErr` and `expectErrContains` constrain the `Result`'s payload types with
`Debug`, because the failure message renders the value; `isOk`/`isErr` are
plain `Bool` predicates with no such constraint. So
`expectTrue (isErr (f x)) → expectErr (f x)` does not typecheck wherever the
`Ok` payload is a program type that derives nothing, and adding `deriving
Debug` to that type is usually a larger change than the conversion was worth.
`expectOkThen` is the way through when you need the payload anyway: it asks for
`Debug`/`Display` on the ERROR only.

**Converting an existing shell gate** (a `migration = "native-wrap"` row)? Load
the `convert-shell-gate` skill: it carries the recipe, a verified skeleton and
the helper cheat sheet, so the vocabulary above is not needed to do it.

## Test style

The rule source is the Tests table of `docs/design/STYLE-RUBRIC.md`; every
other rubric rule applies to test code and row labels too (R27). In brief:

- A rejection test names the expected diagnostic, a code or a message fragment (R37).
- A test helper returns an `Expectation`, never a `Bool` (R38). A `prop`'s oracle is the
  exception: it returns `Bool`, and a test of the oracle grades it with `expectTrue` (R46).
- An `Expectation` helper never takes the expected `Bool` as an argument: a polarity is a second named helper that ends in a verb showing the value (`expectSatisfies "<property>"`, `expectEqual []`, `expectErrContains`), and the name is `expect<Name>` only when it wraps a `Bool` predicate kept for other uses (a `prop` oracle, a filter), otherwise a plain property name (`accepts`, `isFull`).
- Compare contents, not lengths, unless the count is the property (R39).
- A test program of two or more lines is a triple-quoted string, closing `"""`
  on its own line, or a fixture file (R40). `fmt --write` collapses one that
  interpolates (#4268).
- No exact hand-maintained row count: derive it, and guard shrinkage with a
  coarse `expectAtLeast` floor (R41).
- A test probe belongs in the sibling and never returns a positional `Bool`
  tuple (R42).
- A table states the shared default once and overrides it where a row differs (R43).

## Negative space — NOT a doctest

A candidate doctest is unit-test-shaped, not documentary, if any of:
- it asserts `== True` / `== False` / `== None` (a boolean check standing in
  for an assertion, not a shown value);
- its target needs a fixture binding to run (a top-level value that exists
  only to feed the example);
- it pins an encoding a gate already covers (moving it loses nothing a reader
  needs and duplicates what the gate already asserts).

`test/doctest_shape_census.sh` (`make slop-census`'s `doctest-shape` row)
implements these three tells as a derived, honest-about-its-edges litmus —
reuse it rather than eyeballing a module.

## Worked example: S-4's per-corpus outcome

S-4 (`reports/S-4.md`) ran this table against the three abuse corpora it
inherited. The disposition, quoted from the landed diff, not the contract's
original prediction:

- **`compiler/types/registry.mdk` → migrated.** 80 of 83 unit-test-shaped
  sites moved to `compiler/types/registry_test.mdk` as `test` blocks — every
  function they exercise was already exported, so no widening was needed.
  3 sites stayed as doctests: each names `OriginUnresolved` directly, and
  `test/typecheck_compiler_source.sh`'s #1110 producer ratchet pins the set
  of tracked files carrying that mention by exact line text and filename —
  moving them would red the ratchet.
- **`compiler/types/typecheck.mdk` → split out.** When this corpus was first
  disposed, its unit-test-shaped sites stayed in-file because they asserted
  properties of private record types and widening the central module for test
  access was out of scope. The Phase 4 split reversed that: each `tc_*` module
  has a `tc_<name>_test.mdk` sibling, and `typecheck_test.mdk` holds only what
  tests the entry. Put a new typechecker test in the sibling of the module that
  owns the declaration (`compiler/types/ARCHITECTURE.md` names the owner).
- **`compiler/types/route_key.mdk` → stayed in-file.** Its fixtures
  (`rkTyInt`/`rkTyBool`/`rkTyList`) are *also* pinned by the #1110 ratchet
  (by exact line text), and 9 of its 26 unit-test-shaped sites name
  `OriginUnresolved` directly, same as `registry.mdk`'s residue.

**Take from this:** a unit-test-shaped doctest may legitimately stay in-file
when either (a) it asserts a property of a private, unexported type/builder
that a sibling structurally cannot name, or (b) its exact fixture text is
pinned by a producer ratchet elsewhere in the tree (grep the ratchet before
assuming a move is free). Neither is an excuse to skip the table — both are
measured, per-corpus decisions, not defaults.

## Sharp edges

- **`medaka test` enforces the internal-extern guard as `check` does.**
  `internalExterns` (`compiler/frontend/resolve.mdk`) is a module-TRUST guard,
  not a doctest one: a `test` block, a doctest example and a property are
  judged by their module's trust. The stdlib's modules are trusted, and the
  entry project's own when its manifest says `allow-internal = true`; a
  dependency's never, and `medaka test` takes no `--allow-internal` flag. A
  test of an internal extern itself belongs in a `stdlib/*_test.mdk` sibling
  (`stdlib/array_test.mdk`). A module's own top-level definition spelled like an
  internal extern shadows it; an own `extern` of that spelling stays guarded.
- **Custom prop generators follow normal instance resolution.** The runner
  consults an in-scope `Arbitrary` instance at the complete nominal carrier,
  including applied and generic carriers and their `requires` obligations.
  Built-in types use structural draws, as do nominal carriers without a
  selected custom instance. An unusable selected instance produces a capability
  error; it cannot silently fall back to structural generation. There is no
  automatic `Arbitrary` deriver; recursive structural generation is depth-capped.
  Eligible custom generators and shrinkers run in both engines, including
  shrinkers nested in containers and constructor fields. Custom random draws
  use the requested seed while preserving the program's random stream. See
  `compiler/tools/prop_plan.mdk` for the shared generation policy.
- **Replay a failure with its seed, budget, engine and source revision.**
  Decide the correct answer independently before recording a regression.
  Compare replay reports rather than blessing an arbitrary generated draw.
- **`medaka test` defaults to the native backend, one engine only.** Doctests,
  `test "…"` declarations and properties compile to a real binary.
  `--engines eval` selects the interpreter and
  `--engines eval,native` runs both with the exit code the AND. A bare
  `medaka test` report says nothing about eval or wasm. `--engines wasm`
  (opt-in; needs MEDAKA_WASM_EMITTER, wasm-tools and node) runs the same
  probes on WasmGC.
  If a claim is about agreement between engines, ask for it:
  `--engines eval,native`.
- **Keep known-red assertions intact.** Use the issue-linked project ledger
  `medaka-test-pins.toml`; pinned property rows include the witnessing seed
  and case budget. A pass, changed failure or stale name fails the run.
  Runtime errors require an explicit native unit error pin; they never hold
  assertion or False-law pins. Remove the pin when the same law passes after its fix. See
  [the compiler property guide](../../../docs/ops/COMPILER-PROPERTY-TESTING.md).
- **A module with `test "…"` decls and no doctests is NOT typechecked by
  `medaka test`** (#1229) — it prints a loud `note: typechecking was skipped`
  first. A sibling under a project's `test/` dir does get typechecked
  (`underProjectTestDir`, `compiler/tools/test_gate.mdk`), so this bites
  throwaway probes and files outside that layout. Read the note; if you see
  it, run `medaka check` too before believing a green run.

## Verify

```sh
./medaka test <file_or_sibling>.mdk     # doctests, test blocks and props native
./medaka test --engines eval,native <file>.mdk   # both engines; exit is the AND
./medaka check <file_or_sibling>.mdk    # typechecks cleanly (medaka test may skip it, #1229)
./medaka fmt --check <file>.mdk && ./medaka lint <file>.mdk
```

Writing a gate-test, or unsure whether a gate is the vehicle at all? Load the
`gates` skill for the authoring half — but the vehicle question is settled by
the table above, not there.
