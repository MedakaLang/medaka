---
name: gates
description: What each differential gate proves and how to author one. Use when a gate, shard or CI job goes red (or unexpectedly green), and before adding a gate, fixture corpus, regression test, or capturing/blessing any golden.
---

# The gate suite: triage a red one, author a new one

`AGENTS.md` keeps the loop (`make preflight`) and the four traps whose violation is
**silent**. This skill carries the reference table and the authoring procedure — the
parts you only need once you are already looking at a specific gate.

**Before diagnosing a red gate, check whether it is already known-red:**

```sh
gh issue list --label known-red
```

One issue per expected-red gate, closed when the gate is green again. It is usually
not your break.

The invocations (`make preflight`, `make gates`, `sh test/run_gates.sh 'pat*'`, the doc-rot
targets) are in `AGENTS.md` § The gates, which is loaded alongside this skill — they are
deliberately NOT repeated here, so there is only one copy to drift.

## What each gate proves

**[G-LIST]**

| Gate | What it proves |
|------|----------------|
| `test/diff_compiler_*.sh` | Differential: native stage output vs captured goldens |
| `test/selfcompile_build_fixpoint.sh` | Self-compile fixpoint (C3a/C3b) of the driver `medaka build` runs — decisive gate for compiler-source changes. `test/selfcompile_fixpoint.sh` is the same check over the bootstrap driver, nightly |
| `test/typecheck_compiler_source.sh` | Strict-typechecks WHOLE source. Build oracle first: `FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one <name>`; rebuild each edit. ⚠️ A missing/stale oracle exits 2 — reads like a skip, not a failure. Fast alt: `make check-self` |
| `test/lib_engines_differential.sh` | eval == native == wasm. Ledger: `test/engine_divergence.txt` |
| `test/diff_compiler_perf_scaling.sh` | O(n²) detector: allocation growth N vs 2N (linear ≈2.0×, quadratic ≈4.0×) |
| `compiler/backend/extern_catalog_gate_test.mdk` | Externs vs engine coverage. Every runtime extern needs a row in `compiler/backend/extern_catalog.mdk` (a gap is a `NotProvided` row); pure externs need a verdict in `test/EXTERN-DOMAIN-LEDGER.txt` or self-drain (#476); every extern needs a verdict in `test/EXTERN-ROW-LEDGER.txt` given at the effect row it declares (#5682). Would have caught the `floatToInt` 3-way edge divergence (#346) structurally |
| `test/diff_compiler_tmc_parity_test.mdk` | Both backends TMC same functions (`sh test/wasm/build_wasm_oracle.sh`) |
| `test/bootstrap_*.sh` | Each native stage == interpreter output |
| `test/diff_compiler_must_fail.sh` | **[G-MUST-FAIL]** Each `test/must_fail_fixtures/*/` pins an OPEN issue; a fix flips it green and FAILS the gate. RED here is usually GOOD. Runs in `soundness` |
| `test/check_removed_constructs_test.mdk` | Scan for removed constructs (`MEDAKA_TEST_JOBS=` knob) |

⚠️ **[G-PIN-DRAIN]** DRAINED must-fail pin: prefer RE-POINTING at a regression gate over
deleting. Derive the destination — a gate already owning siblings of that bug class.

🚨 **[G-DRAIN-INVISIBLE]** Mostly invisible locally — preflight derives the must-fail gate
for a `compiler/types/` change only. A
failed must-fail step skips later steps in that job (`typecheck_compiler_source.sh`, C3b) — read
the step list:
```sh
gh api repos/MedakaLang/medaka/actions/jobs/<job-id> --jq '[.steps[] | "\(.conclusion) :: \(.name)"]'
```

**[G-PARALLELISM]** Cap fan-out: `JOBS=n` (oracle build/gates/wasm), `INNER_JOBS=n` (per-gate).
Opt-level knobs (`EMITTER_OPT` -O2, `ORACLE_OPT` -O0, `CLI_OPT` -O2, `WASM_ORACLE_OPT` -O2,
`GC_INITIAL_HEAP_SIZE`) preserve byte-identical IR (text IR is produced before `clang` runs) —
⚠️ `ORACLE_OPT -O0` overflows deep-TCO fixtures. `compiler/PERF-RESULTS.md`.

**[G-BUILD-RACE]** Concurrent `medaka build` is scratch-path safe (per-process `mktemp -d`).
⚠️ NOT two `make medaka` runs in the SAME worktree (#1141) — outputs write to `*.new.$$` beside
their final path, promoted via same-filesystem `mv`.

## Authoring a gate case

🚦 **[WT-VEHICLE-FIRST] This section starts one step too late — check that a gate is the
vehicle at all before you author one.** The default for a new check is native Medaka (a
doctest, a `prop`, or a `test` block in a `*_test.mdk` sibling); when the subject is the
compiled binary the vehicle is a `*_test.mdk` registered with `kind = "native"`, not a new
shell script. Shell is for a trust anchor, external harness, or instrumentation, and then
the script carries a `shell-because:` header that `medaka gate verify` pairs against its
registry row. **Load the `write-tests` skill for the dispatch table**; come back here for
the authoring half. Epic #2600; design `docs/ops/TESTING-ARCHITECTURE.md`.

**[WT-STEPS]** Each `test/diff_compiler_*.sh` runs a stage against `test/*_fixtures/` or
`*_goldens/`.
1. Add a fixture (first read [T-SHARED-CORPUS] in `AGENTS.md`).
2. Capture: `bash test/capture_goldens.sh`, or a gate with `CAPTURE=1`.
   `sh test/capture_goldens.sh <tag>` narrows; `--check` dry-runs.
3. Verify: `bash test/diff_compiler_<name>.sh` passes.

Add cases to the gate matching the stage changed (parser → `diff_compiler_parse*.sh`) —
that is where a case goes once [WT-VEHICLE-FIRST] has settled that a gate is the vehicle.

🚨 **[WT-GOLDEN-ENSHRINES]** A captured golden records what the engine DID, not what's CORRECT —
`eval` is a known-wrong oracle in several open S0s. Before `CAPTURE=1`:
- Work out the right answer independently, from semantics, first.
- Cross-check engines — all three agreeing does NOT prove correctness.
- Near a known-wrong area (interface defaults, dict routing, method-less impls, head-tycon
  collisions, dict-forwarding locals)? Record in the fixture how you established the value.
- Untrustworthy? Don't capture — use a correct neighbouring shape, or pin in
  `test/must_fail_fixtures/` (see `test/MUST-FAIL-NOT-PINNABLE.txt`).

⚠️ Same for **snapshot**/**selfproc LEG A** — don't `--bless` without independently deciding
correctness.

## ⚠️ Writing the SHELL half of a gate

`/bin/sh` here is **dash**, not bash (`readlink -f /bin/sh`), and gates run as `sh test/…`.

- 🚨 **[WT-DASH-PRINTF]** `printf '\xNN'` does NOT work in dash. Use octal:
  `printf '\336\255\276\357'`. Rewriting a fixed-width field? Assert the file LENGTH is
  unchanged.
- ⚠️ **[WT-TIMEOUT]** `timeout` (coreutils) doesn't exist on macOS. Use the shim from
  `test/lib_engines_differential.sh`:
  ```sh
  run_t() { perl -e 'alarm shift; exec @ARGV or die qq(exec: $!)' "$@"; }
  ```
  Not a drop-in — reports **142**, `timeout` reports **124**. Verify: `run_t 1 sleep 5; echo $?`.

Check in review: `grep -n "printf '\\\\x\|[^a-z]timeout " <gate>`.

- ⚠️ **[WT-AWK-INTERVAL]** Do not write `{n}` / `{n,m}` interval expressions in awk regexes.
  Whether an interval works depends on the awk build, and a build that mishandles it does so
  silently, with no error: an older mawk matched `H4` where `WH4` was meant for `{1,2}` (current
  mawk 1.3.4 and gawk match correctly, so a green run on this box proves nothing). Repeat the atom
  instead (`[A-Z][A-Z]?`), or use `sed -E` / `grep -E`.
  Precedent: the mawk comment in `test/check_spec_clause_labels.sh`.

⚠️ **[B-DUAL-PLATFORM]** applies to every line you write here — keep both arms alive
(`stat -c %Y` *or* `stat -f %m`), because CI is `ubuntu-latest` only and will not catch a
macOS-only break.

## Registering a new gate in CI

A gate matching `test/diff_compiler_*.sh` but not enrolled in `test/gates.toml` (with a
`shard` field) SILENTLY NEVER RUNS — `medaka gate verify` (via
`test/diff_compiler_gate_registry.sh`) catches it; it owns ENROLMENT, while
`diff_compiler_ci_shard_coverage.sh` owns CI REACHABILITY of what is already enrolled. Enrol
it in `test/gates.toml`, then run `medaka gate balance` and `make gen-ci` and commit both
files together. 🚨 That check's input is the TREE, not `test/`, so a `.sh` you add ANYWHERE
trips it. If a script isn't a gate, add a `test/CI-COVERAGE-EXCEPTIONS.txt` row with a
reason, not a rename.

🚨 **[W-SHARD-COST] `shard` is a DERIVED OUTPUT — you do not choose it, and a hand edit
reds a REQUIRED check** (#2178). Rows are filled by measured cost, never by theme, and the
thing doing the filling is `medaka gate balance`: it packs every schedulable gate onto the
open rows from the per-gate costs in `test/gate_cost_baseline.json`, honouring each row's
`wasm_arm` toolchain constraint, `oracle_job` (only such a row waits for the `oracles` job, so
only it takes a gate that reads a multicall oracle) and `full_cores` closure and an enforced pole/floor budget
(the pole against the best pole any assignment could reach — #2216, `GATE-REGISTRY-DESIGN.md` §13).

🚨 **[W-SHARD-NEUTRAL] The eight executor rows are named `gates_1`…`gates_8` and mean nothing**
(#2178, 2026-08-30). The thematic names — `gates (frontend)`, `gates (sqlite)`, `gates (tools)`
… — are RETIRED as status-check contexts; a doc, comment or incident note that still names one
is describing the pre-rename tree, not telling you where anything runs. A row name is not
allowed to describe its contents *because it cannot*: membership is derived from measured cost
and moves whenever the baseline does. **What a red gate was ABOUT comes from the registry's
`area` field**, which the `gates` job reads via `medaka gate list --json` and prints as the
failure annotation and job-summary table. Read the area, not the row. To find the row a
specific gate is on today, derive it — never memorise it:
```sh
./medaka gate list --json | jq -r '.[]|select(.name=="<gate>")|"\(.shard)\t\(.area)"'
```

A new `[[gate]]` still needs SOME `shard` string — the schema requires the field and it
cannot be left pending. Write any row name you like (or `other-job` if a job outside the
`gates` matrix runs it) — but 🚨 **`medaka gate balance` HARD-REFUSES (exit 1) on a
brand-new gate**, because it has no row yet in `test/gate_cost_baseline.json`: a
schedulable gate with no measured cost is "refusing to pack: a missing cost is not a
cheap gate, it is an unknown one." A brand-new gate is *always* in that state until an
unnarrowed CI run measures it — `medaka gate balance` cannot be run successfully in the
same commit that adds the gate.

A brand-new gate is costed BEFORE merge, in this order (the red cannot be deferred: see
[W-SHARD-DERIVED] in `AGENTS.md`; one command for this is #5280, delete this paragraph
when it closes): (1) `make gen-ci` with the gate's existing `shard`, which lists it in the
generated region (otherwise no run times it); commit with a `Gate-Budget-Override:
uncosted:<gate>` trailer. (2) `gh workflow run ci.yml --ref <branch>`. (3) Download the
shard's `gate-timings-<shard>` artifact, add the job wall that `sh test/gate_cost_collect.sh
--job-walls <run-id>` prints as `"jobWallMs": <ms>,` after the `"rowElapsedMs"` line (the
collector skips a run whose conclusion is `failure`, which this one is by design), and run
`sh test/gate_cost_ingest.sh <report>`. (4) `medaka gate balance && make gen-ci`, and commit
the baseline, `test/gates.toml` and `ci.yml` together: either alone reds the required
`diff_compiler_ci_shard_coverage.sh` by construction.

🚨 Never trust a shard-cost ranking in prose; derive it, every time:
```sh
gh run view <id> --json jobs --jq '.jobs[]|select(.name|test("^gates_[0-9]+$"))|{name,s:((.completedAt|fromdate)-(.startedAt|fromdate))}'
```
The registry's own view of the same question, with no network:
`medaka gate balance --check` prints the projected per-row totals, the pole, the median and
the enforced target.

Incident narrative for every `[G-*]` and `[WT-*]` item above: `.claude/dossier/gates.md`
and `.claude/dossier/traps.md`.
