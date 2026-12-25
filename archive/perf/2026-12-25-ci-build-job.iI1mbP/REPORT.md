# CI's path to `./medaka`: fixed costs ahead of the two emits

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement. The toolchain step of the build job goes from 23 s to 1 s and
that of the seed check from 10 s to 1 s; the seed is compiled while libgc is built; and
the seed check runs in the build job, 4 s ahead of its first compile where 26 s lay
between two jobs. With warm codegen caches the build job alone ran 87 s against 117 s.
**Sources:** base `70126a7b5` (`main`); candidate is that commit plus this branch's commits.
**Related work:** the PR that carries this report;
[CI's codegen caches one merge away](../2026-12-25-ci-codegen-cache.vtgl4w6k/REPORT.md);
`.claude/dossier/ci.md` § "Codegen caches in the single build job".

## Conclusion

Every job of a run waits for `./medaka`, which two jobs made one after the other:
seed-health (the seed builds this commit's emitter) and build (that emitter compiles the
CLI). They took 95 s and 117 s with warm codegen caches. Four costs in them were not
compilation:

1. **Reading the package indexes**, 6 to 9 s in each job that installs packages. Seven
   jobs now start that read in the background as their first step, and the checkout that
   follows takes as long. The setup action waited 0 s for it in every job of both probes.
2. **Installing `libgc-dev`** in seed-health and build, 7 s, for a library neither links.
   Both link the vendored libgc. They now ask for no system libgc, and with it install
   nothing: the runner image holds clang, lld and llvm 21.
3. **Building libgc before compiling the seed**, 10 s then 12 s. The seed's IR needs no
   header of libgc, so `test/bootstrap_from_seed.sh` compiles it in the background while
   libgc is built.
4. **Two jobs.** Between the last line of the seed's bootstrap and the build's first
   compile were the end of one job (an artifact upload), a runner pickup, a checkout and
   a download: 4 s, 7 s and 15 s in probe 2. The seed check is now the build job's first
   compile, on the fresh runner, before any cache is restored or artifact taken; the
   required context `seed-health` is a job that reads its result (5 s, off the path).
   In probe 3 the bootstrap's last line is at 65 s of the job and stage B at 69 s.

The two emits that remain are 28 to 36 s and 44 to 58 s of one thread each, and no
setting of the emitter's binary or its collector shortens them by more than it costs
(below).

## Method and controls

CI numbers are from runs of `ci.yml` on GitHub's `ubuntu-latest` runners (four cores).
Step times are read from the job logs' timestamps; [probes.txt](probes.txt) holds the
step-marking lines of each job, with seconds since the job's first line. The two "after"
runs are `workflow_dispatch` runs of this branch, cancelled once the build job ended:
probe 1 with empty codegen caches (the cache's toolchain identity changes here), probe 2
restoring what probe 1 saved. Probe 3 is the same of the commit that moves the seed check
into the build job, on a branch of its own and so with empty caches again.

Runners differ: the same emit took 28 s in probe 1 and 35 s in probe 2, and libgc built
in 6 s and 15 s. Whole-job times are therefore compared only alongside their steps.

Local numbers are from the dev box (12 cores, shared, load 4 to 10 during the runs), each
command held to four CPUs with `taskset -c 0-3`, one run per arm unless a range is given.
The unoptimised arms are what CI runs: `test/bootstrap_from_seed.sh` compiles the seed
with no `-O` flag, and seed-health passes `EMITTER_OPT=-O0`.

## Results

### CI, before and after

| | before | probe 1 | probe 2 |
|---|---:|---:|---:|
| seed-health, whole job | 95 s | 61 s | 78 s |
| its toolchain step | 10 s | 1 s | 1 s |
| libgc, then the seed's compile and link | 10 s + 12 s | 6 s + 3 s | 15 s + 3 s |
| first emit (the emitter's graph) | 36 s | 28 s | 35 s |
| clang of the new emitter | 11 s | 9 s | 12 s |
| build, whole job | 117 s (warm) | 121 s (empty caches) | 87 s (warm) |
| its toolchain step | 23 s | 1 s | 1 s |
| job start to stage B | 41 s | 14 s | 15 s |
| second emit (the CLI) | 50 s | 44 s | 55 s |
| code generation | 7 s | 51 s | 6 s |

Probe 3 (run 51847649727), one job: the toolchain step ends at 11 s, libgc and the seed
are done at 25 s, the first emit at 55 s, the new emitter at 65 s, stage B starts at 69 s;
its emit took 58 s and code generation with empty caches 79 s, on the slowest runner of
the three. `seed-health` then read `build: success; its seed step: pass` in 5 s.

The jobs that take the package bundle waited 0 s for the index read in the pull
request's first run (51847113807; the two gate rows read). Their setup steps took 15 to
32 s over the eight gate rows against 19 to 42 s in run 51836446336, and 12 to 18 s over
the five in-language shards against 16 to 36 s; what is left of the spread is the
runner's speed and the libc upgrade that valgrind's debug package brings.

"Before" is seed-health of run 51836446336 and the build job of run 51832821850. The
before and probe-2 build jobs both restored a full cache; the before one was one merge
from the saved commit (864 of 872 partitions), probe 2 at the saved commit (873 of 873).

### What does not pay

**An optimised emitter binary.** The seed (78 MB of IR) compiled three ways, then the
first emit run by each:

| seed emitter | compile | first emit, wall | user CPU |
|---|---:|---:|---:|
| one clang, no `-O` (today) | 10.8 s | 36.1 s | 43.3 s |
| split by module, `-O1`, 4 jobs | 2.9 + 18.8 + 0.4 s | 27.8 s | 34.7 s |
| split by module, `-O2`, 4 jobs | 2.9 + 23.8 + 0.4 s | 29.4 s | 35.5 s |

All three print the same IR. The split arms also compile the runtime's C to objects
first, 2.9 s. The optimised compile takes 14 to 19 s longer and the one emit the binary
runs is 7 to 8 s shorter. The emit is the collector and allocation as much as compiled
code, and libgc is built optimised in every arm.

**A larger initial heap.** The first emit by the unoptimised seed emitter, at
`GC_INITIAL_HEAP_SIZE` of 1, 3 and 6 GiB: 36.1, 35.4 and 33.9 s wall; 43.3, 37.6 and
33.5 s user. At 1 GiB there are 20 collections taking 4.0 s between them
(`GC_PRINT_STATS`), so a heap that never collects could give back no more than that;
peak memory goes from 2.4 to 7.2 GB.

**The emitter's self-checks.** CI's second emit lints the Core after every pass and
audits the text it prints. The CLI emitted by the unoptimised emitter under four
settings, same IR from each:

| Core lint | emit audit | wall |
|---|---|---:|
| every pass | on (CI today) | 65.7 s |
| last pass only | on | 59.4 s |
| every pass | off | 57.7 s |
| off | off | 50.7 s |

The checks are 15 s of 66 here. They are kept: this emit is the one place the tree's own
emitter checks its passes one by one over the whole compiler. Running them in a second
process beside an unchecked emit, on the cores that emit leaves idle, would take them
off the path without dropping them; not done here.

The seed emitter's own checks on the first emit cost 33.2 s against 31.8 s with both
off, inside the noise of one run.

**No one phase of the emit.** The second emit's main thread by its outermost callee
(`perf record --call-graph fp`, 12,513 samples): the Core passes 23.1%, type checking
20.6%, no compiled frame (collector and runtime) 15.3%, text emission 11.6%, the emit
audit 9.7%, the loader 2.6%, resolve 1.8%.

## Limits

- Three probes, on runners whose speed differed by a quarter. The step times that moved
  (toolchain steps, the seed's compile against libgc) moved in each.
- No run here has both the seed check in the build job and warm codegen caches. From
  the steps: 69 s to stage B, an emit of 44 to 58 s, 6 s of code generation and 10 s of
  uploads, against 95 s, a pickup and 117 s before.
- The codegen caches start empty once after this change, because the toolchain identity
  no longer hashes the distribution's `libgc.a`: one scheduled or dispatched run on
  `main` fills them again.

## Left

- The build writes the stdlib interface files after the link, 4 s, and no later step of
  that job reads them; each consumer derives its own.
- A consumer's install is followed by needrestart, which restarts services after the
  libc upgrade, and by the first run of clang on that runner; 4 to 5 s pass there and the
  logs do not say which of the two takes them.
