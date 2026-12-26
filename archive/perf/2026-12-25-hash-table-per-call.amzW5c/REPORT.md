# `HashMap` and `HashSet` per call: a word-wide string hash and a cell that keeps the hash

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement
**Sources:** base `622ace2b6` (main); candidate is the branch this report lands with.
**Related work:** the sizing of string-keyed map lookups in
[`../2026-12-25-string-keyed-map-lookups.EbEzKi/REPORT.md`](../2026-12-25-string-keyed-map-lookups.EbEzKi/REPORT.md).

## Conclusion

A `HashMap String` lookup takes 137 instructions where it took 174 (about 113
against 150 without the benchmark's own loop), and an insert takes 326 to 445
where it took 550 to 901. Two changes give that:

- `hashString` reads the string's bytes eight at a time. It was FNV-1a, a
  multiply for every byte.
- A bucket is a chain of cells that each hold the key's hash, the key, the
  value and the next cell. It was a list of pairs. A probe compares two
  integers before it compares keys, an entry is one cell and not two, a resize
  moves cells without hashing a key, and the slot is a mask.

`check` over the compiler is 0.2% fewer instructions (49.14 G to 49.04 G): its
hot maps are the ordered `Map`, which this does not touch. The tables are what
a caller gets by moving a map to `HashMap`; that move is not in this change.

## Method and controls

- `bench.mdk.txt`, built by `./medaka build` of each tree. Keys are the
  identifiers of `compiler/` and `stdlib/` (68,606 distinct, shuffled once);
  a run takes the first n. A lookup round asks for every key and for every
  key with a suffix (a miss); an insert build fills a fresh table with the n
  keys. Instructions and cycles by `perf stat -e instructions:u` and
  `cycles:u`, `GC_MARKERS=1`; each figure is a difference of two runs that
  differ only in the number of rounds or builds, divided by the operations
  between them. Cycles are the least of three runs and were taken on a box
  with a load of 12 to 18, so read them as a direction.
- The mode `loop` runs the lookup loop with nothing looked up: 23 to 24
  instructions an iteration, inside every lookup figure below.
- `hash-spread.c.txt`: collisions at 30 bits and chain lengths at three table
  sizes, FNV-1a against the new hash, over three key sets (identifiers,
  module-qualified names, `v1` to `v60000`).
- `check-ab.sh.txt`: `check compiler/driver/medaka_cli.mdk` with
  `MEDAKA_NO_CHECK_STORE=1`, `GC_MARKERS=1`, `MEDAKA_GC_GENERATIONAL=64`,
  twice in each tree. The two outputs are the same once the tree's path is
  taken out.

## Results

Instructions for one operation, the loop included:

| Keys | Operation | Before | New hash, old tables | After | Change |
|---:|---|---:|---:|---:|---:|
| 32 | lookup | 175.7 | 143.2 | 136.0 | -23% |
| 1,000 | lookup | 174.0 | 143.8 | 137.5 | -21% |
| 30,000 | lookup | 172.4 | 143.0 | 136.8 | -21% |
| 32 | insert | 549.8 | 480.5 | 325.7 | -41% |
| 1,000 | insert | 573.9 | 506.8 | 332.2 | -42% |
| 30,000 | insert | 901.4 | 835.0 | 445.1 | -51% |

Cycles for one operation (noisy, see above):

| Keys | Operation | Before | After |
|---:|---|---:|---:|
| 32 | lookup | 44.1 | 23.3 |
| 1,000 | lookup | 51.9 | 27.9 |
| 30,000 | lookup | 136.8 | 96.1 |
| 32 | insert | 187.3 | 87.1 |
| 1,000 | insert | 191.8 | 107.3 |
| 30,000 | insert | 816.2 | 297.2 |

The ordered `Map` in the same benchmark, for scale: a lookup takes 259, 536
and 814 instructions at the three sizes and an insert 1,128, 3,018 and 4,539.

Spread, FNV-1a against the new hash: 3 and 2 colliding pairs at 30 bits among
68,606 identifiers, 337 and 336 among 31,969 qualified names, 0 and 2 among
60,000 numbered names; mean probes for a hit at load 0.75 between 1.23 and
1.59 for FNV-1a and between 1.29 and 1.38 for the new hash
(`hash-spread.txt`).

`check` over the compiler: 49.14 and 49.13 G instructions before, 49.04 and
49.04 G after; peak resident memory 1,556 and 1,554 MB before, 1,561 and
1,553 MB after (`check-ab.txt`).

## Evidence and validation

- One definition on four engines. `reference.py.txt` is the hash written from
  its definition, apart from every engine. The native build, the VM, the tree
  evaluator and the Wasm build print its values for strings of every byte
  length from 0 to 40 and for strings of two-, three- and four-byte
  characters. That program is now `test/engine_fixtures/hash_string_lengths.mdk`
  with the reference's output as its value pin.
- One value pin moved, `engine/hash_long_inputs`, in the one line that hashes
  a string. The new value is the old one plus the difference between the two
  hashes of that string by the reference (709,059,876).
- Nothing the compiler prints depends on the order a table gives its entries.
  `order-probe.sh.txt` was run with the hash as it is and again with another
  seed constant in the C runtime: the IR emitted for the whole compiler
  (143 MB) was the same bytes, and so were the output of `lint` on four
  files, of `check --json` over two fixture directories, of `gate list
  --json`, and a VM listing.
- The order `entries`, `keys`, `values` and `toList` give for a table is the
  order they gave before for the same hashes: the slot is the same low bits,
  a new key still goes to the front of its chain, and a resize still walks
  the old buckets from 0 up.
- `stdlib/hash_map.mdk`, `stdlib/hash_map_test.mdk`, `stdlib/hash_set.mdk` and
  `stdlib/hash_set_test.mdk` pass on the evaluator and native (362 assertions).

## Limits and follow-up

- The benchmark's hits compare a key with itself, so the byte comparison in a
  hit is at its cheapest; a table whose keys are built apart from the keys
  looked up pays a `memcmp` of the key's length on each hit.
- A lookup is still about 113 instructions. What is left is the call's own
  frame, two rounds and the finalizer of the hash for a key of 9 to 16 bytes, the
  constructor checks on the table and the cell, and one `memcmp`.
- The hash is not keyed: a program that takes keys from an adversary can be
  fed keys that share a bucket, as it could before.
- A file `lint` cached under its old shard name is not found again; the next
  run writes it under the new one.
