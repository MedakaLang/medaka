# `check`: bulk map builds and shared per-module indexes

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement. `medaka check` of the compiler's CLI graph runs 8.4% fewer
mutator instructions and allocates 11.2% fewer bytes; with the collector on, about 4%
fewer instructions in total. The same run's collector cost did not fall with the
allocation, which led to the
[initial mark stack report](../2026-12-23-libgc-initial-mark-stack.YfthVZ/REPORT.md).
**Sources:** base `290ababcd0` (`main`); candidate is the commit "perf(check): bulk map
builds and shared per-module indexes" on branch `perf/check-map-builds`.
**Related work:** #5067 (build-once tables on `hash_map`), #4936 (`tabKeyEq`/`lookupTab`
linear lookups).

## Conclusion

Two shapes accounted for the saving, both in tables keyed by `String`.

**A list folded into a map one insert at a time.** A weight-balanced insert copies its
root-to-leaf path, about 6.5 nodes of 48 bytes. Callgrind attributed 9.55 G of 51.5 G
mutator instructions to insert and its rebalancing, and map nodes were about a fifth of
the bytes allocated.

- `map.fromList` of an unsorted list now sorts the pairs in an array (insertion-sorted
  runs of eight, bottom-up merges, in-place compaction of equal keys, the last pair
  winning) and builds the balanced tree from the array: one node per key.
- `omFromNames`, `omFromPairs`, `namesToSet`, `extendVars` and `extendBindings` send five
  or more entries through `fromList`, and through `union` when the map they extend is not
  empty. `addBinderRows` builds the binder table from its pending rows at once.
- `dedupBy` scans up to eight elements and uses a `hash_set` past that; it built a tree
  set on every call.

**A table rebuilt per module, or scanned per query.**

- The polarity table's name index was rebuilt from each module's whole prefix list
  (`setPolarityTable`, 704 M instructions). The table now travels with its index
  (`PolarityTable`) and the per-module chain extends the previous module's index.
- The row-atoms table was a list read through `lookupTab` (554 M of scans). It is now
  held as a name index only.
- `methodScopeHere` (2.06 M calls) answers a repeat of the last spelling from one slot
  in front of its memo map.
- `resolve.importNameOrigins` and `name_scope.declBinds` rebuilt a declarer map from an
  exporter's origin lists on every import of the module (675 M). `indexExports` now
  builds the three maps once per exporter.

The claim is for the whole-compiler `check`. Programs of a few modules have short
lists and small tables and were not measured.

## Method and controls

Workload: `./medaka check compiler/driver/medaka_cli.mdk` (437 files, 397 checked
modules). Both arms check the base tree's sources; each binary reads the stdlib
interface files beside itself. Do not point `MEDAKA_ROOT` at the other tree: a binary
that finds another build's interface files stale re-checks the prelude (+3.5 G).
Debian 13 x86_64, clang 19, default `make medaka` build (ThinLTO, link import policy
`hot`).

Metric. The box is shared, so wall time and CPU-seconds were recorded only as a
cross-check. Total instructions with the collector on are repeatable to 0.01% within
one state of the tree but move by 2 to 3 G when marking takes a different path (see
the mark stack report), which is larger than several of the steps below. The steps were
therefore measured with collections off:

```sh
GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=12884901888 perf stat -e instructions:u \
  /usr/bin/time -f %M ./medaka check <base>/compiler/driver/medaka_cli.mdk
```

A 12 GiB initial heap means no collection runs, so `instructions:u` is the mutator
alone and is identical from run to run, and peak RSS is the bytes allocated.
[`raw/ab2.sh.txt`](raw/ab2.sh.txt) is the script (its paths are machine-local);
[`raw/ab.sh.txt`](raw/ab.sh.txt) is the collector-on twin. The first run in a freshly
built tree writes the stdlib interface files and is discarded.

Profiles: callgrind on the collections-off run (51.5 G Ir) for inclusive costs and
callers; `perf record -e instructions:u` with the collector on for the split between
mutator and collector.

## Results

Collections off, one run each (repeat runs agree to the last digit shown ±0.001 G):

| Step (cumulative) | Mutator instructions | Allocated |
|---|---:|---:|
| base | 49.560 G | 11,187 MB |
| + `fromList` in an array; `omFromNames`, `omFromPairs`, `namesToSet` through it | 48.620 G | 10,576 MB |
| + shared polarity index, row-atoms index, method-scope slot, `addBinderRows`, `dedupBy` | 46.248 G | 10,229 MB |
| + `union` onto a non-empty map, `extendVars`/`extendBindings`, declarer maps | 45.416 G | 9,938 MB |
| as committed | 45.417 G | 9,938 MB |

| Workload | Metric and unit | Before | After | Change |
|---|---|---:|---:|---:|
| `check` of the CLI graph, collections off | mutator instructions, G | 49.560 | 45.417 | −8.4% |
| same | bytes allocated, MB | 11,187 | 9,938 | −11.2% |
| same, collector on, default markers, median of 9 interleaved runs | instructions, G | 68.60 | 65.62 | −4.3% |
| same, collector on, `GC_MARKERS=1` | instructions, G | 67.56 or 69.81 | 64.88 | −4.0% or −7.1% |
| same | collections | 17 | 16 | |

The collector-on rows do not show the allocation saving: 11% fewer bytes is one
collection fewer of 17, and the marking in the others is unchanged. Under one marker
the baseline has two repeatable readings 2.25 G apart, depending on which collection
first overflows the mark stack; the candidate stayed in the costlier of the two modes
(412 overflows against 133 or 288). CPU-seconds over the same interleaved pairs split
both ways under a load average between 6 and 17 and support no claim on their own.

With the mark stack no longer overflowing in either arm (the other report's change),
the comparison is clean. Eight interleaved pairs, default markers, a build whose only
difference is this report's compiler changes; the candidate is ahead in every pair on
every metric:

| Metric, median of 8 | Mark stack only | Mark stack and these changes | Change |
|---|---:|---:|---:|
| instructions, G | 62.62 | 57.26 | −8.6% |
| cycles, G | 72.48 | 67.36 | −7.1% |
| CPU-seconds | 25.29 | 23.57 | −6.8% |
| wall seconds | 19.10 | 17.70 | −7.4% |
| peak RSS, MB | 2,126 | 2,040 | −4.0% |

## Evidence and validation

- `check` prints the same bytes in both arms (md5 `9a86dbbb3ad10ab6398b13e65199b7b4`
  of stdout) for every measured step.
- [`raw/default-markers-base-vs-compiler-changes.txt`](raw/default-markers-base-vs-compiler-changes.txt):
  the second set of interleaved collector-on runs (five pairs; the first four pairs are
  in the session log only).
  [`raw/default-markers-stack-only-vs-both.txt`](raw/default-markers-stack-only-vs-both.txt):
  the eight pairs of the table above. [`raw/collections.txt`](raw/collections.txt): per-collection
  live size, mark time and overflow count for both arms under one marker.
- Tests added: `stdlib/map_test.mdk` (`fromList` against an insert fold for 2 to 70
  pairs with and without repeated keys, 100,000 pairs, and a property);
  `compiler/support/ordmap_test.mdk` (construction onto a non-empty map);
  `compiler/support/util_test.mdk` (`dedupBy` across the scan limit). Two mutants of the
  sort (first pair of a key wins; a merge that is not stable) fail the map tests.
- Run locally: those tests, `stdlib/map.mdk`'s doctests,
  `compiler/types/tc_decls_variance_test.mdk`, `compiler/types/runtime_types_test.mdk`,
  `test/typecheck_compiler_source.sh`, `test/diff_compiler_selfproc.sh` (58 ok),
  `make snapshot-check` after blessing the 16 touched files, the lint baseline gate.
  The full differential suite was left to CI.

## Dead ends

- **Transparent huge pages** for the heap (`madvise`): the box had no free order-9
  pages, and the run was slower.
- **The stdlib array sort** (`array.sortBy` with a closure comparator) for the bulk
  build: slower than the insert fold it replaced. The sort in `map.mdk` is written as
  top-level `Ord k =>` functions so the specialize pass copies it per instance.
- **A hash-ordered `OrdMap`**: callers rely on ascending key order when they enumerate.
- **`hash_set.fromList` for name sets**: about 570 instructions per element with its
  resizes, no better than the sorted build, and it changes the type callers hold.
- **Retention alone**: slimming the stamp queue was worth about 5% of marking; not
  holding every module's trees to the end of the run is a redesign.
- **Total instructions with the collector on as the A/B metric** for steps of a few
  percent: see Method.

## Limits and follow-up

Measured and left, largest first (baseline callgrind, collections off):

- `fromList` reaches `String.compare` through the dictionary in the compiler binary
  (0.48 G): the specialize pass selects a recursive function or a call that passes a
  lambda, and `fromList` is neither.
- The alias table (`aliasTableRef`) is a list read through `lookupTab`: 591 M of scans
  over about fifteen readers.
- `mregLookupK`: 967 M for 638,574 lookups, about 1,480 instructions each, in the
  derived structural `Ord` of `RegKey`.
- `exhaust.oGetCtors` scans `Oracle.typeCtors`: 287 M.
- `Map.get` allocates a `Some` per hit (8.3 M allocations).
- After this change `String`-keyed lookups are still about a fifth of the mutator:
  16.4 M `get` and 7.9 M `has` calls at about 17 comparisons each.
