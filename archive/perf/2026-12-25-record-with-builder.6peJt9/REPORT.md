# A tree that takes the box's builder takes a record with it

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement
**Sources:** baseline and candidate are the commit this report is filed with, the
baseline with `MEDAKA_UNIT_BASE=` (no record handed over), in a private clone whose
`origin/main` is that commit and whose build cache is its own.
**Related work:** [a new worktree's first build emits from a record](../2026-12-25-record-for-fresh-trees.BNyeKX/REPORT.md),
`docs/design/SEPARATE-COMPILATION-DESIGN.md` §7.1.

## Conclusion

A program record is filed under the name of the compiler that emitted. A tree whose
builder is replaced by the box's (`builder_take`: after a pull of a merge that moves the
code generator's sources, about one an hour on main) has no record under the new
builder's name, so its next emission was of the whole program, with no line saying why.

In the build notes of 2026-12-24 and 25, with the scratch trees of this measurement
left out, an emission with no record and no reason is the largest single class by time:
24 of 212 emissions, a median of 25 s each, 740 s of 3,400 (`evidence/census.txt`). 17
of them were in long-lived worktrees and 6 in new ones
(`evidence/no-record-trees.txt`). The notes do not say which of the 17 followed a taken
builder; a builder taken is the one way a long-lived tree loses its record that the
build has.

The builder's archive in the build cache now holds the record pair of the emission that
made the builder, and taking the builder puts the pair in `.medaka/base-record`.

| first build after taking the box's builder, one body edited | emission | `make medaka` |
|---|---|---|
| no pair (`MEDAKA_UNIT_BASE=`) | 35 s | 46.1 s |
| with the builder's pair | 2 s | 12.6 s |

One run of each, one after the other, at a load of 6 to 7.

## Method and controls

`evidence/emu2.sh.txt`. A private clone and build cache, as in the related report.

1. `K1` is the candidate; `K2` is `K1` with a comment added to
   `compiler/backend/llvm_preamble.mdk`, which moves `FP_CODEGEN` and so `BUILDER_KEY`
   as a merge to the code generator does.
2. With `origin/main` at `K1`: the clone builds (from the seed, the cache being empty)
   and stores a builder; worktrees `Y` and `Z` take builder and binary from the cache.
3. With `origin/main` at `K2`: a new worktree `F` builds. No builder is stored for its
   code generator, so it takes two stages (138 s) and stores its `medaka` as the
   builder for `K2`, with the pair of its stage B emission.
4. `Y` and `Z` are moved to `K2` and each gets one string edited in a function body of
   `compiler/frontend/exhaust.mdk`. Their builder's code generator is `K1`'s, so each
   takes the box's builder for `K2`. `Z` builds with `MEDAKA_UNIT_BASE=`, `Y` as is.

`Y` printed `units: this tree has no record of an emission, and plans from the one
handed to it` and lowered one unit; `Z` printed no `units:` line and lowered one unit
after a front end over the whole program.

What the emitter does with a pair is unchanged from the related report, where it is
tested and where the two arms' binaries were compared byte for byte. This change is in
the build script alone: what `builder_put` packs and `builder_take` unpacks.

## Also seen

`F`'s stage A took 82 s: a new worktree with no emitter copies a stored builder in as
its first emitter and rebuilds the emitter with it as one program (29 s to emit, 51 s
to link 509 partitions). A tree that has a builder runs stage A a unit at a time and
takes 5 to 35 s for it. Not changed here.

## Evidence

- `evidence/e2-Y-edit.log.txt`, `evidence/e2-Z-edit.log.txt`: the two arms.
- `evidence/e2-seed.log.txt`, `e2-Y-first.log.txt`, `e2-F-first.log.txt`: the setup.
- `evidence/census.py.txt`, `evidence/census.txt`, `evidence/no-record-trees.txt`: the
  build notes of 2026-12-24 and 25 without this measurement's scratch trees.
- `evidence/emu2.sh.txt`: the script.
