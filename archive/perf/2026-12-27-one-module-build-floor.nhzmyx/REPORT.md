# Where a one-module build's seconds go, and what was measured and left

**Status:** CLOSED RECORD.
**Date:** 2026-12-27
**Outcome:** nothing changed in the tree; four options measured and left, one false comment found
**Sources:** `f0fe2bc51` with the loader change of PR #6124, and `fad827b99` for the part rounds
**Related work:** [the build's start](../2026-12-27-build-start-one-process.hUKyBo/REPORT.md), [a part reads heads](../2026-12-27-part-heads-and-plain-link.KRkAAr/REPORT.md)

## Conclusion

A `make medaka` after an edit to one module of the type checker takes 17 s on this
box. Three programs take 14 of them, and none of the three has one large cost left
in it:

| step | wall | what it is |
|---|---|---|
| start | 1.7 s | fingerprints; 0.5 s since PR #6125 |
| emission | 4.1 s | the builder lowers the changed unit |
| the unit's bitcode | 0.8 s | `clang -c -flto=thin` |
| link | 3.5 to 4.2 s | ThinLTO |
| stdlib package | 5.1 to 6.1 s | the new binary emits it, to see that the code generator is the one that built it |
| stores, interface files | 1.0 s | 0.6 s since PR #6125 |

By CPU the order is another: the package emission is 56% of the build, the builder's
emission 14%, the linker and its one backend thread 14%, `clang` 4%.

Four things were measured and left as they are.

1. **The package emission is not skipped, deferred or narrowed.** It is the
   one-stage build's check that the tree's compiler prints the stdlib as its
   builder did. Its trigger could be the package builder's own closure, which is
   207 of the emitter's 241 compiler modules: too few edits fall in the other 34
   to matter. Returning before it ends would leave a `./medaka` whose package may
   not be its own. Rust's `--keep-stage-std` is that trade as an opt-in, with a
   warning in its guide that a kept library can fail in ways that are hard to
   trace.
2. **The collector's headroom stays off for it.** Under the build's 1 GiB heap,
   headroom saves 0.8 CPU-s of 7.1 and takes up to 300 MB more.
3. **The cap of six changed modules on a part stays, for now.** What decides
   whether a part beats a whole emission is how much of the program the changed
   modules see, not how many they are (table below). A rule on that share would
   save 10% to 35% of about twenty emissions a day, which does not pay for a pull
   request of its own. It is the next thing to change when `partPlanOf` is next
   touched.
4. **The whole emission's floor has no single cost.** With one module changed and
   every other read as heads it is 25.8 G instructions; the largest items are the
   type driver over the graph (12.6%), the lowering (9.7%), name resolution
   (9.2%), the stored interfaces (6.9%) and the unit keys (6.2%).

One false statement turned up: a comment in `test/build_native_medaka.sh` says the
tree's passes are linted over the stdlib package in every one-stage build. The
package emission has never run the Core lint (`defaultPassConfig`). The lint runs
where the tree's own compiler emits the CLI: in a two-stage build, which CI takes
and which a one-stage build becomes when the stdlib's IR changes. The comment is to
be corrected with the next change to that script.

## Method and controls

The build timed is of a worktree 10 directories deep, after a private function was
appended to `compiler/types/tc_unify.mdk`; each line of the build's output was
stamped as it came, and the same build was traced with `sh -x`. Shares by process
are from `perf record` over the whole build (cpu-clock, 500 Hz). The linker's own
account is its `--time-trace`, asked for through a wrapper as `CC`
([`cc-trace.sh.txt`](cc-trace.sh.txt)): the wrapper's path enters the object keys, so
the first build under it compiled all 507 units and the second was the one read.

The package emission was run by hand as the build runs it
([`pk_run.sh.txt`](pk_run.sh.txt)), three times a setting, and profiled with call
stacks (`perf record --call-graph dwarf,65528`, 400 Hz).
[`stack_phase.pl.txt`](stack_phase.pl.txt) counts samples by the function called from
`buildPackageAt`, and [`stack_in.pl.txt`](stack_in.pl.txt) by leaf under a frame.

The part rounds ([`pl_round.sh.txt`](pl_round.sh.txt) over
[`pa_emit.sh.txt`](pa_emit.sh.txt)) append a private function to each of a set of
modules and emit the program twice over copies of one populated module store and
unit store: whole (`MEDAKA_UNIT_PART=0`) and as a part, with the two caps read from
the environment in a build made for the experiment. Every round left the same entry
IR (1,887,728 bytes) and the same manifest (507 lines) in both arms.

The box was shared, at a load average of 4 to 16.

## Results

### The package emission

| heap at start | headroom | instructions | CPU-s, three runs | peak RSS |
|---|---|---|---|---|
| 1 GiB (the build's) | off (the build's) | 17.26 G | 7.04, 7.18, 7.36 | 1,375 MB |
| 1 GiB | 3 | 16.3 G | 6.29, 6.28, 6.33 | 1,377 to 1,687 MB |
| 2 GiB | off | 16.69 G | 7.38, 6.73, 7.52 | 2,380 MB |
| libgc's own | off | 21.79 G | 9.80, 10.08, 8.19 | 690 MB |
| libgc's own | 3 | 17.63 G | 6.16, 6.75, 6.90 | 935 MB |

Under the build's setting it collects 6 times. Of its samples, 25.8% are under
`emitPackage`, 22.7% under `elaborateModulesWithReport`, 17.4% under
`lowerProgramEmitChecked`, about 17% in the collector's marker threads and 11% in
stacks too deep to attribute. The emitter's audit of its own text
(`backend.llvm_text_coverage`) is 14.7%. Ordered-map operations are 19.5%, from
more than 25 callers of which the largest is 1.3%.

### The link

3.05 s in `ld.lld`: 0.7 s reading 508 bitcode modules, 0.30 s for the thin link,
1.7 s in the backend of the one changed module (inliner 0.65 s, function passes
0.2 s, code generation 0.75 s), 0.25 s to mark, lay out and write. A link of native
objects would save the first two and the unit's first compilation, about 1.5 s, and
would need the runtime's always-inline functions given to each unit some other way.
Not tried.

### A part against a whole emission

| changed | modules they see | whole | part | part against whole |
|---|---|---|---|---|
| 7 (type checker) | 110 of 507 | 40.89 G, 15.0 CPU-s | 26.45 G, 8.6 CPU-s | -35% |
| 13 (front end, checker, backend) | 193 | 63.52 G, 22.8 | 52.88 G, 18.4 | -17% |
| 13 (type checker) | 257 | 54.84 G, 18.2 | 49.31 G, 16.1 | -10% |
| 1 (`tools/lsp`) | 394 | 25.84 G, 8.3 | 24.01 G, 8.7 | -7% (CPU +5%) |
| 16 | 394 | 71.79 G, 24.2 | 72.84 G, 24.8 | +1% |
| 20 | 444 | 74.60 G, 27.3 | 78.36 G, 27.6 | +5% |
| 8 (tools, driver) | 477 | 38.96 G, 12.4 | 40.89 G, 13.1 | +5% |
| 30 | 475 | 86.12 G, 31.5 | 97.94 G, 33.2 | +14% |
| 44 | 486 | 110.49 G, 38.8 | 124.48 G, 43.1 | +13% |

A part runs its front end over what the changed modules see, after the run that
planned it has loaded the program; a whole emission runs it once over everything,
with unchanged modules read as heads. The two meet where the changed modules see
about three quarters of the program.

### Why programs are emitted whole on this box

From the box's build notes of three days, the emitter's seconds: parts 3,466 s a
day; whole emissions about 5,000 s a day, of which a module set other than the last
emission's 1,437 s (48 a day; often a merge from `main`, not a module of the
tree's own), more changed modules than the cap 904 s, an edit to the entry
`driver.medaka_cli` 806 s, the entry reading what a module tells otherwise 593 s.
Most of those figures are from before the whole emission read heads (PR #6119).
An entry sees every module, so a part of it would run the same front end.

## Evidence and validation

Nothing was changed. The scripts and the wrapper are beside this report.

## Limits and follow-up

- The rounds add a private function, so no reader joins a part; a real change of
  thirteen modules moves signatures and widens it.
- Correct the lint comment in `test/build_native_medaka.sh`.
- Decide a part by the share of the program its changed modules see, when
  `compiler/tools/emit_units.mdk`'s `partPlanOf` is next changed.
- A native-object link, and a package emission in more than one process, are each
  worth about 1.5 to 2 s of wall and no CPU.
