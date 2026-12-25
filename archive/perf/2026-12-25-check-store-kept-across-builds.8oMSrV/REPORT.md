# The check store is kept across builds that leave the check's sources alone

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement
**Sources:** baseline `1c06ecb11` (main); candidate that commit plus this change
**Related work:** PR #5989 (the check store, [report](../2026-12-25-check-store.AP4sjE/REPORT.md)); PR #5953 (the symbol index's maker, whose digest this generalises)

## Conclusion

A module in the check store was keyed by the fingerprint of all 617 source files of
the compiler and the library, so every `make medaka` emptied the store: the first
`medaka check` of the compiler after a build checked and wrote all 435 modules
(17–21 s) where a served check takes 5–6 s.

The store now names the compiler by a digest of the sources a check is made by: the
import closure of the check route (175 files), the text of the two modules that hand
it its arguments, and every source of the code generator (`compiler/ir/`,
`compiler/backend/`), 266 files in all. A build that changes none of them reads what
the build before it wrote. After a rebuild that edited `compiler/tools/add_cmd.mdk`
the first whole-compiler check took 6.0 s and checked 2 modules, with the output of a
check that has no store.

Of 363 builds recorded on this box that name the units they changed, 180 (50%)
changed no file of the digest. Those builds no longer cost their tree a fill.

A fill is also cheaper by itself: the staged write no longer starts `mktemp` once per
module, which takes 1.4 CPU-s (5.9%) off a whole-compiler fill. Wall time of a fill
did not move outside the noise of a loaded box.

## What changed

- `compiler/driver/source_closure.mdk` holds the digest (`MadeBy`, `closureDigest`,
  `makerOf`, `noteMakers`), taken out of `compiler/tools/index_maker.mdk`, which is
  now its user. A digest is of import closures of root modules, the text of named
  leaf modules, and every source under named directories. A compiler takes it from
  the sources on disk only while they hash to its baked fingerprint, and records it
  under `.medaka/`; one read of the sources records every store's maker.
- The check store's compiler name is `check <digest>` (`module_store.checkMadeBy`),
  in place of the fingerprint, in every project module's key.
- A stdlib module is still served from the file beside its source, found by a key
  that holds the fingerprint. The identity an importer records of it is now a digest
  of the key it has with the store's maker in place of the fingerprint, chained
  through its imports (`interface_files.libraryIdentitiesOf`). The first version of
  this change replaced the compiler in the module's own key only, and the store was
  still dropped by every build: the key's import digests held the fingerprint.
- `prelude_write.writeAllAtomically` makes its staging directory with `makeDir` under
  a name of the process, which fails on a name that is there, and starts no process.

## Method and controls

Box shared with other sessions, load 9–20 throughout; arms alternate. Binaries are
one-stage builds of each tree. Workload: `medaka check compiler/driver/medaka_cli.mdk`
(435 modules written to an empty store), with `MEDAKA_CHECK_STORE` naming a store of
the measurement's own.

- Kept across a build: fill a store, append an unused function to
  `compiler/tools/add_cmd.mdk`, `make medaka`, check again with
  `MEDAKA_STAGE_COUNTS=1`, compare the output with a check under
  `MEDAKA_NO_CHECK_STORE=1` ([script](evidence/kept-after-rebuild.sh.txt),
  [output](evidence/kept-after-rebuild.txt)).
- Control, an edit inside the digest: the same with `compiler/support/path.mdk`, then
  the sources restored and built again ([script](evidence/closure-edit.sh.txt),
  [output](evidence/closure-edit.txt); run before the code generator was added to the
  digest, which does not change what it shows).
- How many builds keep the store: `/var/tmp/medaka-scratch/medaka-build-notes`
  (machine-local) records for each build of a tree the units changed since its last
  emission; [the script](evidence/closure_builds.py.txt) counts those that name no
  module of the digest ([output](evidence/builds-that-keep-the-store.txt)).
- Fill cost: `perf stat` of the fill, children included, six alternating pairs for
  CPU time, four for cycles and page faults, two for instructions; `strace -f -c -w`
  once per arm ([figures](evidence/fill-cpu.txt)). Wall and peak memory of fill, warm
  and plain checks, three alternating rounds
  ([script](evidence/fill-warm-plain.sh.txt), [output](evidence/fill-warm-plain.txt)).

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| first whole-compiler check after a rebuild that edits a file outside the digest | modules checked | 435 | 2 | |
| same | wall | 17.0–21.5 s | 6.0 s | −11 to −15 s |
| same | peak memory | 2.63 GB | 1.42 GB | −46% |
| first check after a rebuild that edits a file inside the digest | modules checked | 435 | 435 | none |
| recorded builds that keep the store, of 363 | builds | 0 | 180 | 50% |
| fill, whole compiler | CPU time, mean of 6 | 24.12 s | 22.69 s | −5.9% |
| fill | cycles, mean of 4 | 75.66e9 | 72.41e9 | −4.3% |
| fill | page faults | 685,300 | 653,200 | −4.7% |
| fill | kernel instructions | 5.207e9 | 4.744e9 | −8.9% |
| fill | user instructions | 67.058e9 | 67.008e9 | −0.1% |
| fill | processes started | 434 | 1 | |
| fill | wall, 3 rounds | 17.0, 21.5, 20.4 s | 17.8, 20.6, 19.9 s | within noise |
| warm | wall, 3 rounds | 5.5, 5.9, 6.2 s | 5.8, 6.7, 6.3 s | within noise |
| plain (no store) | wall, 3 rounds | 13.7, 15.9, 17.0 s | 14.4, 15.6, 17.0 s | within noise |

The candidate's fill took less CPU time than the baseline's beside it in five of the
six pairs and the same in one. Without the code generator in the digest 207 of the
363 builds (57%) would keep the store; the 27 builds between are the price of the
review finding below.

## Evidence and validation

- A control edit inside the digest changes the recorded digest, and the next check
  fills (435 modules); with the sources restored the first build's entries are served
  again (1 module checked, output equal to the plain check's).
- `compiler/driver/source_closure_test.mdk`: a leaf is in the digest by its text
  alone, a tree by every file under it; the makers of several stores are recorded in
  one pass and only by a compiler whose sources are on disk; the check's closure holds
  every file the loader reads for its three roots; an edit to the code generator names
  another compiler and an edit to the linter the same one.
- `compiler/driver/interface_files_test.mdk`: a library's identity is the same under
  another fingerprint, and moves with the maker, the prelude, its own source and an
  import's.
- `compiler/driver/module_store_test.mdk`: a stored module's key spells the compiler
  as `check <digest of the sources on disk>`.
- `compiler/driver/prelude_write_test.mdk`: a write leaves no staging directory, passes
  over one another writer of its process id left, and fails with its target unchanged
  when every name is taken.
- An adversarial review (a second model, in a worktree of its own) was asked for a
  check served from a store that differs from a check without one. It found one: the
  first version of the digest left out the code generator, so a store filled by a
  compiler whose checker was miscompiled was served by the compiler built after the
  fix. It showed this with an injected fault in `backend/llvm_emit.mdk` and a
  two-stage build. The code generator's sources are in the digest for that reason.
  What it tried that held: a new stdlib module outside the closure, a project module
  named as a stdlib one, `--allow-internal` given at the fill and not after, replayed
  and recomputed warnings, the record's parse, and the import reader against every
  import head in the tree.

## Limits and follow-up

- Under a one-stage build, the default outside CI, a compiler's machine code is the
  builder's code generator's, which no source of the tree names; neither the
  fingerprint nor this digest says which builder that was. Nor does either cover
  `runtime/` or `clang`. This change leaves that as it was.
- The digest holds the tree's code generator whether or not it compiled the binary. A
  binary that knew which code generator compiled it could name that instead, and a
  one-stage tree would keep its store across backend edits as well: 27 of the 363
  recorded builds.
- The symbol index's maker (`tools/index_maker.mdk`) names no code generator, as
  before.
- `build`, `make`, the gates and CI do not read the check store.
- A fill still costs about 4 CPU-s more than a plain check, in encoding and digests.
