# String-keyed map lookups in `check`: where they go and what hashing would save

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** inconclusive; sized, nothing built. 29.6% of the instructions of
`check` of the compiler run under a function of `map`, `set` or
`support/ordmap`. The lookups are many and shallow: 27 million of them visit
4.9 tree levels each on average. A lookup in the stdlib's `HashMap` costs about
160 instructions at any size, against 250 to 790 for the tree, and an insert
about 550 against 850 to 2,700. The gain on `check` depends on which maps can
stop being persistent, which this screen did not settle.
**Sources:** `main` `14f33e4e1` (the commit that merged PR #6009).
**Related work:** the
[compact regions screen](../2026-12-25-compact-regions-screen.AabuPN/REPORT.md)
measured marking at 7.2% of the same run.

## Conclusion

- **Share.** Under the generational mode, `check` of the compiler runs 49.09 G
  instructions. 29.6% are under a map function: 23.9% in the map's own code
  (about 5 points of it the allocation and collection its inserts cause), 4.1%
  in `memcmp`, 1.6% in comparison instances. By function entered: `get` at
  `String` 8.9%, `insert` at `String` 7.1%, `omHasKey` 3.9%, `omFromNames`
  2.7%, `get` at `RegKey` 2.4%, `omFromPairs` 1.6%.
- **No hot caller.** The top caller, `visibility.originsByName`, is 2.1%; the
  top ten together are under 10 points. The cost is the structure's, not a
  call site's.
- **Shallow.** 16.5 M `get` calls visit 98 M nodes, 10.5 M `has` calls 35 M,
  4.0 M `insert` calls 16 M. A third of the lookups are in a map of eight
  entries or fewer; none of the `get` calls is in a map over 4,096.
- **The tree's loop is already tight**: about 45 instructions a level with the
  string comparison inlined and the first byte tested before `memcmp`.
- **Hashing the key costs about 100 instructions** (`hashString` is FNV-1a, a
  byte at a time), which is two tree levels. A tree ordered by hash first
  therefore gains 7% a lookup at 32 keys, 31% at 1,000 and 41% at 30,000.
- **The stdlib `HashMap` is flat**: 157, 164 and 171 instructions a lookup at
  those sizes, with the hash the larger half.

Estimates for `check`, from the benchmark's ratios weighted by where the
counted levels fall (none of these was built):

| Change | Reaches | Estimated gain |
|---|---|---:|
| a tree ordered by hash first, in place of every string-keyed map | all lookups | about 3% |
| a hash table for the lookups | maps that need no earlier version | up to 8% if it were all of them |
| a word-at-a-time string hash | every hashed call | about 70 instructions a call |

## Method and controls

- `./medaka` of the tree above, a default build. `check
  compiler/driver/medaka_cli.mdk` with `MEDAKA_NO_CHECK_STORE=1`,
  `GC_MARKERS=1`, `MEDAKA_GC_GENERATIONAL=64`: 49.09 and 49.10 G instructions.
- Attribution: one run under `perf record -e instructions:u -F 400
  --call-graph dwarf,16384` (5,721 samples), read by
  [askers.mdk.txt](askers.mdk.txt). A sample is walked from its leaf to the
  first frame that is not the collector, the runtime, a comparison instance or
  a map function; that frame is the caller. Shares under 0.3% rest on fewer
  than 20 samples.
- Counts: [map-stats.patch.txt](map-stats.patch.txt) counts calls and nodes
  visited in `get`, `has` and `insert` by the size of the map entered, for
  every key type. It was built, run once and removed.
- Micro-benchmark: [bench.mdk.txt](bench.mdk.txt), a built binary. Keys are the
  first n of the 62,608 distinct identifiers of `compiler/`; lookups are every
  key and every key with a suffix (a miss). Instructions by `perf stat`, the
  key gathering and one build subtracted. The hash-ordered tree in it is not
  balanced.

## Results

Counts on `check` of the compiler, by size of the map entered:

| | 8 or fewer | to 64 | to 512 | to 4,096 | more |
|---|---:|---:|---:|---:|---:|
| `get` calls (M) | 3.29 | 5.15 | 5.05 | 3.04 | 0 |
| nodes visited (M) | 2.72 | 29.36 | 36.57 | 29.47 | 0 |
| `has` calls (M) | 5.68 | 2.37 | 2.17 | 0.29 | 0.03 |
| nodes visited (M) | 5.23 | 10.86 | 15.69 | 2.74 | 0.47 |
| `insert` calls (M) | 2.13 | 0.72 | 0.65 | 0.47 | 0.003 |
| nodes visited (M) | 2.26 | 3.49 | 5.21 | 4.84 | 0.06 |

Instructions an operation, loop included:

| Keys | | stdlib `Map` | hash-ordered tree | stdlib `HashMap` |
|---:|---|---:|---:|---:|
| 32 | lookup | 251 | 232 | 157 |
| 32 | insert | 848 | 484 | 524 |
| 1,000 | lookup | 507 | 347 | 164 |
| 1,000 | insert | 1,714 | 1,060 | 550 |
| 30,000 | lookup | 791 | 463 | 171 |
| 30,000 | insert | 2,734 | 1,657 | 603 |

## Evidence and validation

- [askers.txt](askers.txt): shares by function entered, by caller and by leaf
  symbol. [map-stats.txt](map-stats.txt): the counts.
  [bench-results.txt](bench-results.txt), [bench-run.sh.txt](bench-run.sh.txt).
- Swapping `support/ordmap`'s alias to a hash-carrying key was tried for its
  type errors only: 82 sites in 25 modules use an `OrdMap` as a `Map String`,
  most of them to iterate its entries in key order.

## Limits and follow-up

- The estimates multiply a micro-benchmark's ratios by counted levels. The
  benchmark's keys are bare identifiers; the compiler's are often qualified
  names, longer and with shared prefixes.
- Which of the compiler's maps are built once and then only read was not
  classified. That decides how far a hash table reaches.
- A hash table iterates in no useful order. A site that prints or serialises a
  map's entries needs them sorted.
- `HashMap`'s own cost was not broken down beyond the profile: the hash loop,
  a division by the capacity, and a bucket that is a list of pairs.
