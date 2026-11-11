# Development build kind for the compiler's own build (#5062)

**Status:** CLOSED RECORD.
**Date:** 2026-11-11
**Outcome:** rejected attempt (no arm clears the ship rules)
**Sources:** base `e009ada06153c5578382ba20ac2068ad8f13419d`; measurement commit `a8d9b46f3` on `slice/kind-measure`. No source change; every arm is an existing-knob setting of `test/build_native_medaka.sh`.
**Related work:** #5062 (development link profile), sprint #5201 (dev-build-kind), epic #5058.

VERDICT: NO-SHIP

## Conclusion

No arm passes R1 (CONTRACT §7). `-O1` ThinLTO on both stages (D1) cuts B_full to 0.81x of today's, short of the 0.75x line. `-O1` on stage A alone (A1) saves nothing (1.003x). `-O1` with a plain link (D1p) clears the ratio (0.525x) but a warm one-module (leaf) edit costs 54% more CPU, beyond noise, because a plain link gives up the ThinLTO per-partition cache. Because the verdict is NO-SHIP, R2 and R3 do not apply and no build-kind knob ships. Release, dist and seed paths are untouched.

Claim scope: whole-compiler builds on one shared box under load 4 to 17; only B_full gaps above about 65 CPU-s are signal. The emitter-vs-clang split is derived by subtraction.

## Method and controls

One tree, one source, five arms, binaries saved per arm and swapped in. Each arm ran `sh test/build_native_medaka.sh` (the body of `make medaka`) with:

- R: no env (both stages `-O2` ThinLTO)
- A1: `EMITTER_OPT=-O1`
- D1: `EMITTER_OPT=-O1 CLI_OPT=-O1`
- D1p: D1 plus `MEDAKA_PARALLEL_CODEGEN=0` (plain link)
- D0p: `EMITTER_OPT=-O0 CLI_OPT=-O0 MEDAKA_PARALLEL_CODEGEN=0` (B_full and emitter speed only)

Every run: `nice -n 10`, `MEDAKA_CODEGEN_JOBS=4`, `/usr/bin/time` around `perf stat -e instructions:u`. Three reps with rotated arm order (rep1 R A1 D1 D1p D0p; rep2 A1 D1 D1p R D0p; rep3 D1 D1p R A1 D0p). Statistic: median of 3; spread = max minus min; "beyond noise" = larger than the larger spread of the two arms being compared.

- B_full: fresh `MEDAKA_SCRATCH` per arm-rep, `FORCE_EMITTER_REBUILD=1`. Stage A's IR was emitted by the saved R emitter in every arm; stage B's IR by the arm's own fresh stage-A emitter.
- B_edit on the same, now warm, scratch. Hub: `compiler/support/util.mdk` `joinNl` (about 282 importers); leaf: `compiler/tools/mcp.mdk` `logMcp` (imported only by `medaka_cli`). Rep k appends k copies of `++ ""` (hub) or `[] ++ ` (leaf) so reps do not hit each other's cache entries. Edits were reverted and binaries restored after each build.
- U workloads (`MEDAKA_STRICT=1`): U_check = `check compiler/driver/medaka_cli.mdk`; U_build = `build compiler/entries/parse_main.mdk`; U_probe = `test stdlib/csv_test.mdk` x5; U_gates = `JOBS=1 sh test/run_gates.sh diff_compiler_lint_cache diff_native_cli`; U_emit_* = the arm's `medaka_emitter` run directly on the medaka_cli graph, the stage-A graph (`llvm_emit_modules_main.mdk`) and `parse_main.mdk`.

Scripts: `run.sh.txt`, `analyze.py.txt`, `edit_probe.sh.txt` (suffix `.txt` so no gate or preflight enrols them). Raw data under `raw/`.

## Results

CPU-s (user+sys, children included), median (spread):

| Workload | R | A1 | D1 | D1p | D0p |
|---|---:|---:|---:|---:|---:|
| B_full | 565.6 (64.1) | 567.4 (51.6) | 458.7 (90.5) | 296.8 (32.2) | 167.0 (10.1) |
| B_edit hub | 380.3 (16.1) | 382.6 (83.3) | 326.6 (52.1) | 302.3 (33.0) | - |
| B_edit leaf | 126.2 (11.1) | 130.6 (22.1) | 133.5 (28.4) | 193.8 (22.3) | - |
| U_check | 49.2 (7.6) | 49.7 (2.6) | 48.0 (4.5) | 52.4 (5.0) | - |
| U_build | 12.3 (2.7) | 11.7 (1.4) | 13.0 (1.7) | 12.6 (1.2) | - |
| U_probe | 8.4 (2.2) | 9.6 (1.4) | 9.2 (1.4) | 8.7 (1.6) | - |
| U_gates | 64.8 (6.6) | 65.9 (8.5) | 65.1 (10.0) | 59.8 (13.1) | - |
| U_emit_cli | 84.5 (17.2) | 83.4 (17.3) | 94.4 (17.9) | 93.9 (19.8) | 115.2 (2.0) |
| U_emit_drv | 49.1 (8.6) | 47.6 (3.3) | 46.2 (9.7) | 52.5 (10.6) | 59.1 (5.1) |

Wall medians (s): B_full R 219, A1 223, D1 192, D1p 251, D0p 124. Leaf edit R 91, D1p 172. Hub edit R 167, D1p 262. A plain link is single-threaded: stage B link took 87-88 s against 31-61 s for ThinLTO at 4 jobs. Peak RSS of the largest process is the same in every arm (B_full about 4.1 GB, check about 2.1 GB). Instruction counts, wall tables and U_emit_pm are in `raw/analysis.md`; D1 and D1p emitters run about 10% slower on the CLI graph (instructions +8% and +15%); D0p's emitter takes 2.1x R's instructions.

Clang and link share of B_full by subtraction (B_full CPU minus the two emitter runs): R about 432 CPU-s (76%), A1 about 435, D1 about 315, D1p about 154, D0p about 3 (noise level).

### R1 computation

| Arm | B_full / R (need <= 0.75) | IR identical | hub vs R (spread) | leaf vs R (spread) | R1 |
|---|---:|---|---|---|---|
| A1 | 567.4/565.6 = 1.003 | yes | +2.3 (83.3) ok | +4.5 (22.1) ok | FAIL (ratio) |
| D1 | 458.7/565.6 = 0.811 | yes | -53.7 (52.1) ok | +7.4 (28.4) ok | FAIL (ratio) |
| D1p | 296.8/565.6 = 0.525 | yes | -78.0 (33.0) ok | +67.6 (22.3) worse | FAIL (leaf edit) |

For the record, not decisive: D1p L = hub + check + probe + gates = 423.1 vs R 502.7 (-79.5 against summed noise 52.6), but R3 would also fail on U_check (+6.4%; U_gates -7.8%). D1 L = 448.9 (-53.8 against noise 68.0, not beyond noise). A1 L is +5.2. A1 shows no measurable usage cost (U_probe +1.2, U_build -0.6, U_emit_cli -1.1, all inside spread), which does not rescue it since it saves no build time. D1 rep 1 alone was 0.73x, so the rule line sits inside D1's noise.

## Evidence and validation

IR identity (`raw/ir_identity.txt`): each arm-rep's own emitter was run on the stage-B graph and the stage-A graph and compared with `cmp` to R rep 1. All 30 comparisons (5 arms x 3 reps x 2 graphs) read IDENTICAL; 30 IDENTICAL lines and 0 other lines on re-count. One sha for every arm and rep per graph: medaka_cli graph `767a223f858f0eb4` (89,355,703 bytes), emitter graph `72b16e34774ccd90` (51,653,975 bytes). No miscompile or UB finding.

All measured commands exited 0; the tree was clean after the run (util.mdk and mcp.mdk edits reverted).

Gates that read wall or CPU time of `./medaka` or `./medaka_emitter` (judged from headers and greps, not run):

- `test/diff_compiler_gate_budget.sh` (wraps `medaka gate budget`): measured per-gate cost against `timeoutFor` class limits (cheap 300 s, medium 900 s, heavy 3600 s).
- Per-gate cost-class timeouts in the runner and CI, and `ci.yml` job timeouts.
- `test/diff_interface_onoff.sh`: hard-coded `timeout 120` around `$M check` and `interface verify`.
- `test/diff_compiler_perf_scaling.sh`: time arms are ratios, graded only above an absolute 200 ms `TIME_FLOOR`, so binary speed decides which rows are graded.
- `test/diff_compiler_gate_cost.sh`, `test/diff_compiler_gate_balance.sh`, `test/gate_cost_collect.sh`: record and pack shard wall-clock; they shape balance and do not pass or fail a binary.
- Excluded as Ir-based: check_ir_floor, emitted_code_floor, ir_scaling, stage_ir_scaling, eval_scaling, references_scaling, closure_alloc. Whether Ir moves under a different `-O` build of the same IR was not measured.

## Limits and follow-up

- Shared box under load; the split is by subtraction; U_gates is two gates and U_probe one small test file, so larger usage mixes were not sampled.
- `-O1` was measured for the first time (old F7 numbers were `-O0` vs `-O2` only). D0p is faster to build (167 vs 566 CPU-s) but its emitter costs 2.1x the instructions, which is not a viable default for a binary that also serves `medaka build`, probes and gates.
- The remaining cost of a compiler build is clang/link at about 76% of B_full; the lever left is cache granularity (D1p's loss is its cache), tracked under the P2 milestone of #5058, not a build-kind knob.
