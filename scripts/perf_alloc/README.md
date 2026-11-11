# scripts/perf_alloc

A two-arm (or N-arm) harness for allocator changes in `runtime/medaka_rt.c`. It is a measurement
tool, not a gate: nothing here runs in CI.

## What it is

`arms.py` holds a registry of arms. An arm is a function `patch_<name>(src) -> src` applied to the
live `runtime/medaka_rt.c` of the tree you point it at. For each arm it builds, through that arm's
own `MEDAKA_ROOT` symlink farm, the compiler (`medaka_cli.mdk`), the emitter
(`llvm_emit_modules_main.mdk`) and each program in `workloads/`. Unless an arm also patches compiler
sources (below), the arms differ only in the runtime object.

`measure.py` runs workloads x arms x rounds, interleaved (arms alternate within every round), each
under `perf stat -e instructions:u,cycles:u`.

## How to run

```sh
python3 scripts/perf_alloc/arms.py --list
python3 scripts/perf_alloc/arms.py --root /abs/tree --work /abs/empty/scratch preflip base
python3 scripts/perf_alloc/measure.py --root /abs/tree --work /abs/empty/scratch --rounds 3 preflip base
```

`--progs-only` builds an arm's root and its workload programs but not its compiler or emitter:
enough for the program workloads and for pointing the stress gate at the arm. It applies no compiler
patch and builds the programs with the live compiler, or with the compiler named by `MEDAKA_BIN` when
that is set; a runtime-only variant whose programs must call a candidate's inline entry points needs
`MEDAKA_BIN=<work>/<candidate>/medaka`. The first arm named
is the reference. A full build of three arms is a few minutes; a 3-round
measurement of the five workloads is about 15 minutes. On the shared box prefix with `nice` and set
`MEDAKA_CODEGEN_JOBS` (`arms.py --jobs`, default 4).

To add an arm, write `patch_<name>` in `arms.py` (use `sub`, which asserts the text it replaces
occurs exactly once). `preflip` and `ptrfree_prechange` are the runtime before the padding byte was
removed and before the pointer-free free lists, read from git. Arms named `mut_*` are seeded unsound
runtimes that `test/diff_compiler_gc_stress.sh` must be shown red against:
`mut_ptrfree_roots_unpushed` (the pointer-free lists without their push-other-roots callback) and
`mut_ptrfree_skip_top` (the callback never pushes the 369..384 byte class) for the pointer-free free
lists, `mut_interior_pap` for interior pointers:

```sh
MEDAKA_ROOT=/abs/scratch/mut_ptrfree_roots_unpushed/root MEDAKA_BIN=/abs/tree/medaka \
  sh test/diff_compiler_gc_stress.sh
```

## Compiler-patch arms

An arm may add `cpatch_<name>(path, src) -> src`, called with every repo-relative
`compiler/**.mdk` path and its text; return `src` to leave a file alone (at least one file must
change). `patch_<name>` stays required and is the identity for a compiler-only arm. Such an arm's
`root` holds real copies of `compiler/`, `stdlib/` and `runtime/` (the checked-in tree is never
written) and its compiler is built the way `make medaka` builds it: `test/build_native_medaka.sh`
run from that tree, so stage A rebuilds the emitter from the patched sources with the live tree's
emitter and stage B builds `medaka_cli` with the result. The measured compiler's own code was
therefore emitted by the patched emitter (`medaka` only). On an arm that changes codegen,
`<work>/<arm>/medaka_emitter` (what `emit` runs and what `medaka build` spawns) is the stage-A copy,
emitted by the LIVE emitter, so it contains none of the change. To measure `emit` or the emitter half
of `build`: rebuild it in the arm root with `FORCE_EMITTER_REBUILD=1 sh <root>/test/build_native_medaka.sh`,
copy `<root>/medaka` and `<root>/medaka_emitter` back to `<work>/<arm>/`, then re-run
`MEDAKA_ROOT=<root> <work>/<arm>/medaka interface write <root>/stdlib/core.mdk`. The harness does not do this
stage C. The build cache is private to the arm
(`<work>/<arm>/buildcache`), so no other tree's binary can be served, and the log is
`<work>/<arm>/compiler_build.log`. The arm's workload programs are built by its own compiler, and
`measure.py` runs it with `MEDAKA_ROOT` set to the arm's tree so the baked source fingerprint
matches. `cmt_emit` (a comment line appended to `compiler/backend/llvm_emit.mdk`) is the test arm: a
change that cannot alter behaviour. Compare cpatch arms with each other and use `cmt_emit` as the
reference, not `base`: `base`'s compiler is unstamped, so it prints "prelude interface stale" on every
`check` (the digests differ by construction and `measure.py` exits 3); it is a single-module
`medaka build`, not the partitioned ThinLTO of `build_native_medaka.sh`; and it lacks the 128 MiB
initial-heap object only the stage-B build defines.

`inline_alloc` (both kinds) and `inline_alloc_atomic` (pointer-free only) are the #5061 inline-hit-path prototypes; `inline_alloc_barrier`, `mut_inline_no_pop` and `mut_inline_heads_unscanned` are runtime-only variants for their programs (built with `--progs-only` and `MEDAKA_BIN=<work>/inline_alloc/medaka`), and `archive/perf/2026-11-10-inline-alloc.Nc2YS0/REPORT.md` is the measurement.

## Workloads (fixed)

| name | what is run |
|---|---|
| `build` | a cache-cold `medaka build` of `compiler/driver/medaka_cli.mdk` by the arm's compiler, into a scratch binary. Opt-in (`--workloads build,...`); one run per round with a fresh private `MEDAKA_CACHE_DIR`; `MEDAKA_ROOT` is `<work>/buildroot`, one directory for every arm (the compiler bakes the root's path and a fingerprint of its `compiler/` and `stdlib/` into the binary): real copies of the live tree's `compiler/` and `stdlib/`, with `runtime/` pointed at the arm's, so binaries differ only through what the arm changed. Records the output binary's size and splits process-tree CPU seconds into clang/linker and emitter+driver |
| `check` | `medaka check compiler/driver/medaka_cli.mdk` |
| `emit` | the emitter binary alone on the same entry |
| `listsum`, `mandel`, `wordfreq` | the programs in `workloads/*.mdk.txt` (stored with a `.txt` suffix so the lint hook does not read them as compiler source), built once per arm, run to completion (`--reps` runs per round) |

## measure.json

```
{ "schema": 2, "link": "ThinLTO"|"plain", "reference": <arm>, "arms": [..], "rounds": N, "reps": N,
  "results": { <workload>: { <arm>: {
      "runs", "instr_median", "instr_spread", "cycles_min", "cpu_s_min",
      "rss_mib", "digest", "digest_equal",
      "binary_bytes", "clang_cpu_s", "emitter_cpu_s"  (build only) } } } }
```

`instr_median`/`instr_spread`: user instructions, median and max-min. `cycles_min`: minimum user
cycles. `cpu_s_min`: minimum user+sys CPU seconds. `rss_mib`: maximum peak RSS. `digest`: hash of
exit code, stdout and stderr. `link` is the link mode `medaka build` takes on this box, `detectLto` replayed at measurement time
with a literal `clang` (`CC` is ignored; `MEDAKA_NO_LTO` non-empty or no absolute `ld.lld` path means
plain). The programs and compilers were linked earlier, possibly under another environment, so the
field is one value per file and not each binary's own link mode. For `build`, `digest` is the
built binary's hash. `clang_cpu_s` is the CPU of every clang invocation (a `CC` shim records the
`wait4` rusage of each, descendants included, so lld and its backend threads count);
`emitter_cpu_s` is the whole tree's CPU minus that, i.e. emitter plus driver; both are from the run
with the least total CPU. Wall time is not recorded and is not a metric. `measure.py` exits 3
if an arm's digest differs from the reference's.

## What it does NOT prove

- A `build` CPU split is one tree's accounting on a loaded box, not a profile of either half; the
  instruction count covers the whole tree and cannot be split.
- A compiler-patch arm proves the patched emitter builds and the build's output matches `base`;
  it does not prove the patch is sound. The stage-A emitter is not run through the self-compile
  fixpoint.

- `preflip` is the pre-flip runtime (git history) and `base` the live tree; a faster arm is not a safe one. The
  soundness evidence is `test/diff_compiler_gc_stress.sh`, and it covers only the programs it lists.
- Counts are for this box and this libgc (8.2); the inline free lists are libgc-8.2-only.
- The cycle and CPU-second minima still move with box load; the instruction count does not. A
  difference inside `instr_spread` is noise.
- The workloads are five programs. A change that helps them can still hurt an allocation shape they
  do not have.
