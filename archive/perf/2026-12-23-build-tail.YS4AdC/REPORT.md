# The end of a build: the stdlib's interface files and the package comparison

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement
**Sources:** baseline `a4d3d0cc3` (`test/build_native_medaka.sh` as it stood there); candidate
the change this report is filed with, on the same commit.
**Related work:** [the report on numbering lifted locals](../2026-12-23-lifted-local-names.j4dAss/REPORT.md),
whose make-level figures count the script's "emit + link" line and so leave out the steps
measured here.

## Conclusion

A one-stage `make medaka` did two things after its link, one after the other, and both with
the binary it had just linked: it emitted the stdlib package again to compare it with the one
linked (5 to 6 s), and it wrote the stdlib's interface files (`interface write --stdlib`,
about 8 s). Neither is counted in the "emit + link" figure the script prints, so a build reported as
25 s took 34 s.

The two now run side by side. From the end of the link to `BUILT`, a build after an edit in
the typechecker took 13.5 to 14.6 s and takes 7.7 to 9.7 s; the whole command went from
34.3 s to 28.2 s in the pair run under the same load.

A build that restores its binary from the build cache still wrote the interface files, which
was nearly all of its time. The set a binary writes is now kept in the build cache beside it,
and such a build takes 1.9 to 3.1 s where it took 9.6 s.

What is left of the tail is the write itself. It is the cost of checking the stdlib with a
compiler that has changed, and a profile shows no single waste in it.

## Method and controls

- Box: 12 cores, shared; load average 11 to 16 through the runs. Builds ran through the
  build slots (`/var/tmp/medaka-build-slots/run.sh`) under a memory cap, with
  `MEDAKA_BUILD_UNITS=1 MEDAKA_STORE_CUTOFF=1` and warm unit, module and ThinLTO stores.
- Pairs (`evidence/tailpair.sh.txt`, output in `evidence/pairs.txt`): a string edit in
  `compiler/types/tc_unify.mdk` with a marker no earlier build had, built once with the
  baseline script and once, under another marker, with the candidate. Three pairs. Each line
  of a build's output carries the seconds since the command began
  (`evidence/tsrun.py.txt`), and the tail is read from "link done" to `BUILT`. The first
  "before" ran on stores that the merge of `main` had just emptied (its link took 17 s), and
  the second "after" waited 16 s for a build slot, so whole-command times are compared in the
  third pair only; the tails do not depend on either.
- Restored binary (`evidence/ifcache.sh.txt`, output in `evidence/restore.txt`): a leaf edit,
  the unedited tree, the same edit again, the unedited tree again. The second build restores
  a binary whose set is not yet kept, and writes; the third and fourth restore both. That
  run was at `a45f4d420` with an earlier form of the candidate, which kept a set
  uncompressed; the last build of the second and third pair is the same case with the
  candidate as filed.
- Leaf edit (`evidence/leaf.txt`): one build after an edit in `compiler/tools/mcp.mdk`, at
  `a45f4d420` with the candidate's side-by-side half alone.
- Profile of the write (`evidence/ifprof.sh.txt`, shares in
  `evidence/interface-write-profile.txt`): `perf` with DWARF call graphs over
  `medaka interface write --stdlib` on a copy of the stdlib.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| Edit in `types/tc_unify.mdk`, one-stage build | link done to `BUILT`, s (three pairs) | 14.5, 14.6, 13.5 | 9.7, 8.5, 7.7 | -6 s at the median |
| The same, third pair | whole command, s | 34.3 | 28.2 | -6.1 s (-18%) |
| Build that restores a cached binary | whole command, s | 9.6 | 3.1, 3.2, 2.4, 1.9 | -7 s |

In the tail before, the package emit took 5.3 to 6.1 s and the write 7.7 to 8.9 s. After, the
two overlap and the write ends 1.6 to 2.6 s after the package comparison.

The write alone took 8.0 s of processor time under the profiler. By inclusive share:
checking the stdlib 40%, rendering the tree sections 25% and the interface sections 12%,
with allocation and collection at 32% across all of it.

An edit outside the package's sources (a leaf of `compiler/tools/`) keeps the package, so the
write has nothing to run beside and its build is unchanged: 28.9 s, of which the write is 7.8 s.

## Evidence and validation

- The restored set is the written set: after a restore, `interface write --stdlib` with the
  same binary rewrote all 279 files to the same bytes, and a write under another directory
  (`MEDAKA_ROOT`) gave the same bytes again, so a set names no path.
- `test/diff_compiler_preflight_base.sh` checks the cache functions: a key per binary and per
  sources, none without sources, a restore that returns the kept bytes and touches no source,
  a damaged entry refused and dropped, and the sets kept. Each of two mutations (a key that
  ignores the binary, a restore that skips the digest) turned it red.
- With the candidate script, in every build above the package emitted by the new binary was
  "the same object as the one linked", so emitting it with `MEDAKA_NO_INTERFACE=1` gives the
  package the build links.
- `medaka check` of a stdlib module after a restore: ok.
- Not run: a build whose package differs from the one linked (the second link, where the
  write that was begun is discarded); macOS.

## Limits and follow-up

- The write is still due after every edit to the compiler, because an interface file names the
  whole compiler's source digest. An edit outside the import closure of the writer
  (`compiler/tools/interface_cmd.mdk`: some 200 of the compiler's 500 modules) cannot change a
  file, so a digest of that closure in place of the whole would let such a build skip the
  write: 7.8 s of a 28.9 s leaf build. It needs a second identity baked into the binary.
- The script's "emit + link" figure still ends before these steps.
