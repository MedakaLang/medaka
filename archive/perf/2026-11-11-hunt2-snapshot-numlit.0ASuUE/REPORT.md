# Snapshot stream classification and the numeric-literal worklist

**Status:** CLOSED RECORD.
**Date:** 2026-11-11
**Outcome:** improvement (two fixes) plus rejected and no-op attempts, and a measurement-method
correction for the report this one is stacked on.
**Sources:** base = head of the stacked PR #5215, `90f1a3c6d` (built in its own worktree with
`make medaka`); candidate = that commit plus this PR's diff (built in the working tree).
**Related work:** stacked on #5215, [../2026-11-11-quadratic-hunt.HT8hQl/REPORT.md](../2026-11-11-quadratic-hunt.HT8hQl/REPORT.md)

## Conclusion

| # | Site | Change | Effect |
|---|---|---|---|
| 6 | `medaka snapshot` worker stream (`compiler/tools/snapshot.mdk`, `classifyStreamLine`) | five-way prefix dispatch instead of an anchored 5-branch alternation regex run on every line of every dumped section | `snapshot --check` of a 6000-declaration file: 38985 M to 26679 M instructions (-32%), 7.6 s to 5.0 s; `resolve.mdk`: 1777 M to 1115 M (-37%); a 14.1 MB snapshot is byte-identical |
| 7 | typechecker numeric-literal worklist (`dropResolvedNumlits`, called at the end of `processSCC`) | each binding group drops the worklist literals whose variable has already resolved, instead of every operator scanning every literal of the module | `check` of a 24000-declaration file: 18789 M to 12746 M instructions (-32%), 5.6 s to 3.9 s; real compiler files unchanged to four digits |

Fix 7 does not change what the worklist means: an entry whose variable has resolved to a type has
no union-find root, so `sameRootId` can never match it again. On the compiler's own files it
changes nothing measurable (lexer 2907 M to 2904 M, resolve 3377 M to 3376 M, llvm_emit 16986 M to
16980 M, typecheck_test 35267 M to 35263 M); it matters for large generated modules.

Only two of the five fixes asked for in this stack were found. The rest of the sweep is recorded
below as negative results so nobody repeats it.

## Method and controls

Each arm is a binary built with `make medaka` in its own worktree, so its prelude artifacts match
its compiler. **This corrects the earlier report.** #5215's first measurements compared a copied
older binary against the rebuilt working tree; the older binary then found its shipped prelude
trees stamped by a different compiler and re-elaborated `stdlib/core.mdk` on every `check`/`run`,
about 270 M instructions (0.1 to 0.25 s) per run. That inflated the "before" column of every
`check`-based row there (it did not touch `lint` rows or the in-process stdlib benchmark). The
corrected rows are in that report; the corrections are in the final commit of #5215.

- [fair.sh.txt](repro/fair.sh.txt): arms alternate, min of 5 wall-clock runs each, then one
  `perf stat -e instructions:u` per arm. Heap pinned (`GC_INITIAL_HEAP_SIZE=2147483648`,
  `GC_MARKERS=1`). Instruction counts are the primary figure; the box was loaded.
- [fair2.sh.txt](repro/fair2.sh.txt): the same, but each arm runs sequentially after two warm-up
  runs. Needed for `lint` of a file inside the compiler project: `lint` builds a project-wide index
  on the first run after a binary change (10 s, then 2.4 s, then 0.36 s) and two alternating
  binaries evict each other's index. Instruction counts for those rows are not reliable and are not
  quoted.
- Workloads: [gen3.py](repro/gen3.py), [gen4.py](repro/gen4.py) and #5215's generators;
  [stages.py](repro/stages.py) prints `MEDAKA_PERF=1 profile_main` stages at N and 4N and flags
  allocation growth over 5x.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| `snapshot --check` of `g1k` (6000 decls) | instructions | 38985 M | 26679 M | -32% |
| same | wall (min of 5) | 7564 ms | 4950 ms | -35% |
| `snapshot --check` of `compiler/frontend/resolve.mdk` | instructions | 1777 M | 1115 M | -37% |
| same | wall | 241 ms | 172 ms | -29% |
| `snapshot --check` of `compiler/tools/lint.mdk` | instructions | 279 M | 264 M | -5% |
| `check` of `g1k` (6000 decls) | instructions | 3179 M | 2867 M | -9% |
| `check` of `g4k` (24000 decls) | instructions | 18789 M | 12746 M | -32% |
| same | wall | 5586 ms | 3946 ms | -29% |
| `check` of `lexer.mdk` | instructions | 2907 M | 2904 M | 0% |
| `check` of `resolve.mdk` | instructions | 3377 M | 3376 M | 0% |
| `check` of `llvm_emit.mdk` | instructions | 16986 M | 16980 M | 0% |
| `check` of `typecheck_test.mdk` | instructions | 35267 M | 35263 M | 0% |

Scaling of `check` over a 4x larger file: 5.9x instructions before, 4.4x after.

## Evidence and validation

- Fix 6: a snapshot of `g1k` written by the old binary and by the new one is byte-identical
  (14,102,665 bytes), and the new binary passes `--check` against the old one's output. The regex's
  `.` matches every character but newline here (`\r` and U+2028 included, probed), the lines are
  already split on `\n`, and the prefix tests are tried in the regex's alternation order, so the
  classification is the same for every line.
- Fix 7: `diff_compiler_check`, `_check_json`, `_check_policy`, `_check_cli_modules`,
  `_check_ir_floor`, `_check_wrapper_callers`, `_test_typecheck` and the three `dict_semantics`
  gates pass (10/10) with oracles built from the candidate; they include the typecheck error
  fixtures, among them literal-reframe diagnostics.
- `test/diff_compiler_selfproc.sh`: 58 ok, 0 failing; the LEG A golden for `types.tc_occurrence`
  gained one line (the new binding), nothing else.
- Snapshots re-blessed for `snapshot.mdk`, `tc_module.mdk`, `tc_occurrence.mdk`.

## Rejected and no-op attempts

- **Coherence pair pre-filter** (`cohOverlap` rejecting pairs whose argument heads are different
  type constructors, in `tc_mono.mdk`): exact, allocation-free, and it moved nothing. 6400 impls of
  one interface, `check`: 5656 ms to 5407 ms. The profile afterwards is the pair loop itself
  (`cohPairApart` and `sameTyConHead`, 20 M pairs per sweep). The real fix is bucketing impls by
  head constructor while keeping pair order; it only matters past about a thousand impls of one
  interface, so it was not done. Reverted.
- **`rule-duplicate-body` on a file of identical bodies**: quadratic only because every function
  is a duplicate of every other, so the findings themselves are O(N²). Inherent.
- **`core_opt_lift.mdk`** (quadratic in the members of one `where`/`let` group): `lower` is 50 to
  90 ms at 50, 100 and 200 helpers; not worth a rewrite.
- **Sweeps with no finding:** every lint rule at N and 4N over `backticks`, `imports`, `datas`,
  `calls`, `tests`, `interp`, `shadow` shapes; `fmt`/`lint`/`check` over `pipe`, `elseif`,
  `nestcall`, `andchain`, `plus`, `tuples`, `guards`, `lambdas`, `doblock`, `records` shapes
  (largest ratio 4.7 for 4x); 80k- and 160k-element single-line lists through `fmt` and `lint`
  (linear); 1000 modules in a chain, fan and star; stdlib `base64`, `hex`, `base32`, `sha256`,
  `hmac`, `utf8` encoding and `json` on large strings, deep arrays and long numbers (all linear);
  `S.join`/`S.concat`/`S.unwords` to 1.6 M parts (linear).

## Limits and follow-up

- Both fixes are about large inputs. Fix 6 helps `snapshot` on big files and the snapshot corpus
  gate; fix 7 helps generated modules of thousands of declarations.
- `tagAllLitLocs` (`tc_unify.mdk`) still scans every literal location at each join with a
  concrete side; it needs the full list for `numlitReframeLoc`, so it was left.
- The language server and the MCP server were not timed: a small stdio driver I wrote got no reply
  to `initialize` within 120 s, and I did not establish whether the cause was my framing or the
  server, so no latency claim is made about either.
