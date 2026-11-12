# check cost follows the module: sprint-head remeasurement

**Status:** CLOSED RECORD.
**Date:** 2026-11-12
**Outcome:** improvement. The `modules:typecheck` ratio is NOT drained.
**Sources:** head `7089ea6c19d0ba18cdae7bb7eb752d5b6a7d6e5d` (sprint/check-cost-follows-the-module after S-once-per-prelude, S-acc-rule and S-acc-tables-b); base `89346df8af89f189ecd7830a7f18d289609aa655` (the sprint cut). No compiler or stdlib file differs between the arms other than the three landed slices.
**Related work:** #5252 (tracking), epic #5058, #1879, #5064, #4165, #4163, #3745, #4350 item c.

## Conclusion

- On `check compiler/types/typecheck.mdk` (109 modules), whole-process instructions fall 22,000,148,258 -> 19,644,514,686 (-10.71%, bar -5%); on `check compiler/frontend/lexer.mdk` (26 modules) 2,999,962,739 -> 2,933,304,225 (-2.22%, bar no worse than +0.5%).
- `check compiler/driver/medaka_cli.mdk`, 4 interleaved uninstrumented reps: mean CPU-s (user+sys) 50.48 -> 39.33 (-22.1%, ranges do not overlap); peak RSS mean 2,257,531 KB -> 1,474,322 KB (-34.7%, bar at most +3%).
- `check --json` output and exit codes are identical over 342 files; the self-compile fixpoint holds (C3a YES, C3b YES).
- `modules:typecheck` reads r1=2.298 r2=2.422 (base r2 2.410, ceiling 2.45, FIXED 2.10): not drained, #1879 stays open. This is a statement about the generated-modules shape of that gate, not the repository's own graph; whole-process Ir fell 10.7% while the ratio did not move, so the remaining superlinearity is not in the tables this sprint touched (not located).
- The win is two slices, about equal in whole-process Ir at 109 modules (the sprint's own recorded totals): S-once-per-prelude 21,985.5M -> 20,810.4M (-1,175M, -5.3%), S-acc-rule 20,810.4M -> 20,803.4M (-7M), S-acc-tables-b 20,803.4M -> 19,641.0M (-1,162M, -5.6%). S-acc-tables-b's rows fell 957.5M -> 31.7M Ir (the cross-module predicate-slot table). Two of five implementation attempts did not ship (see Slices).
- §7.2 (flat calls per module for every table the sprint touched) is NOT fully met: the slot-table rows are flat, but `importNamesIn` still grows 16.8 -> 60.5 calls per module (only its cost per call fell) and `oGetCtors` grows 17.2 -> 167.1 (untouched).
- The forced self-build comparison is inconclusive (shared-box contention); no claim is made about the build.

## Method and controls

- Each arm has its own worktree and its own `make medaka`, so each arm's in-tree prelude caches are warm. `MEDAKA_STRICT=1` on every probe. One uninstrumented warm-up run per arm and file before each callgrind.
- Ir: `GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=2147483648 MEDAKA_CODEGEN_JOBS=4 nice valgrind --tool=callgrind`, one at a time; totals are the `Collected` line. Row edge counts from `scripts/calls2.py.txt` (self-recursion edges dropped). Scripts: `scripts/run_cg.sh.txt`, `cg.sh.txt`.
- CPU-s and RSS: `/usr/bin/time -v nice medaka check compiler/driver/medaka_cli.mdk`, default GC env, 4 reps interleaved base, head, base, head (`scripts/cpu.sh.txt`). The Ir runs use a 2 GB initial heap and these do not, which is why the two gains differ; GC time was not separated from mutator time.
- Build: `FORCE_EMITTER_REBUILD=1 nice make -C <tree> medaka` under `/usr/bin/time -v`, two pairs with the order reversed (`scripts/build.sh.txt`, `build2.sh.txt`). One forced rebuild per arm, not the two `benchmark-emitter` prescribes.
- Identity: per-tree `check --json` on 342 repo-relative files (`raw/diffcheck.list.txt`), each arm checking the file in its OWN tree, tree prefix normalised, stdout and exit codes compared (`scripts/dc2.sh.txt`); the survey's one-list `diffcheck.sh` gives false diffs across two trees.
- Scaling rows: `STAGE_IR_ONLY=modules nice sh test/diff_compiler_stage_ir_scaling.sh` and `PERF_ONLY=modules nice sh test/diff_compiler_perf_scaling.sh`, after `sh test/build_oracles.sh --for diff_compiler_stage_ir_scaling`.
- The box was shared (load 4.6-7 at the build steps). No claim rests on wall time.

## Results

### Whole-process Ir (GC env)

| Workload | Metric | Base | Head | Change |
|---|---|---:|---:|---:|
| lexer.mdk (26 modules) | Ir | 2,999,962,739 | 2,933,304,225 | -2.22% |
| typecheck.mdk (109 modules) | Ir | 22,000,148,258 | 19,644,514,686 | -10.71% |

Noise against the census (same command, S-count-census): lexer +0.018%, typecheck +0.066%. S-acc-tables-b's own claims reproduce: typecheck 19,640,951,519 (here +0.018%), lexer 2,932,014,160 (here +0.044%).

### Per-row calls per module (GC-env inclusive Ir; includes collection charge, so sizes are relative)

| row | arm | calls (26) | /mod | incl Ir (26) | calls (109) | /mod | incl Ir (109) |
|---|---|---:|---:|---:|---:|---:|---:|
| importNamesIn | base | 436 | 16.8 | 19,967,230 | 6,577 | 60.3 | 1,399,405,563 |
| importNamesIn | head | 436 | 16.8 | 13,778,571 | 6,596 | 60.5 | 216,196,448 |
| nameableIfaceMethodSet | base | 52 | 2.0 | 22,751,852 | 218 | 2.0 | 97,068,213 |
| nameableIfaceMethodSet | head | 52 | 2.0 | 17,627,133 | 218 | 2.0 | 76,345,208 |
| dedupPredicateSlotsTable | base | 26 | 1.0 | 41,596,830 | 109 | 1.0 | 599,442,501 |
| setFunPredicateSlots | base | 26 | 1.0 | 23,076,895 | 109 | 1.0 | 362,271,331 |
| funSlotTableAfterPass (the write-back; the head's dedup and seed costs are the separate rows `dedupRows`+`predicateSlotIndexMap` 19.2M and `predicateSlotSeed` 12.5M, see the S-acc-tables-b report) | head | 26 | 1.0 | 8,047,792 | 109 | 1.0 | 35,136,951 |
| predicateSlotSeed | head | 80 | 3.1 | 2,692,354 | 329 | 3.0 | 12,547,008 |
| workModules (container) | base | 1 | | 1,692,560,124 | 1 | | 12,258,729,706 |
| workModules | head | 1 | | 1,626,380,926 | 1 | | 11,066,710,140 |
| buildOracleOver | base | 26 | 1.0 | 17,944,967 | 109 | 1.0 | 128,645,171 |
| buildOracleOver | head | 26 | 1.0 | 17,930,630 | 109 | 1.0 | 126,901,082 |
| oGetCtors (untouched) | base | 446 | 17.2 | 398,553 | 18,105 | 166.1 | 101,317,954 |
| oGetCtors (untouched) | head | 446 | 17.2 | 393,430 | 18,219 | 167.1 | 101,605,143 |

- The slot-table rows are flat per module on the head (write-back 0.31M Ir at 26 modules, 0.32M at 109; seed 0.10M, 0.12M); on the base they grew x3.4 and x3.7.
- `importNamesIn` calls per module still grow (16.8 -> 60.5) and so does `oGetCtors` (17.2 -> 167.1). The cost per `importNamesIn` call fell 212.8k -> 32.8k Ir at 109 modules.
- `nameableIfaceMethodSet` is 2.0 calls per module on both arms; its cost per call is lower.
- `workModules` falls 9.7% at 109 modules.

### `check compiler/driver/medaka_cli.mdk`, uninstrumented, interleaved

| arm | CPU-s per rep | mean | peak RSS KB per rep | mean |
|---|---|---:|---|---:|
| base | 49.52, 52.31, 51.60, 48.51 | 50.48 | 2287836, 2254988, 2234196, 2253104 | 2,257,531 |
| head | 42.86, 40.24, 38.23, 36.00 | 39.33 | 1487336, 1473596, 1468364, 1467992 | 1,474,322 |
| change | | -22.09% | | -34.69% |

Warm-ups (not in the means): base 50.17 CPU-s, head 41.87 CPU-s. The head reps drift downward (42.9 to 36.0); the drift was not diagnosed. The CPU-s gain exceeds the Ir gain; the arms differ in GC env (see Method), and GC time was not separated.

### Forced self-build

| pair | arm | wall | CPU-s | stage A emit+link (link) | stage B emit+link (link) |
|---|---|---|---:|---|---|
| 1 | base | 1:51.7 | 163.3 | 36 s (8 s) | 74 s (13 s) |
| 1 | head | 3:13.6 | 478.4 | 62 s (33 s) | 129 s (67 s) |
| 2 | head | 2:09.6 | 188.9 | 44 s (12 s) | 83 s (15 s) |
| 2 | base | 1:59.9 | 173.5 | 43 s (10 s) | 74 s (14 s) |

Pair 1's head arm is contention (links 4-5x slower) and is unusable. Pair 2 (order reversed) reads head 8% slower in wall and 9% in CPU-s. Neither pair shows the build getting cheaper, and neither supports a direction; the measured interval includes a binary compiled by the old emitter. The build is not part of any exit bar and was not repeated.

### Scaling rows

```
STAGE_IR_ONLY=modules:  typecheck net 468179559 -> 1075906015 -> 2605841236
                        typecheck known-slow r1=2.298 r2=2.422 (ceiling 2.45)   [NARROWED OK, not a gate result]
PERF_ONLY=modules:      modules 100  448.8 MB  1024.0 MB  2577.3 MB  2.28  2.52  ok   (allocation arm; TIME arm is off in a local run)
```

Base r2 was 2.410. The head r2 is 2.422, above FIXED 2.10 (`test/diff_compiler_stage_ir_scaling.sh:716`), so the gate does not direct a drain; the gate, the ledger and `test/gates.toml` are unchanged. The other modules stages read r2 2.042-2.047.

### Identity and fixpoint

```
base strict exit=0
head strict exit=0
files=342 same=342 different=0
bash test/selfcompile_fixpoint.sh, exit 0:  C3a (IR1==seed-ref): YES   C3b (IR1==IR2 fixpoint): YES
```

### Slices (numbers copied from each slice's own report; the implementers' claims, not remeasured except where the table above remeasures them)

| slice | result |
|---|---|
| S-count-census | Baselines at the cut: lexer 2,999,426,765; typecheck 21,985,529,567. Ranked the rows; `checkGuardExhaustivenessWith`, `buildOracle`, `memberOverlayDecl` flat. |
| S-once-per-prelude | LANDED @67266173e. The slice report's row figures (`importNamesIn` 407.9M -> 214.6M, `nameableIfaceMethodSet` 97.7M -> 76.7M) came from a base run on a copied binary and are superseded by the same-session rows above (`importNamesIn` 1,399.4M -> 216.2M in the GC env, collection charge included); its whole-process effect is -1,175M Ir (-5.3%), about five times its ship floor, not "by a hair" as the sprint log first read it. #4165 left as a residual: `ifaceMethodSchemeRows` at `tc_module.mdk:972` walks `accAll ++ prog` (core plus every earlier module's decls) per module, about 0.4% Ir by the census. |
| S-acc-rule | Attempt 1 REFUSED (the `accAll` half cannot be threaded: `graphModuleWorker` uses the list in order-observable positions; tail append 6.94 s vs prepend 0.01 s for 196k elements). Attempt 2 LANDED @89f36f6cc, `accData` only: the fold threads the `OracleAcc`, `accOracleRef`/`accOracleOf` deleted; Ir not worse. `accAll ++ prog` stays. |
| S-acc-tables-a (`buildEnvMM`) | REJECTED. Prelude owners are ~215 of 34,353 inserts; `buildEnvMM` fell 9.4M against a ~390M floor. Its growth is each module's own import-surface work, not a pool scan. |
| S-acc-tables-b (slot table) | LANDED @66ddcfacd. `dedupPredicateSlotsTable` 596.2M -> 19.2M, `setFunPredicateSlots` call 361.2M -> 12.5M; whole process -5.61% at 109 modules. |
| S-acc-tables-c (`oGetCtors` index) | REJECTED under the half-share ship rule: `oGetCtors` 101.51M -> 51.96M (-48.8%, floor -50%). A variant indexing the front rows too reaches 33.5M with the same whole-process Ir (-0.28%): the cost moves to `buildOracleOver`. |

## Evidence and validation

- Raw results beside this file: `raw/` (Ir totals `cg.*.err.collected.txt`, row edge listings `calls.*.txt`, `cpu.log.txt`, `build*.log.txt`, `sis.out.txt`, `ps.out.txt`, `dc2.log.txt`, `fp.out.txt`); scripts as `.txt` in `scripts/`. The callgrind `.out` files are machine-local (scratch of the measuring agent) and not kept.
- Correctness: 342/342 identical `check --json` over the corpus, the fixpoint, and each slice's own tests (see the slice reports in the sprint directory, machine-local).
- Not run in this slice: `make docs-links`.

## Limits and follow-up

- Two workloads of one project. The 109-module graph is the compiler itself, so per-module growth mixes module count with module size (census: ~x1.6 per module for size).
- GC-env inclusive Ir includes collection charge; the census's `GC_DONT_GC=1` runs are the better sizing reference.
- Four CPU-s reps on a shared box, with a downward drift in the head arm; the CPU-s and RSS gains are large and non-overlapping but the size of the CPU-s gain relative to the Ir gain is unexplained.
- `importNamesIn` (60.5 calls/module) and `oGetCtors` (167 calls/module) still grow with module count. Also open: the duplicate `nameScopeWith` call per module (276M Ir at 109 modules in the census), `selfDeclArities` (136M after b), `ifaceMethodSchemeRows` core rows (#4165), the `accAll ++ prog` quadratic (#4350 item c), and the unlocated source of the `modules:typecheck` r2 of 2.42.
