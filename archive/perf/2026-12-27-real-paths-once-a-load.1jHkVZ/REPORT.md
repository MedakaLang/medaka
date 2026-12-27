# A load asks the host for the real path of each path once

**Status:** CLOSED RECORD.
**Date:** 2026-12-27
**Outcome:** improvement
**Sources:** base `77b67f4b2` (the head `f0fe2bc51` merged into main); candidate the pull request this report is filed with, on `f0fe2bc51`
**Related work:** [the part's heads, where the profile was taken](../2026-12-27-part-heads-and-plain-link.KRkAAr/REPORT.md)

## Conclusion

The loader asks for the real path of a root and of a module's file at every import that
reaches them (`support.path.canonicalOrSelf`). Each ask is a `realpath`, which reads one
link per component of the path. A load of the compiler's 507 modules asked 59,274 times
for 522 distinct paths: 722,000 `readlink` calls, 12% of the samples of a one-module
emission.

A load now asks through a value of its own that keeps what the host answered
(`support.path.RealPaths`). The package graph of the load makes it and its contexts
carry it, as does the loader's scope, so the five functions that made 97% of the asks
read it from a record they already took. A path with no real path is asked for again.
A later load makes its own value.

| | `readlink` calls | CPU-s, three runs | system time | instructions |
|---|---|---|---|---|
| warm `check compiler/driver/medaka_cli.mdk` (507 modules), base | 526,662 | 2.72, 2.92, 3.05 | 0.88 to 1.01 s | 6.63 G |
| the same, candidate | 35,552 | 2.04, 1.96, 2.14 | 0.38 to 0.43 s | 6.54 G |
| one-module emission (`types.tc_unify`), base | 721,812 | 3.36, 3.21, 3.21 | 1.24 to 1.30 s | 10.51 G |
| the same, candidate | 20,537 | 2.79, 2.78, 2.61 | 0.71 to 0.79 s | 10.40 G |

A warm check of the whole CLI costs 29% less CPU time (2.90 to 2.05 s in the mean), a
one-module emission 16% less (3.26 to 2.73 s; it loads twice, the second time a part).
A warm check of 69 modules (`compiler/types/tc_unify.mdk`) is within noise: 26,199
calls to 5,350, 0.5 CPU-s either way.

The time is the kernel's, so user instructions barely move: here the instruction count
is the wrong figure to read alone.

The trees measured sit 10 directories deep, so a module's file has 13 components. A
checkout at `/root/medaka/.claude/worktrees/<name>` has 8, and pays about 60% of the
calls counted here.

## Method and controls

Two worktrees, each built with two stages and each run on its own sources, so both
binaries are fresh and read their check store. A first attempt ran a saved base binary
on the candidate's tree: a stale binary does not read its check store, and its check
cost 3.8 G against 1.6 G, which measured the store and not this change.

[`rp_count.sh.txt`](rp_count.sh.txt) runs a verb once to fill a private check store,
once under `strace -f -c -e trace=readlink`, and three times under `perf stat`.
[`rp_part.sh.txt`](rp_part.sh.txt) is the build's emission by hand: one run fills a
private module store and unit store, a private function is appended to
`compiler/types/tc_unify.mdk`, and the program is emitted three times over fresh copies
of the stores and once under `strace`. [`realpath_args.pl.txt`](realpath_args.pl.txt)
reads a `readlink` trace back into `realpath` calls (each reads the prefixes of its
argument in turn) and counts them by path; it gave the 59,274 calls for 522 paths, of
which 9,957 for the `compiler` root and 6,683 for `stdlib`.

Which functions asked was read from a probe on the runtime's `realpath` function with
call stacks, one ask in seven sampled, on the base: the per-import step of the module
visit 58%, `package_graph.reachedUnder` and `boundaryBelow` 30%, `mintImported` 8%,
the judgement of loaded modules 2.5%.

The box was shared, under a load average of 8 to 10.

## Results

A first form kept the answers in a module-level cell that the walk set and cleared.
It measured the same (34,074 calls for the check) and was refused by the architecture
gate, rightly: a cell that holds one load's state belongs to the load
(`compiler/ARCHITECTURE.md`, A3). The form that landed adds no cell.

What still asks each time is the code outside the walk (the judgement of modules,
interface files, the site files of an emission) and paths that have no real path. The
other system calls of a one-module emission are few: 16,899 `access`, 12,553
`newfstatat`, 8,021 `read`. What is left of its system time is page faults and the
collector's threads.

## Evidence and validation

`compiler/support/path_test.mdk`: a load's value keeps the real path it first found
when the link is pointed elsewhere, and another load's value gives the new one; a path
that had no real path is asked for again; `canonicalOrSelf` asks the host each time.
`compiler/driver/loader_test.mdk`: a second load in one process reads the module a
link names after it was pointed elsewhere (78 of 78 pass, 77 of them unchanged).
`compiler/driver/package_graph_test.mdk` passes unchanged (51 of 51).

## Limits and follow-up

- Code that keeps a package graph after its load and resolves an import with it later
  reads that load's answers, as it already reads that load's roots.
- The asks outside the walk are not covered; they are about 7% of what there was.
