# CI's codegen caches one merge away: what a partition is keyed by

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement. One compiler merge away from a saved cache, the code generation
of CI's single build job (partition, compile, ThinLTO link) goes from 44 s to 7 s.
**Sources:** base `1594c6442` and `1c06ecb11` (two commits of `main`, PR #5995 the one
compiler change between them); candidates are those two commits plus this branch's three
commits. The churn census uses seven consecutive commits of `main`, `9a7ae42b3` to
`044e041d8`.
**Related work:** the PR that carries this report; `.claude/dossier/ci.md` § "Codegen
caches in the single build job".

## Conclusion

CI's build job restores two caches: partition objects keyed by a partition's text, and
lld's ThinLTO cache keyed by a partition's bitcode and the bitcode of every partition it
imports from. Both served a run fully only when the compiler's sources were exactly those
of the run that saved them. One merge away the partition cache still served nine
partitions in ten, and the link ran as long as a cold one. Three causes, each measured:

1. **A link imports global variables whatever the function-import limit.** The emitter
   defines `@mdk_disc_none` in the `program` scope and 558 of the CLI's 872 partitions
   read it, so each is keyed by the `program` partition, which holds the tables that name
   every static cell and every site and changes with nearly every merge. Another 700
   import edges came from modules' mutable globals. The link also imports `alwaysinline`
   functions: the dictionary-slot helpers, defined in `program`, into 39 partitions.
2. **The inliner numbered its inlinings over the whole program.** The number is in every
   binder an inlining leaves, and a static-argument copy is named by a digest that
   includes those binders. A function that gained one inlined call renamed the copies of
   every module after it: 19 to 122 partitions changed text per merge where 6 to 48 had
   reason to.
3. **Every partition carried the whole list of runtime declarations**, so a runtime
   function added by a merge changed the text of all of them. Four merges of 12-23 and
   12-24 did that. clang drops an unused prototype before it writes bitcode, so this cost
   the partition cache and not the link cache.

The fixes are in the partitioner (`test/lib/pcg_partition.sh`: a global is defined behind
an alias, the always-inline functions of `program` have a partition of their own, a
partition carries the declarations it refers to) and in the inliner (an inlining is
numbered within the function it is made in). The compiler's own run time is unchanged.

What this does not change: the cache is saved by the daily run only, so a run's distance
from the saved commit grows through the day, and the repository's cache storage is at its
10 GB cap.

## Method and controls

**CI probes.** `workflow_dispatch` runs of `ci.yml` on a branch, cancelled once the
`build medaka once` job finished. A dispatch run saves the codegen cache in the branch's
scope, so a second probe on another commit restores what the first saved, as a pull
request restores `main`'s. Each pair is: the later commit (`1594c6442`) first, then the
earlier (`1c06ecb11`); the direction does not matter to a content-keyed cache. The job
prints `codegen: partition Ns; compile Ns (k of N partitions from the partition cache);
ThinLTO link Ns.` Runner: `ubuntu-latest`, clang and lld 21.

**Imports.** The CLI's IR at `1594c6442` (emitted once), partitioned by each partitioner,
each partition compiled `clang -x ir -O2 -flto=thin -c`, then
`clang -flto=thin -fuse-ld=ld.lld -nostdlib -Wl,--thinlto-index-only
-Wl,--thinlto-emit-imports-files -Wl,-mllvm,-import-instr-limit=0`: one `.imports` file a
partition, listing the partitions it imports from. clang and lld 21.1.8.

**Text churn.** One emitter (main's, then this branch's) emits the whole CLI program of
each of seven consecutive commits of `main`; each IR is partitioned and a partition counts
as changed when a partition of that name with the same bytes is not in the commit before.

**Run time.** Two trees at one source (`be3edd7d8`), one with the old partitioner and one
with the new, each built `MEDAKA_BUILD_UNITS=0 make medaka` (the whole-program link CI and
a release use). `perf stat -e instructions:u ./medaka check compiler/driver/medaka_cli.mdk`
with `MEDAKA_NO_CHECK_STORE=1 GC_MARKERS=1`, three runs each, interleaved. With the
collector's default threads the count moves by 0.5% between runs of one binary.

## Results

CI's build job, one compiler merge from the saved cache:

| Partitioner and emitter | Partition hits | Compile | ThinLTO link | Build job |
|---|---:|---:|---:|---:|
| declarations only (probe `mid`) | 789 of 871 | 5 s | 35 s | 155 s |
| alias of a private global (probe `alias-mid`) | 787 of 871 | 5 s | 34 s | 136 s |
| alias of a hidden global, helpers apart (probe `alias2-mid`) | 788 of 872 | 4 s | 11 s | 102 s |
| the same, and the inliner numbering (probe `full-mid`) | 864 of 872 | 1 s | 3 s | 117 s |

The build job's own time moves by more than ten seconds between runs of one input (102 s
and 117 s above for 18 s and 7 s of code generation), so the code generation line is the
measure. For scale: a run at exactly the saved commit hits 872 of 872 with a 1 s compile and a 1 s
link (114 s job), and a cold one compiles 18 s and links 36 s (165 s job). Pull request
runs sampled the same day, restoring `main`'s daily cache: 774 of 872 hits with a 31 s
link, 669 with 56 s, 445 with 45 s.

What the link imports, CLI IR at `1594c6442`:

| Partitioner | Partitions that import | Import edges | From |
|---|---:|---:|---|
| before | 561 | 1258 | `program` 558, modules 700 |
| alias of a private global | 558 | 558 | `program` |
| alias of a hidden global | 39 | 39 | `program` |
| and the helpers apart | 39 | 39 | the helpers' partition |

Partitions whose text differs from the commit before, of 855 to 860:

| Emitter | b57b00c54 | cd4f6bde7 | dfc389c63 | dc798971e | 3267da994 | 044e041d8 |
|---|---:|---:|---:|---:|---:|---:|
| main's | 72 | 19 | 118 | 118 | 122 | 83 |
| numbering within the owner | 6 | 7 | 8 | 48 | 38 | 9 |

The declaration list: across the merge that added two runtime functions (PR #5950), 0 of
860 partitions kept their text before and 688 would have with the fix (simulated on the
seven commits' IR).

The compiler's run time, whole-compiler check, user-mode instructions:

| Binary | Run 1 | Run 2 | Run 3 |
|---|---:|---:|---:|
| old partitioner | 55,128,224,468 | 55,126,737,701 | 55,123,138,152 |
| new partitioner | 55,121,641,525 | 55,122,322,507 | 55,120,455,159 |

The binary is 29,121,408 bytes before and 29,122,736 after. The partition step itself
takes 4 s in CI either way.

## Evidence and validation

- `test/diff_compiler_partition_edits.sh` asks lld what the fixture project's link
  imports and fails on an import from any partition but the helpers'. Under the old
  partitioner it reports `m44b762c868162880 <- m51a473641cc3643a` and four more edges;
  with the alias of a private global, four partitions importing from `program`.
- `test/diff_compiler_partition_stability.sh` pins the alias form, the helpers'
  partition and the declaration rule as text, and fails three cases under the old
  partitioner.
- The first alias form did nothing, and the probe `alias-mid` is the record of it: clang's
  GlobalOpt folds an alias of a private global back into one global of the alias's name,
  so the bitcode was what it had been. The aliasee is hidden for that reason.
- `compiler/ir/core_opt_inline_test.mdk` has a test that a function's inlined binders keep
  their names when an earlier function gains an inlining; twelve expectations there and
  one in `core_opt_wrapper_test.mdk` were renamed, each checked to differ from what it
  replaced by a one-to-one renaming of binders and nothing else.
- All 872 partitions of the CLI's IR assemble (`llvm-as`) under the new partitioner, and
  CI's build job built and linked the compiler from them on both probe commits.
- An adversarial review of the branch (a Sonnet agent, its report read and its one
  reproducer re-run) found no wrong output. It found that the second pass read the first
  pass's last scope before its own first marker, so a function defined in the preamble
  would have sent the preamble lines after it to one partition; the emitter's preamble
  defines no function. Fixed, with a case in the stability gate that fails without the
  fix; the CLI's 873 partitions are byte-identical before and after it. The review ran
  both gates under mawk, gawk and busybox awk with identical partitions, and linked
  partitioned programs against the runtime with `--gc-sections`.
- [probes.txt](probes.txt) holds the probe runs' ids and printed lines; [churn.txt](churn.txt)
  the per-commit counts of both arms.

## Limits and follow-up

- The probes cross one merge. A day of merges is further, and the text churn table says
  how much further: the partitions a merge really changes still miss, and the largest
  (the parser and the LLVM emitter, 3% of the IR each) are most of the compile pole when
  they do.
- The cache is saved once a day, by the scheduled run. Saving from the merge queue's runs
  would keep every run one merge from a saved cache; who may write a cache that later
  runs restore is a trust decision and is not taken here.
- The units link outside CI defines `@mdk_disc_none` once a unit and was not measured
  here; its globals are still imported across units.
- macOS keeps a global under its own name (`PCG_GLOBAL_ALIAS`, off on Darwin): an alias
  through Apple's linker could not be tried here and no required check runs there. Its
  links import as before; the helpers' partition and the declaration rule apply there too.
- Not measured: the fixed-count partition mode (`MEDAKA_CODEGEN_PARTS`).
