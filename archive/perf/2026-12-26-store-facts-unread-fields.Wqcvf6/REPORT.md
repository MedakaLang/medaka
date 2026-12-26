# A check store's facts file holds only what its reader reads

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** improvement
**Sources:** baseline the commit before this one in the same pull request (heads with nothing private, on main `248b7bc6122e73fda84056b2f022b1bde730bb31`); candidate this commit
**Related work:** [heads with nothing private](../2026-12-26-heads-nothing-private.IPHqLB/REPORT.md), whose profile found this; [check store](../2026-12-25-check-store.AP4sjE/REPORT.md)

## Conclusion

A check store's facts files have one reader, `factsSectionReader`
(`compiler/types/module_interface_sexp.mdk`), which steps over two fields of each
without building them and reads each as empty: the schemes in the module's
diagnostics row (every binding of the module, for the report of a module checked as
the entry, which is never served) and the binder rows (read by the tree drives, which
have files of their own). For a store of the compiler those two fields are 14.0 MB of
the 21.2 MB of facts. Each check read them from disk, hashed them, checked them as
UTF-8 and walked over them a byte at a time.

The store now writes both empty. A check with every module served goes from 6.56 G to
6.03 G instructions (-8.1%), a first check from 62.41 G to 60.64 G (-2.8%), and the
facts files from 21.2 MB to 7.3 MB.

## Method and controls

[heads.sh.txt](heads.sh.txt), as in the related report: the same copy of the
compiler's sources, a store of its own for each arm, `perf stat -e
instructions:u,task-clock`. The field sizes are from
[field_sizes.mdk.txt](field_sizes.mdk.txt), run over the facts files of the baseline's
store.

## Results

G instructions:

| Workload | Before | After | Change |
|---|---:|---:|---:|
| store empty, 442 modules checked | 62.41 | 60.64 | -2.8% |
| warm, every module served | 6.56 | 6.03 | -8.1% |
| comment in `frontend/parser` | 11.44 | 10.99 | -3.9% |
| comment in `frontend/ast` | 18.72 | 18.69 | -0.2% |
| comment in `types/repr` | 15.07 | 14.83 | -1.6% |
| comment in `tools/fmt` | 7.38 | 6.91 | -6.4% |
| entry `types/tc_infer`, 84 modules served | 2.39 | 2.25 | -5.9% |
| entry `tools/fmt`, edited, 26 served | 0.78 | 0.74 | -5.1% |

All 14 checks print what the baseline prints. With the commit before it, against main:
warm 8.80 G to 6.03 G (-31.5%), first check 65.77 G to 60.64 G (-7.8%).

## Evidence and validation

- [measure.log](measure.log).
- The reader is unchanged, so a file written before this change and one written after
  it are read to the same interface; no format version moves.
- The scenario scripts of the related report's second attack review (107 checks over
  stores, each beside the same check with no store and beside main's) were run again
  on this commit: no difference.

## Limits and follow-up

- The stdlib's facts files, written by `medaka interface write`, keep both fields:
  the tree drives and `check --json` read them whole.
- The facts reader still parses each remaining field from text; 7.3 MB for the
  compiler.
