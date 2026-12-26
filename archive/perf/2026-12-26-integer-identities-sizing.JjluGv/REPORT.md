# Integer identities for the typechecker's environment: sized, and one probe per occurrence

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** integer keys sized and not built; one improvement found on the way and landed
**Sources:** base `b728221c3` (main); the candidate is the branch this report lands with.
**Related work:** [`../2026-12-26-compiler-hash-tables.FZUTJM/REPORT.md`](../2026-12-26-compiler-hash-tables.FZUTJM/REPORT.md),
which left the scoped environments as the largest remaining map cost.

## Conclusion

Keying the typechecker's variable environment by an integer identity, as GHC
keys its environments by `Unique`, would take about 0.5% off `check`. It is not
worth its cost now:

- An integer-keyed `Map` makes a lookup 2.5 times cheaper than a string-keyed
  one (206 against 511 instructions at 1,000 entries) and **an insert no
  cheaper** (about 3,100 either way). An insert's cost is the path it copies,
  ten nodes at this size, not the comparisons.
- The environment's inserts are 1.3% of the instructions outside the collector
  and its lookups 1.7%. Integer keys touch only the second.
- Most of the lookup cost was not the key. One variable occurrence probed the
  same 1,000-entry map three times for three fields of one record. Reading the
  record once takes 0.79% off `check` (43.938 G to 43.592 G instructions) with
  no new identity, and is the change this report lands with.
- After that, one probe per occurrence is left, about 0.9% of the instructions
  outside the collector. Integer keys would save six tenths of it.
- The cost side: resolve already stamps each occurrence (`ERef name (Local
  BinderId | Global Ident)`), but a `Global` is a namespace, a module and a
  name, not an integer, so it would need an intern table; callers with no
  stamped occurrence (operators, synthesized names) have only a spelling, so a
  spelling index would stay beside the integer one; and the environment has
  about 130 call sites.

## Method and controls

Micro-benchmark: [`bench.mdk.txt`](bench.mdk.txt) run by
[`run-bench.sh.txt`](run-bench.sh.txt) (paths machine-local), `perf stat -e
instructions:u`, each mode's own loop subtracted. Keys are names from the
compiler's source; the integer mode uses each key's ordinal and inserts in
increasing order, as a scope does. The collector is inside the insert figures
(about a third of them: every map built is garbage at once), so they overstate
an insert in the compiler, equally for both key types.

Whole compiler: `medaka check compiler/driver/medaka_cli.mdk` over a fixed tree
at the base, `MEDAKA_NO_CHECK_STORE=1 GC_MARKERS=1 MEDAKA_GC_GENERATIONAL=64`,
`perf stat -e instructions:u` ([`check-ab.sh.txt`](check-ab.sh.txt)). Output
hashed and compared on every run.

Shares: `perf record -e instructions:u -c 8000000 --call-graph dwarf`, samples
with a collector frame dropped, each sample charged to the first frame outside
the map modules ([`map-askers.txt`](map-askers.txt), hundredths of a percent of
the instructions outside the collector). Call counts per occurrence are from
callgrind on a check of `compiler/types/tc_infer.mdk`.

## Results

Instructions for one lookup and one insert ([`bench-results.txt`](bench-results.txt)):

| Entries | `Map String` lookup / insert | `Map Int` lookup / insert | `HashMap String` lookup / insert |
|---:|---:|---:|---:|
| 8 | 155 / 728 | 55 / 807 | 110 / 286 |
| 32 | 233 / 1,192 | 85 / 1,436 | 111 / 330 |
| 100 | 329 / 1,889 | 125 / 1,983 | 113 / 386 |
| 300 | 439 / 2,581 | 163 / 2,530 | 115 / 315 |
| 1,000 | 511 / 3,193 | 206 / 3,154 | 113 / 336 |
| 3,000 | 602 / 2,964 | 244 / 3,100 | 115 / 294 |

Probes of the variable environment for each inferred occurrence (82,577
occurrences in the callgrind workload), before this change:

| Probe | Calls | Instructions each |
|---|---:|---:|
| `lookupVar` | 159,350 | 519 |
| `bindingDeclared` | 86,818 | 510 |
| `lookupMethodRow` | 82,585 | 508 |
| `lookupBinding` | 49,591 | 467 |
| `lookupLocalFlag` (its own small map) | 146,088 | 128 |

The change:

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| `check` of the compiler | instructions, G | 43.938 (43.942, 43.952, 43.920; a fourth run at 43.628 left out) | 43.592 (43.591, 43.591, 43.593) | -0.79% |

## Evidence and validation

- The change reads `vsScheme`, `vsDeclared` and `ebMethodRow` from the one
  `EnvBinding` `lookupBinding` returns, where `lookupVar`, `bindingDeclared` and
  `lookupMethodRow` each fetched that record again. A spelling the map does not
  hold takes the old path.
- Every measured run printed the same bytes as the base.
- `tc_infer_test` 178/178, `tc_occurrence_test` 37/37, `tc_env_test` 40/40,
  `tc_effects_test` 19/19; the compiler checks itself with the new binary.
- A local that shadows an imported or prelude constrained function
  (`f sort x = sort x`) checks and runs as the local, before and after.

## Limits and follow-up

- Not built: integer keys (sized above); a small local layer in front of the
  module's map, which would shorten the path an insert copies; folding the
  is-local map into the binding record.
- Each occurrence that has no same-module obligation still makes up to three
  lookups by spelling in per-module tables (`declaredCrossModuleObls`, 0.64% of
  the instructions outside the collector). Those tables are guarded against
  shadowing by other state, so moving them onto the binding is a change to be
  made with the dictionary semantics in hand, not a refactor.
- One workload, the compiler's own source; instructions, not time.
