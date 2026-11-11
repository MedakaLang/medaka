# VM execution scaling and tail-space checks

**Status:** CLOSED RECORD.
**Date:** 2026-11-11
**Outcome:** Scaling gate calibrated; three negative controls rejected.
**Sources:** Candidate `75f3d8077a1b8f852c0bbaadd80d9a7497a5ba92` and its first parent.
**Related work:** #4799.

## Conclusion

The VM executes the three measured workloads with approximately linear machine
instruction growth. Tail recursion retains two frames and nine stack words as
input grows from 2,000 to 8,000. Non-tail recursion and list construction use
linear stack space. These are execution measurements, not startup or compiler
latency measurements.

An injected nonallocating quadratic scan passed the bytecode-step and space
checks but failed the machine-instruction growth check. Increasing the local
capacity on every tail call preserved the result but failed the space bound.
An empty Callgrind annotation failed rather than grading zero work.

## Method and controls

The existing eval-scaling gate now compiles checked Int programs through
`vm_object_main`, then runs the encoded objects through `test/vm/profile.c`.
The C probe is built at `-O2 -g -fno-lto`. Callgrind starts collection on
`mdk_vm_run`; parsing, elaboration, bytecode emission, loading and initialization
are outside that interval. Inclusive Ir includes runtime calls and stack growth.
`GC_INITIAL_HEAP_SIZE=268435456` is set for each fresh process. There is one
sample per size; wall time is not graded or reported.
The calibration host is Debian x86-64, with Clang 21.1.8 and Valgrind 3.24.0.

```sh
make medaka
FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one vm_object_main
EVAL_VM_ONLY=1 sh test/diff_compiler_eval_scaling.sh
```

Each sample must return its input size, report positive counters, and produce
exactly one nontrivial `mdk_vm_run` Ir count. Both successive Ir growth ratios
must be below 3. Tail recursion must remain within 16 frames and 256 words and
have identical peak space across sizes. The depth and list cases require
between N and N+16 frames with at most 64 words per frame.

## Results

| Shape | N | Ir | Bytecode steps | Peak frames | Peak words |
|---|---:|---:|---:|---:|---:|
| tailrec | 2,000 | 5,231,823 | 30,015 | 2 | 9 |
| tailrec | 4,000 | 10,453,823 | 60,015 | 2 | 9 |
| tailrec | 8,000 | 20,897,823 | 120,015 | 2 | 9 |
| depth | 2,000 | 4,944,719 | 26,012 | 2,002 | 8,006 |
| depth | 4,000 | 9,927,205 | 52,012 | 4,002 | 16,006 |
| depth | 8,000 | 19,757,546 | 104,012 | 8,002 | 32,006 |
| listwalk | 2,000 | 17,700,687 | 100,032 | 2,002 | 8,006 |
| listwalk | 4,000 | 35,433,894 | 200,032 | 4,002 | 16,006 |
| listwalk | 8,000 | 70,775,664 | 400,032 | 8,002 | 32,006 |

The existing `clos_deep_tco` fixture completes with result 999,996 after
1,014,999,985 bytecode instructions, using four frames and 58 stack words.
[quota.log](quota.log) records a direct probe with its instruction limit set to
zero. The former one-billion default cutoff was below this finite workload;
the candidate removes that default while retaining explicit C API budgets.
The public CLI regression and required-Wasm differential also pass this fixture.

To reproduce the direct counter observation on the calibration host:

```sh
sed 's/16000000, 2000000, 1000000000/16000000, 2000000, 0/' \
  test/vm/profile.c > /tmp/profile-noquota.c
clang -std=c11 -O2 -pthread -Iruntime /tmp/profile-noquota.c \
  runtime/vm/*.c runtime/medaka_rt.c runtime/medaka_process.c \
  -lgc -lm -o /tmp/profile-noquota
entry=$(test/bin/vm_object_main stdlib/runtime.mdk stdlib/core.mdk \
  test/wasm/fixtures/clos_deep_tco.mdk /tmp/loop.bco)
/tmp/profile-noquota /tmp/loop.bco "$entry"
```

## Evidence and validation

[baseline.log](baseline.log) records all nine samples. The
[quadratic control](quadratic.log) performs a volatile scan over the remaining
counter at each tail call: Ir grows 12,760,809 → 40,511,809 → 141,013,809 while
the result, dispatch counts and peak space remain unchanged. The
[capacity control](tail_capacity.log) increments the callee's slot count on each
tail call: the first sample returns 2,000 but peaks at 2,008 words, failing the
space bound. [empty_profile.log](empty_profile.log) records rejection of an
annotation tool that exits successfully without output.

The C-only mutations are shown in [quadratic.patch](quadratic.patch) and
[tail_capacity.patch](tail_capacity.patch). They were
applied separately and restored byte-for-byte after execution. The mutated
runtime was freshly compiled for each sample; the unchanged compiler oracle
only prepared bytecode. The mutation runs set `CI=1` solely to bypass the local
oracle timestamp check after those C-only edits. No mutation remains in the
candidate.

The [complete gate run](full.log) also passes the existing eval and Core
measurements after restoring the runtime. The driver probe suite passes 12/12,
architecture checks pass 121/121, and native VM integration passes 28/28,
including the existing tests of explicit instruction limits. Compiler source
checks cover the CLI and 77 entries; self-processing passes 58/58.

## Limits and follow-up

The arm covers direct tail calls, non-tail calls, list construction and traversal.
It does not establish bounds for every higher-order call or native callback, nor
measure compilation, initialization, REPL state or whole-command latency. It
uses Valgrind on the required Linux gate; these figures do not claim macOS
performance. Further default-interpreter acceptance remains tracked by #4799
and #4804.
