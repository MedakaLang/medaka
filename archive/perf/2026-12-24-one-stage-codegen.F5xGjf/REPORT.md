# One stage after a code generator edit that leaves the stdlib's IR alone

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** base `9a7ae42b3` (`main`), candidate the commit this report is filed with (`test/build_native_medaka.sh` only)
**Related work:** PR #5902 (the same check for an edit under `runtime/`), PR #5910 (stage A by the builder)

## Conclusion

A local `make medaka` took two stages after any edit under `compiler/backend` or
`compiler/ir`: the kept builder compiled the tree's emitter, and that emitter lowered all
460 units of the compiler again. For an edit that changes no IR the second stage printed
what the builder would have printed. The build now takes the builder for one stage
whatever its code generator, has it print the stdlib package beside the link, and compares
that text with the package the linked binary prints. Equal texts leave one stage standing;
different texts start the build again with two stages.

A comment in `compiler/ir/core_ir.mdk` builds in 14.3 s where it took 67.0 s. An edit that
changes what the emitter prints builds in 174.1 s where a direct two-stage build of the
same kind of edit took 192.1 s; the difference is inside the spread of two single runs on
a shared box, so the supported claim is that a wrong guess costs no time that this
measurement can see. What the guess adds is known from the log: the package is printed
once more (6 s) and the script starts again (4 s).

The trade: after a one-stage build `./medaka`'s own machine code is the builder's code
generator's work, as it already was after any one-stage build. An edit that changes how
the compiler's code is compiled and not how the stdlib's is therefore does not show in
`./medaka`'s own code until two stages are asked for (`MEDAKA_TWO_STAGE=1`) or CI runs.
Its behaviour is the tree's source either way.

## Method and controls

Tree: a worktree at `main` `9a7ae42b3` with the candidate build script. Each build is
`make medaka` through the box's build slots with `JOBS=3`
(`evidence/edit_time.sh.txt`), timed from the build's start, slot wait excluded. One run
each. The box was shared, load 10 to 15 throughout.

Edits, each made to the real tree and removed afterwards:

- a comment added as line 1 of `compiler/ir/core_ir.mdk`;
- the text of the `; tmc:` comment `compiler/backend/llvm_emit.mdk` prints into IR,
  which changes the IR of the stdlib package and of 336 of the compiler's units. Each
  run used a text no earlier run had used, so no cache held its objects;
- a comment appended to `runtime/medaka_rt.c`;
- a comment added as line 1 of `compiler/support/util.mdk`.

## Results

| Edit | Rule | `make medaka`, s |
|---|---|---:|
| comment in `compiler/ir/core_ir.mdk` | before: two stages (`MEDAKA_TWO_STAGE=1`) | 67.0 |
| the same | after: one stage, package texts equal | 14.3 and 19.3 |
| compiler comment while the IR comment stands | after: asked again, one stage | 14.1 |
| emitter prints other IR | before: two stages directly | 192.1 |
| the same kind of edit | after: one stage tried, texts differ at 25 s, two stages | 174.1 |
| the same kind of edit | first version, which compiled the package before comparing | 208.7 |
| comment in `runtime/medaka_rt.c` | after (unchanged path): asked once, one stage | 23.2 |
| compiler comment after that | after: not asked again | 14.1 |

The first version of the change compared the package texts after `pkg_build` had compiled
the new one, 28 s of clang that the two-stage build then found in the object cache but had
waited for in series. Comparing before the compile removed that.

How many edits this reaches: of the 377 edits to non-test files under `compiler/backend`
and `compiler/ir` on `main` in the 14 days before this report, 128 (34%) were to the Wasm
and bytecode emitters, the Core evaluator, the s-expression codecs and the Core lint,
none of which the LLVM text passes through. Those are one stage now by construction. How
many of the other 249 left the stdlib's IR alone was not counted.

## Evidence and validation

- `evidence/builds.txt`: the build logs behind every row, in the order run.
- `evidence/onestage_checks.sh.txt`: the script for the runtime and comment rows.
- The package comparison is the one PR #5902 added for `runtime/`; this change widens when
  it is made. For a builder with other passes it is made in every build that emits the
  package, which the "compiler comment while the IR comment stands" row shows.
- A one-stage binary that a builder with other passes printed is not stored in the shared
  build cache, whose one-stage key names the tree's code generator.
- Not run: a macOS build.

## Limits and follow-up

- The check is the stdlib package's IR, 20 MB of text. A code generator edit that changes
  the lowering of a construct the stdlib does not use passes it, and `./medaka` is then
  the builder's code for that construct in the compiler's own source. CI builds two
  stages and the fixpoint gates compile the compiler with the tree's emitter.
- An edit that does change the IR is as slow as before: stage B lowers 460 units with the
  new emitter, compiles the units whose text moved and links them (about 150 s of the
  174).
- A dead end met while choosing this: a callgrind profile of a whole-program emission
  showed `sha256Hex` at 15.8% (9.7 G of 61.4 G instructions). The runtime's SHA-256 uses
  the CPU's SHA instructions, which valgrind does not offer a program, so the profile had
  measured the scalar fallback. `perf stat` on the same run counts 51.7 G: the difference
  is that fallback. There is nothing to gain there.
