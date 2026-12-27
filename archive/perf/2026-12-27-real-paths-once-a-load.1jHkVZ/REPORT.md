# A load asks the host for the real path of each path once

**Status:** CLOSED RECORD.
**Date:** 2026-12-27
**Outcome:** improvement
**Sources:** base `26a70cc49` (main); candidate the pull request this report is filed with
**Related work:** [the part's heads, where the profile was taken](../2026-12-27-part-heads-and-plain-link.KRkAAr/REPORT.md)

## Conclusion

The loader asks for the real path of a root and of a module's file at every import that
reaches them (`support.path.canonicalOrSelf`, about a hundred call sites in the driver).
Each ask is a `realpath`, which reads one link per component of the path. A load of the
compiler's 507 modules asked 59,274 times for 522 distinct paths: 722,000 `readlink`
calls, 12% of the samples of a one-module emission.

A load now keeps what the host answered for the length of its walk
(`support.path.realPathsOnce`, around `driver.loader.walkJudged`). A path with no real
path is asked for again, and nothing is kept past the walk.

| | `readlink` calls | CPU-s, three runs | system time | instructions |
|---|---|---|---|---|
| warm `check compiler/driver/medaka_cli.mdk` (507 modules), base | 526,648 | 2.62, 2.57, 2.76 | 0.79 to 0.91 s | 6.68 G |
| the same, candidate | 34,074 | 2.21, 2.17, 2.04 | 0.42 to 0.46 s | 6.54 G |
| one-module emission (`types.tc_unify`), base | 720,934 | 3.79, 4.41, 4.08 | 1.25 to 1.55 s | 13.49 G |
| the same, candidate | 19,525 | 3.72, 3.50, 4.06 | 0.94 to 1.07 s | 13.41 G |
| warm `check compiler/types/tc_unify.mdk` (69 modules), base | 26,199 | 0.57, 0.53, 0.57 | 0.10 to 0.16 s | 1.610 G |
| the same, candidate | 5,163 | 0.56, 0.61, 0.54 | 0.11 to 0.14 s | 1.596 G |

A load of the whole compiler costs about 0.45 CPU-seconds less (-19% of a warm check of
the CLI), a one-module emission about 0.35 (two loads, the second of a part). A load of
69 modules is within noise. The time is the kernel's, so user instructions barely move:
this is a case where the instruction count is the wrong figure to read alone.

The trees measured sit 10 directories deep, so a module's file has 13 components. A
checkout at `/root/medaka/.claude/worktrees/<name>` has 8, and pays about 60% of the
calls counted here.

## Method and controls

Two worktrees, the base at `26a70cc49` and the candidate, each built with two stages
and each run on its own sources, so both binaries are fresh and use their check store
(a first attempt ran a saved base binary on the candidate's tree: a stale binary does
not read its check store, and its check cost 3.8 G against 1.6 G, which measured the
store and not this change).

[`rp_count.sh.txt`](rp_count.sh.txt) runs a verb once to fill a private check store,
once under `strace -f -c -e trace=readlink`, and three times under `perf stat`.
[`rp_part.sh.txt`](rp_part.sh.txt) is the build's emission by hand: one run fills a
private module store and unit store, a private function is appended to
`compiler/types/tc_unify.mdk`, and the program is emitted three times over fresh copies
of the stores and once under `strace`. [`realpath_args.pl.txt`](realpath_args.pl.txt)
reads a `readlink` trace back into `realpath` calls (each reads the prefixes of its
argument in turn) and counts them by path; it gave the 59,274 calls for 522 paths, of
which 9,957 for the `compiler` root and 6,683 for `stdlib`.

The box was shared, under a load average of 8 to 10.

## Results

After the change a whole-compiler check spends 1.2% of its samples in `realpath`: the
judgement of the loaded modules, which runs after the walk (0.6%), and paths that have
no real path, which are asked for each time (0.3%).

The other system calls of a one-module emission are few: 16,899 `access`, 12,553
`newfstatat`, 8,021 `read`. What is left of its system time is page faults and the
collector's threads.

## Evidence and validation

`compiler/support/path_test.mdk`: inside a load a link pointed elsewhere keeps the real
path first found, and after the load the host's answer is the new one; a path that had
no real path is asked for again; outside a load every ask is the host's; a load inside
a load is part of the outer one. `compiler/driver/loader_test.mdk` passes unchanged
(77 of 77). Both trees print the same text for the two checks, the tree's own path
aside.

## Limits and follow-up

- A process that loads many times (the language server, `medaka mcp`) keeps nothing
  between loads, by design: a stale real path there would be a wrong module identity
  with nothing to show for it.
- The asks outside the walk (the judgement of modules, interface files, the site files
  of an emission) are not covered; together they are the 1.2% above.
