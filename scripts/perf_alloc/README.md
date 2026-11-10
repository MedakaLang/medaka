# scripts/perf_alloc

A two-arm (or N-arm) harness for allocator changes in `runtime/medaka_rt.c`. It is a measurement
tool, not a gate: nothing here runs in CI.

## What it is

`arms.py` holds a registry of arms. An arm is a function `patch_<name>(src) -> src` applied to the
live `runtime/medaka_rt.c` of the tree you point it at. For each arm it builds, through that arm's
own `MEDAKA_ROOT` symlink farm, the compiler (`medaka_cli.mdk`), the emitter
(`llvm_emit_modules_main.mdk`) and each program in `workloads/`. The arms therefore differ only in
the runtime object.

`measure.py` runs workloads x arms x rounds, interleaved (arms alternate within every round), each
under `perf stat -e instructions:u,cycles:u`.

## How to run

```sh
python3 scripts/perf_alloc/arms.py --list
python3 scripts/perf_alloc/arms.py --root /abs/tree --work /abs/empty/scratch preflip base
python3 scripts/perf_alloc/measure.py --root /abs/tree --work /abs/empty/scratch --rounds 3 base nopad
```

`--progs-only` builds an arm's root and its workload programs but not its compiler or emitter:
enough for the program workloads and for pointing the stress gate at the arm. The first arm named
is the reference. A full build of three arms is a few minutes; a 3-round
measurement of the five workloads is about 15 minutes. On the shared box prefix with `nice` and set
`MEDAKA_CODEGEN_JOBS` (`arms.py --jobs`, default 4).

To add an arm, write `patch_<name>` in `arms.py` (use `sub`, which asserts the text it replaces
occurs exactly once). Arms named `mut_*` are seeded unsound runtimes; `mut_ptrfree_roots_unpushed`
(the live runtime without its push-other-roots callback) is the one `test/diff_compiler_gc_stress.sh`
is shown red against for the pointer-free free lists, `mut_interior_pap` for interior pointers:

```sh
MEDAKA_ROOT=/abs/scratch/mut_ptrfree_roots_unpushed/root MEDAKA_BIN=/abs/tree/medaka \
  sh test/diff_compiler_gc_stress.sh
```

`ptrfree_prechange` is the runtime before the pointer-free free lists of #5060 landed, the reference
for measuring them. `proto_ptrfree_kind` and `proto_ptrfree_roots` are the two prototypes of that work
(a private kind tracing word 0, and PTRFREE lists marked from a push-other-roots callback; the live
runtime is the second), each with a refill-cadence mutant, `proto_mut_ptrfree_kind_untraced` and
`proto_mut_ptrfree_roots_unpushed`. `mut_ptrfree_head_only` (a head-only free list) is history too.
The prototype arms and it apply to the `ptrfree_prechange` text. The comparison is
`archive/perf/2026-11-10-ptrfree-design.2xItWz/REPORT.md`.

## Workloads (fixed)

| name | what is run |
|---|---|
| `check` | `medaka check compiler/driver/medaka_cli.mdk` |
| `emit` | the emitter binary alone on the same entry |
| `listsum`, `mandel`, `wordfreq` | the programs in `workloads/*.mdk.txt` (stored with a `.txt` suffix so the lint hook does not read them as compiler source), built once per arm, run to completion (`--reps` runs per round) |

## measure.json

```
{ "schema": 1, "reference": <arm>, "arms": [..], "rounds": N, "reps": N,
  "results": { <workload>: { <arm>: {
      "runs", "instr_median", "instr_spread", "cycles_min", "cpu_s_min",
      "rss_mib", "digest", "digest_equal" } } } }
```

`instr_median`/`instr_spread`: user instructions, median and max-min. `cycles_min`: minimum user
cycles. `cpu_s_min`: minimum user+sys CPU seconds. `rss_mib`: maximum peak RSS. `digest`: hash of
exit code, stdout and stderr. Wall time is not recorded and is not a metric. `measure.py` exits 3
if an arm's digest differs from the reference's.

## What it does NOT prove

- `preflip` is the pre-flip runtime (git history) and `base` the live tree; a faster arm is not a safe one. The
  soundness evidence is `test/diff_compiler_gc_stress.sh`, and it covers only the programs it lists.
- Counts are for this box and this libgc (8.2); the inline free lists are libgc-8.2-only.
- The cycle and CPU-second minima still move with box load; the instruction count does not. A
  difference inside `instr_spread` is noise.
- The workloads are five programs. A change that helps them can still hurt an allocation shape they
  do not have.
