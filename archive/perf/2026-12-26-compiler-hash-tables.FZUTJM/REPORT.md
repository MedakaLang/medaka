# The compiler's own maps: hash tables where a map is built once or grown in place

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** improvement, with rejected attempts recorded
**Sources:** measured step by step on base `fa1c6870d` (main); the whole change measured
again on bases `8ebef8d84` and `4f7b1e7e8` (main), the second being the one it lands on. The candidate is the branch this report lands with.
**Related work:** the per-call cost of `HashMap` in
[`../2026-12-25-hash-table-per-call.amzW5c/REPORT.md`](../2026-12-25-hash-table-per-call.amzW5c/REPORT.md),
and the sizing of string-keyed lookups in
[`../2026-12-25-string-keyed-map-lookups.EbEzKi/REPORT.md`](../2026-12-25-string-keyed-map-lookups.EbEzKi/REPORT.md).

## Conclusion

`check` over the compiler's own source runs 4.7% fewer instructions (45.90 G to
43.73 G on the base this lands on). The work under a `Map`, `Set` or `OrdMap` function falls from 31.1% to
23.0% of the instructions outside the collector; that share leaves out what the
hash tables themselves cost, so the instruction count is the measure of the
gain. The printed output is the same byte for byte at every step.

Two kinds of map moved to a hash table:

- **Built once, then only read.** The value becomes a `NameIndex` or a `NameSet`
  (`compiler/support/name_index.mdk`): a hash table behind an interface with no
  way to change it and no way to list it except sorted by name.
- **Held in a cell and only ever replaced by itself plus one entry.** The cell
  holds a stdlib `HashMap` or `HashSet` that is grown in place.

One map moved to a different key: the registry (`compiler/types/registry.mdk`)
is an ordered map from a 46-bit hash of the structured key to the few entries
that share it, where it was an ordered map on the structured key itself. It
stays persistent. That is the largest single step, 1.6%.

A map that is extended per scope and whose old value stays in use (the
typechecker's variable environment, the per-module prefix of a table that grows
across modules) did not move, and is most of what is left.

Peak memory did not move in a way the measurement can resolve: across the three
bases it was 4% lower, 1.6% higher and 2% lower, and a run's peak depends on
where its last collection falls.

## Method and controls

Workload: `medaka check compiler/driver/medaka_cli.mdk` over a fixed tree at
`fa1c6870d`, by the binary under test, with `MEDAKA_NO_CHECK_STORE=1
GC_MARKERS=1 MEDAKA_GC_GENERATIONAL=64`, under `perf stat -e instructions:u`.
The script is [`check-ab.sh.txt`](check-ab.sh.txt); its paths are machine-local.
Each figure is the mean of four runs unless it says otherwise. Runs of one
binary agree to about 0.015 G. Now and then a run falls 0.4 to 1.5 G away from
the others (a collection more or fewer; two were seen); those are left out of a
mean and named where they occurred. A step was kept when the mean fell by 0.03 G or more.

Every run's standard output and standard error were hashed and compared with
the base's.

Finding the maps took a profile (`perf record -e instructions:u -c 8000000
--call-graph dwarf,16384`, then [`askers.mdk.txt`](askers.mdk.txt), which walks
each sample up to the first frame outside `map`, `set`, `support.ordmap`, the
runtime and the comparison instances). Two things about reading it:

- **Samples taken inside the collector must be dropped before attributing map
  work to a caller.** A collection runs wherever the allocation that triggered
  it happens to be. Of 44 samples under `indexExports`, 35 were the collector
  marking. The tables here are over the samples with no collector frame.
- **Callgrind's inclusive cost is wrong across a tail call.** It charged 586 M
  instructions to one caller of `omFromPairs` that `perf` shows at 0.29% of the
  run. Its call counts and self costs agree with `perf`, and were used for
  counts only.

## Results

Step by step, on base `fa1c6870d` (G instructions, each row measured on the tree
holding every row above it):

| Step | After | Change |
|---|---:|---:|
| base | 48.858 | |
| the export index's name sets and constructor index (`frontend/visibility.mdk`) | 48.820 | -0.038 |
| the registry keyed by a hash of its key (`types/registry.mdk`) | 48.023 | -0.797 |
| Tarjan's three scratch tables, grown in place (`support/scc.mdk`) | 47.854 | -0.169 |
| the resolver's name sets and its field-owner index (`frontend/resolve.mdk`) | 47.323 | -0.531 |
| the bound-name table, prelude bindings, catalog names and namespace rows of a scope (`frontend/name_scope.mdk`) | 47.097 | -0.226 |
| three typechecker cells: `methodAliasEntriesRef`, `aliasMethodOriginsRef` (built once) and `methodScopeMemoRef` (grown in place) | 46.698 | -0.399 |
| total | | -2.160 (-4.4%) |

The whole change on two later bases (main gained other speedups between them):

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| `check` of the compiler, base `4f7b1e7e8` | instructions, G | 45.899 (45.903, 45.897, 45.896; a fourth run at 45.748 left out) | 43.726 (43.710, 43.737, 43.736, 43.728, 43.720) | -4.7% |
| `check` of the compiler, base `4f7b1e7e8` | peak resident memory, MB | 1,523 | 1,492 | -2.0%, inside the spread described above |
| `check` of the compiler, base `8ebef8d84` | instructions, G | 49.116 (49.125, 49.130, 49.103, 49.106) | 46.911 (46.923, 46.916, 46.895; a fourth run at 46.461 left out) | -4.5% |
| `check` of the compiler, base `8ebef8d84` | peak resident memory, MB | 1,566 | 1,592 | +1.6%, inside the spread described above |

Share of the instructions outside the collector, under a map function, by the
function entered ([before](map-shares-before.txt), [after](map-shares-after.txt)):

| Function | Before | After |
|---|---:|---:|
| all map, set and ordmap functions | 31.1% | 23.0% |
| `Map.get` at `String` | 11.0% | 8.0% |
| `Map.insert` at `String` | 5.2% | 4.1% |
| `omHasKey` | 4.1% | 3.7% |
| `omFromNames` | 2.8% | 2.5% |
| `Map.get` at the registry's key | 2.8% | none: its hash and bucket walk are outside these functions |
| `omFromPairs` | 2.1% | 1.6% |

### Measured and not kept

| Attempt | Change, G | Why not |
|---|---:|---|
| `tc_mark`'s return-position and annotation name sets as `NameSet` | +0.002 | no gain |
| `tc_mark`'s dictionary-name set as a `HashSet` grown in place | -0.026 over eight runs | under the threshold |
| the resolver's top-level table read by `stampExpr` as a `NameIndex` | -0.020 | under the threshold, and it changed six files |
| a scope's prelude constructor and namespace sets | -0.008 | no gain |
| a scope's alias table | +0.019 | slower: the table is small and rebuilt per module |
| a scope's importer table | -0.020 | under the threshold |
| `tc_stamp`'s live-span sets as `NameSet`, or not built when no finding reads them | 0.000 | the cost `perf` shows there is not these sets |

A set that is built from a list and read a handful of times gains nothing: a
hash table costs as much to build as the sorted map did. The gain is in tables
read many times for each time they are built.

### A general ordered map that compares hashes first

Benchmarked and not proposed. `OrdMap` could key its tree on `hashString name`
and compare names only on equal hashes, which would speed up every map without
touching a caller. Instructions for one lookup and one insert, the loop's own 23
included:

| Entries | `Map String`, lookup / insert | hash-first tree | `HashMap` |
|---:|---:|---:|---:|
| 8 | 181 / 692 | 213 / 712 | 136 / 282 |
| 32 | 259 / 1,127 | 248 / 1,145 | 136 / 325 |
| 100 | 354 / 1,789 | 284 / 1,457 | 139 / 382 |
| 1,000 | 536 / 3,018 | 350 / 2,148 | 138 / 332 |

At the sizes the compiler's maps have (tens to a few hundred entries) the tree
gains about a fifth on a lookup and nothing on an insert, and it enumerates in
hash order, so every caller that lists a map would need a sort. That is 2 to 3%
of `check` at best for a change to 255 importing modules.

## Evidence and validation

- Output identity: every measured run printed the same bytes as the base
  (`out=9618c8f2`, `err=d41d8cd9` in the script's output).
- Order: a `NameIndex` and a `NameSet` can be listed only sorted by name. The two
  direct uses of a stdlib table are never listed (`support/scc.mdk`,
  `methodScopeMemoRef`), and the third (`resolve.mdk`'s field-owner index) is
  listed once, by `ownsAField`, which asks whether any bucket holds a value.
- Tests: `compiler/support/name_index_test.mdk` holds the index and the set to
  the answers of an `OrdMap` built from the same pairs; the sibling tests of
  every module touched pass (`registry`, `scc`, `visibility`, `name_scope`,
  `resolve`, `tc_scope`, `tc_module`, `tc_solve`, `tc_env`, `tc_state`,
  `tc_stamp`), and `test/registry_keying_ratchet.sh` passes.
- The whole compiler checks itself with the new binary.
- The conversions outside the registry and the first step were made by three
  subagents working from [`agent-brief.md.txt`](agent-brief.md.txt) (its paths
  are machine-local), each in its own tree, and each kept step was measured again after merging.

## Limits and follow-up

- One workload, the compiler's own source. A program with few modules spends
  less of its `check` in these tables.
- Instructions, not time: the box was loaded during the runs and cycle counts
  varied by 15% between runs of one binary.
- What is left under a map function is mostly maps this method cannot move: the
  variable environment (`lookupVar`, `extendLocalVar`, `extendVars`,
  `bindingDeclared`, `lookupMethodRow`: about 2.8% of the instructions outside
  the collector), the kind and polarity indexes that each module reads as a
  prefix of a table growing across modules (`appliedKinds`,
  `paramPolaritiesByName`: 1.0%), and many small sets built per declaration. A
  faster persistent map, or names interned to integers, would be a different
  piece of work.
