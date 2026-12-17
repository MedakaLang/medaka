# VM: a located `xs[i]` on an Array reads in one opcode

**Status:** CLOSED RECORD.
**Date:** 2026-12-17
**Outcome:** improvement (modest)
**Sources:** baseline `d57190912a` (branch `vm/b2-vm-loops`); candidate is that
commit plus the `ARRAY_INDEX` opcode on `vm/b2-array-index`.
**Related work:** follows
[the byte-loop report](../2026-12-17-vm-byte-loops.3z5GeO/REPORT.md), whose
programs and `ir.sh` this measurement reuses.

## Conclusion

A located `xs[i]` on an `Array` in VM code no longer calls the prelude's
`arrayIndexAt`, which runs as native code, through the VM's native-call
boundary. It runs as one bounds-checked instruction carrying the read's site.
On the indexed loop this saves 119 instructions per element (1426 to 1307,
-8%). Wall time moves by a similar few percent; the gain is real but small.

The remaining cost of an array operation is its runtime validation
(`mdk_vm_array`: the value is a heap array whose length word fits its
allocation), paid by both `ARRAY_LENGTH` and `ARRAY_INDEX`, and the per-dispatch
checks. Both stay.

A read whose site argument is not the site sentinel, such as the literal 0
the `Index` impl passes, keeps the call: with no site, the abort takes its
location from the surrounding calls, and running the read in place would
remove one of them.

## Method and controls

As in the byte-loop report: each arm is `make medaka` in its own tree, and
`sh ../2026-12-17-vm-byte-loops.3z5GeO/ir.sh <base> <candidate> <input>` counts
whole-process instructions under callgrind at 100 000 and 500 000 random bytes
after one warming run; the per-element figure is the difference over 400 000.
Wall time: five runs of each arm on 5 000 000 bytes, user plus system seconds,
on a shared box at load average under 2.

## Results

| Workload | Metric and unit | Before | After | Change |
|---|---|---:|---:|---:|
| `read.mdk` | instructions per byte | 3 | 3 | 0 |
| `loop.mdk` (no indexing) | instructions per element | 866 | 866 | 0 |
| `idx2.mdk` (`bytes[i] == 0` guard) | instructions per element | 1426 | 1307 | -8% |
| `fold.mdk` | instructions per element | 1031 | 1031 | 0 |
| `idx2.mdk`, 5 MB | best of five, user+sys seconds | 0.39 | 0.37 | -5% |

## Evidence and validation

Raw counts: `ir.txt`. An out-of-range read prints the same message and
location as before (`oob.mdk:3:11: runtime error [E-INDEX-OOB]: index 5 out of
bounds`, and the negative-index case), and `diff_compiler_index_oob` compares
`medaka run` with a built binary over the index fixtures, the in-range
boundaries included. `vm_run_test` pins that a located read lists as
`ARRAY_INDEX` with no `arrayIndexAt` call, and its trap location.

## Limits and follow-up

- Only `Array` reads are covered; `List` and `String` reads still call their
  native twins.
- The VM's native-call boundary itself, paid by every stdlib call from VM code
  and by `fold`'s callback in the other direction, is not measured here.
