# Compiler build time: one edit from 4:47 to about 1:15

**Status:** CLOSED RECORD.
**Date:** 2026-12-22
**Outcome:** improvement
**Sources:** baseline `99ee11d01` (`main`); candidate branch `perf/build-speed`, measured at the commits named in each table.
**Related work:** the pull request that carries this report.

## Conclusion

A rebuild of `./medaka` after a one-line edit to an ordinary compiler module went
from 4:47 and 699 CPU-seconds to 1:10 to 1:16 and 87 to 96 CPU-seconds. A
rebuild with no change went from 2:47 / 285 to 1:15 / 88. An edit inside the
typechecker takes 1:35 / 129, and an edit to a module nearly everything imports
(`compiler/support/util.mdk`) went from 6:05 / 871 to 2:12 / 263. A tree with a
type error is refused in 6 to 30 s.

Four changes carry most of it, in this order of effect:

1. **Generated code goes to the partition of the module it was made for.** The
   build cuts the emitted IR into one partition per source module and compiles
   each through a content-keyed cache. Lifted lambdas, specialisation workers,
   static-argument copies, module initialisers and the registration image all
   landed in one 29 MB `program` partition, and partitions were named by
   ordinal, so a one-line edit recompiled most of the program and the ThinLTO
   link took 150 s. After: an edit changes one or two of about 1,586
   partitions and the link takes 5 to 14 s.
2. **One stage.** `medaka` runs as the emitter under its other name, so an
   earlier `medaka` compiles the tree directly and the stage that rebuilt the
   emitter first is not taken. CI, a release, `MEDAKA_TWO_STAGE=1` and an edit
   to the code generator or the runtime still take two stages.
3. **The cost of finding cached objects.** With every partition cached, a
   build still spent about 20 s cutting the IR (gawk) and looking 1,586
   objects up at a dozen processes each. Batched lookup and mawk: about 7 s.
4. **Work the emitter did not need to do**: an association list behind three
   emitter caches, a final text audit that built a token for every word of
   127 MB of IR, a TRMC walk whose answer was always empty, a typechecker table
   that grew by one row per alias per module, and the Core lint, which in a
   one-stage build checks an earlier build's passes.

Adding a `data` type or a source file used to renumber every type id or file
id after it and recompile 300 to 435 partitions; ids are now placed by a hash
of the name, and those edits change 1 to 3.

What is not done: the emit itself is still one process over the whole program
(about 48 s for the CLI graph). Caching typecheck results per module and
emitting the back end per module are the remaining structural steps; see
Limits.

## Method and controls

- Box: the shared 12-core development box, load average 5 to 16 during the
  measurements, never idle. Wall times move with load; CPU-seconds (user +
  system of the whole build, `/usr/bin/time -v`) are the steadier figure, and
  instruction counts are quoted where a change was judged on them.
- Every build: `MEDAKA_CODEGEN_JOBS=4`, a private `MEDAKA_SCRATCH` holding the
  partition and ThinLTO caches (warm), `MEDAKA_BUILD_CACHE_DIR=` (the
  whole-binary cache off, so every build really emits and links).
- Edits: `leaf` appends an element to a list in `compiler/tools/mcp.mdk`;
  `closure` changes a lambda body in `compiler/types/tc_unify.mdk`; `hub`
  changes a function body in `compiler/support/util.mdk`. Each edit is reverted
  before the next, and each build is followed by `medaka run` and `medaka
  build` of a three-line program, whose output is checked.
- Emitter measurements: the CLI graph (`compiler/driver/medaka_cli.mdk`, 435
  modules), `perf stat`, and `GC_MARKERS=1` where instruction counts are
  compared (parallel markers move them by 5%). Emitted IR was compared with
  `cmp` for every emitter change.

## Results

### Whole builds (wall / CPU-seconds)

| Build | `main` | partitions fixed, two stages | one stage | + batched lookup, mawk, emitter fixes | + lint off | + package heap, hashed ids (`a4476e163`) |
|---|---:|---:|---:|---:|---:|---:|
| leaf edit | 4:47 / 699 | 2:07 / 208 | 1:49 / 138 | 1:22 / 101 | 1:16 / 96 | 1:10 / 87 |
| typechecker-closure edit | n/a | 3:19 / 350 | 2:43 / 210 | n/a | 2:17 / 184 | 1:35 / 129 |
| hub edit | 6:05 / 871 | 4:26 / 599 | 3:11 / 340 | n/a | 2:54 / 332 | 2:12 / 263 |
| no change | 2:47 / 285 | 3:25 / 309 | 2:02 / 139 | 1:35 / 112 | 1:14 / 88 | 1:15 / 88 |
| type error in a leaf | falls to a seed bootstrap | n/a | 0:30 / 36 | n/a | n/a | n/a |

The last column was taken at load average 10. In it the typechecker-closure and
hub builds re-emit the stdlib package with the new binary in 19 to 21 s (52 to
60 s before the 3 GiB heap), and the hub build's ThinLTO link is 49 s of its
2:12.

Where a leaf build's 82 s went at `9d5fbed4e` (timestamps on the build's own
lines): fingerprints 1.5, builder emit 58, partition 5, cache lookup 1,
ThinLTO link 7, `interface write --stdlib` and stamps 9.4.

### Partitions that change, of about 1,580 (CLI graph)

| Edit | before | after |
|---|---:|---:|
| body of a function in a leaf, a typechecker module, a hub | most | 1 to 2 |
| add a function to a hub | most | 2 |
| add a `data` type to a hub | 435 (88.7 MB) | 1 (0.15 MB) |
| add a type and an `impl` | 436 | 2, and 1 new |
| add a module imported by one leaf | 301 (86.8 MB) | 3, and 1 new |

### Emitter (CLI graph)

| Change | Metric | Before | After |
|---|---|---:|---:|
| constant-cell caches and globals registry keyed by a map | cycles | 335.9 G, 343.8 G | 323.4 G, 318.7 G |
| chunked text audit, TRMC entry walk | instructions | 243.1 G, 242.8 G, 238.4 G | 194.4 G, 195.5 G, 198.9 G |
| alias rows, dict-pass scope (typechecker) | instructions, one marker | 171.5 G | 169.4 G |
| Core lint off | wall / CPU-s | 55.4 / 71.0, 55.1 / 71.1 | 47.5 / 62.5, 47.9 / 62.9 |
| partitioner under mawk, C locale | wall | 9.9 s | 5.0 s |
| stdlib package emit, 1 GiB to 3 GiB initial heap | wall / CPU-s | 67 / 71 | 25 / 25 |
| bootstrap emitter at `-O0`: its compile and the one emit it runs | CPU-s | 164 (`-O2`) | 92 |
| cold build, empty caches | wall / CPU-s | 537 s / 1,087 | 488 s / 1,040 |

The typechecker change was reported by its author as 5% of instructions with
parallel markers; with one marker it is 1.2%. Both are recorded.

### Profile of the emit at `9d5fbed4e` (all threads, 11,875 samples)

typecheck 31.8%, collector marker threads 23.0%, Core passes 8.1%, LLVM text
emission 6.2%, Core lint 5.9%, final text audit 5.7%, Core validation 2.5%,
resolve 2.1%, parse and lex 1.8%, TRMC analysis 1.7%, desugar 1.0%. The front
end is about 38% of all samples and about half of the main thread. The
collector ran 21 times and stopped the world for 9.8 s of a 58 s emit.

## Evidence and validation

- `test/diff_compiler_partition_edits.sh` (new) holds the one-edit property on
  a four-module fixture; five of its six edits fail on the emitter before the
  placement change. `test/diff_compiler_partition_stability.sh` holds the
  partitioner's contract and the cache's.
- IR byte identity was checked for each emitter change on the CLI graph, and for
  the back-end ones on the emitter graph and the stdlib package as well.
- `sh test/typecheck_compiler_source.sh` passes on the branch with the
  typechecker changes.
- Machine-local (not durable): build logs and scripts under
  `/var/tmp/medaka-scratch/claude-0/s/008116583886/scratchpad/bt/`.

## Limits and follow-up

- All figures come from one shared box under varying load; no figure was taken
  on an idle machine, and none on macOS or on CI's runners.
- A one-stage `./medaka` is compiled by the builder's code generator. Its
  behaviour is the tree's; its speed is the builder's. Benchmarks of the
  compiler's own speed still need `FORCE_EMITTER_REBUILD=1`, twice.
- The emit is still whole-program. The measured shares say what remains: the
  front end for unchanged modules (typecheck results kept per module), and
  then the back end, which reads the whole program in every pass. A census of
  the back end's whole-program dependencies found one read of
  `PassConfig.wholeProgram` and many places where a module's code depends on
  code it does not import (inherited defaults, impl symbol tags, where
  specialisation workers are placed and their program-wide budgets, lifted
  local names, sole-impl calls, eta's least arity). Emitting one module from
  summaries of its imports is a redesign of that contract, and its output
  would not be byte-identical to today's.
- A hub edit still relinks for about 50 s: ThinLTO recompiles every importer
  of the changed partition.
- CI's `build` job had a median of 363 s over 16 runs on `main` (emits 31 + 57
  s, links 72 + 148 s). Its first run on this branch, with no partition cache
  yet and every partition changed by the code-generator edits, took 261 s, and
  `seed-health` took 101 s. One run each; a run with the partition cache warm
  has not been seen.
- `interface write --stdlib` runs after every build (9 s) because interface
  files are keyed on the whole compiler's fingerprint.
