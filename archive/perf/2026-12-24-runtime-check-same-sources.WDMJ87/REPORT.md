# The check on a runtime edit compared packages of different sources

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** base `6450c6ce5` merged with `main` at `6b10145c3`; candidate is the commit that adds this report
**Related work:** the check itself, [what a link rebuilds](../2026-12-24-link-invalidation.5pEtVt/REPORT.md)

## Conclusion

A one-stage build after an edit under `runtime/` checks that the builder, linked with the
earlier runtime, prints the IR this tree's emitter does, and starts again with two stages
when it does not. It compared the stdlib package the new binary emits with the package
linked, which an earlier build emitted from earlier sources. So the two also differed
whenever the stdlib had changed in between, and a merge of `main` that brought a runtime
edit and a stdlib edit took one stage and then two: 183 s for a build that needed 45.

The builder now emits the package too, beside the link and from the same sources, and the
two texts are compared. A runtime edit beside a stdlib edit takes one stage (60 s, of
which 26 s compiles the changed package). An edit that changes what an emitter prints
still starts again.

## Method and controls

Each row is one `make medaka` in one worktree, the builder's runtime being the one before
the row's edit, units linked, load average 12 to 17 from other sessions.

| Edit | Before this change | After |
|---|---|---|
| merge of `main`: runtime, stdlib and compiler sources | one stage, then two: 183.2 s | not repeated |
| a function added to `runtime/medaka_rt.c` | one stage | one stage, 19.0 s; "prints the same IR" |
| another function added, and one added to `stdlib/list.mdk` | one stage, then two | one stage, 60.0 s; "prints the same IR", then linked again with the new package |
| `floatToString` given another digit | two stages | "prints other IR", two stages, 109.9 s |
| both edits reverted | cache | cache, 2.8 s |

After the last row `main = 3.14 + 1.5` prints `4.640000000000001`.

The middle rows of the first column are the behaviour of the code before the change as
read from it, not timed again: the only timed case is the merge.

## Limits and follow-up

- The builder's emit is about 7 CPU-s beside a link that has cores to spare; it runs only
  while the builder's runtime is not the tree's and no package has yet come out the same
  on both.
- The texts also differ when the builder's front end lowers the stdlib differently from
  this tree's, which is not the runtime's doing. Two stages are right for that tree
  anyway.
