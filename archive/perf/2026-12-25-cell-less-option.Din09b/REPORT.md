# `Option` values without a cell

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement, landed. With `None` held as the word 2 and `Some x` as
the word of `x`, `check` of the compiler allocates 6.0% fewer bytes and runs 2.6%
fewer instructions at the same count of collections; the code generator emitting
the compiler allocates 3.7% fewer bytes. A loop that builds and matches nested
options allocates nothing as a built binary and runs 16% fewer instructions on
the bytecode VM.
**Sources:** baseline `main` `48be31d905cf43125f6852dc3fd46fcc5a211c01`; candidate
the change this report lands with, on that commit.
**Related work:** `compiler/RUNTIME-DESIGN.md` §8.8 specifies the representation.
An earlier prototype in the native code generator alone measured 5.2% of `check`'s
bytes and 2.9% of its instructions on `main` `1e0615bdb`; this report measures
the change as landed, with the runtime and the VM moved too.

## Conclusion

- `Some` cells were about a tenth of the cells `check` allocates. The change
  removes all of them: a `Some` is built with a mask, a compare and a select, and
  no call to the allocator.
- The gain on the compiler is in bytes and peak memory first (6% of each on
  `check`), then instructions (2.6%). The count of collections does not move at
  this heap size, so the instruction gain is the allocator's and the cells' own.
- CPU seconds moved the same way on every pair of runs but one, and the box was
  loaded (load average 10 to 15 on 12 cores), so the report claims instructions
  and bytes and not seconds.
- Reading a payload costs a mask, a compare, an add and a select where it was a
  load. On the VM the read is one instruction with no superinstruction fused
  around it, where a field read can fuse with the slot load before it. The VM
  loop below is still 16% cheaper, because the `Some` it reads was not allocated.

## Method and controls

- Each arm is its own tree, built with two `FORCE_EMITTER_REBUILD=1 make medaka`
  so that `./medaka` is compiled by its own code generator
  (`.claude/skills/benchmark-emitter/SKILL.md`). Debian clang 21.1.8, the build's
  default flags, units linked (the default outside CI).
- Both arms read the same sources, those of the baseline tree: `check` of
  `compiler/driver/medaka_cli.mdk`, and the code generator over the compiler
  (`medaka_emitter stdlib/runtime.mdk stdlib/core.mdk compiler/driver/medaka_cli.mdk compiler stdlib`,
  `MEDAKA_CORE_LINT=0`). `check`'s output is byte-identical between the arms. The
  emitted IR is not, by design: each arm emits with its own representation.
- `MEDAKA_NO_CHECK_STORE=1`, so every `check` does the whole work. `GC_MARKERS=1`,
  so the collector's own instructions are one thread's.
- Bytes: `GC_get_total_bytes()` read under gdb at `exit`, once an arm
  (`bytes.gdb.txt`); it is exact. Instructions and CPU: `perf stat -e
  instructions:u,cycles:u,task-clock`, arms interleaved, three runs of `check` and
  two of the emitter. Peak memory: `/usr/bin/time`'s maximum resident set.
  Collections: counted from `GC_PRINT_STATS=1`.
- The loop is `opt_loop.mdk.txt`: three million iterations that build an
  `Option (Option Int)` and match all three shapes. Its printed total,
  2400001400000, was derived by hand before the run. On the VM the interval
  includes compiling the 14-line program (`MEDAKA_NO_RUN_CACHE=1`).
- Scripts as run: `ab.sh.txt`, `vm_ab.sh.txt`. Their paths are machine-local.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| `check` of the compiler | bytes allocated | 8,949,017,200 | 8,413,582,688 | -6.0% |
| | instructions (each of 3 runs) | 54.04 G | 52.65 G | -2.6% |
| | collections | 12 | 12 | 0 |
| | peak resident memory | 2,258 MB | 2,131 MB | -5.7% |
| | CPU seconds (3 runs) | 14.49, 17.45, 17.14 | 15.30, 15.79, 14.90 | noisy |
| code generator over the compiler | bytes allocated | 23,226,471,600 | 22,358,007,872 | -3.7% |
| | instructions (2 runs) | 148.10 G, 150.45 G | 145.11 G, 144.97 G | -2.0% to -3.6% |
| | collections | 20 | 20 | 0 |
| | peak resident memory | 4,410 MB, 4,471 MB | 4,304 MB, 4,300 MB | -2.4% to -3.8% |
| | IR printed | 143,592,900 bytes | 141,697,525 bytes | -1.3% |
| | CPU seconds (2 runs) | 56.91, 58.55 | 52.80, 52.14 | -7% to -11%, loaded box |
| option loop, bytecode VM | instructions (each of 2 runs) | 6.444 G | 5.408 G | -16.1% |
| option loop, built binary | instructions | 0.291 G | 0.116 G | -60% |
| | bytes allocated | 64,008,944 | 6,976 | all of the loop's |

## Evidence and validation

- `measurements.txt` is the output of the run, both builds' exits included.
- Correctness: the compiler built with the change reproduces its own IR byte for
  byte from the re-minted seed (`test/selfcompile_build_fixpoint.sh`, C3a and C3b);
  `test/engine_fixtures/option_words.mdk` gives its hand-derived pin on the tree
  evaluator, the VM, the native backend and Wasm; the VM's C tests
  (`compiler/backend/bc_vm_test.mdk`) and the process runtime's fixtures pass.
- An independent adversarial review ran about 130 generated programs over nested
  options, user types, static data, generic wrappers and patterns on the VM and
  natively against independently computed output, and 18 stdlib test files on
  both, and found no wrong value.
- Not run here: the full gate suite (CI's), macOS.

## Limits and follow-up

- The measurement is of the compiler's own verbs and one loop. A program that
  rarely builds a `Some` gains nothing and pays the payload read's three extra
  instructions at each match of one.
- Where a payload's type is known not to be an `Option` or a type variable, the
  build and the read could both be nothing. The change does not use types.
- Generational mode was not re-measured; the prototype gained a little more
  under it (3.7% of `check`'s instructions).
