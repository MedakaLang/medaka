# Static constant data: two-arm record of sprint core-static-data

**Status:** CLOSED RECORD.
**Date:** 2026-11-11 (UTC)
**Outcome:** improvement. Constant constructor data is built at compile time on both backends. `bintrees` allocates half
the bytes and runs 23.7% to 24.2% fewer instructions (depending on the harness, see Results); `check` of the lexer
allocates 2.27% fewer cells. The 24% instruction bar for `bintrees` is met by callgrind and by `perf stat` without
`GC_MARKERS`, and missed by 0.27 percentage points by `perf stat` with `GC_MARKERS=1`.
**Sources:** base arm `4d0e0eeb9cd2a785f8082586a0a74a778ba0d4d5` (sprint branch point, `main` after PR #5142). Head arm
`7962920e0687331cb6542fcf243487fd0bf17e3c` (sprint head `sprint/core-static-data`, merge of S-static-wasm). Intermediate
arms, for the `bintrees` discrepancy: `llvm` = `a1a46807b10b51f79816a15b7aef6fa09ba8c437` (merge of S-static-llvm
`8a22ec346`), `gap` = `f6ab5ac510cdcbd269fc8b5b2b99dfc08d9fc614` (merge of S-static-gap `7c8d52fd5`). Every arm is its own
checkout built with `make medaka`; `runtime/` and `stdlib/` are byte-identical across arms (`git diff 4d0e0eeb9 7962920e0 -- runtime stdlib` is empty).
**Related work:** sprint #5140, #5069 (static constant constructors), epic #5058. The survey this sprint was cut from:
[../2026-11-11-core-pass-ceilings.huvSpf/REPORT.md](../2026-11-11-core-pass-ceilings.huvSpf/REPORT.md) (linked, not refiled; its
scripts are used here from that directory).

## Conclusion

A Core IR marker `CStatic` wraps each maximal closed, effect-free constructor tree (`ir/core_opt_static.mdk`, the
`mark-static-data` pass, last in the optimisation slot). The LLVM emitter builds a marked root as an `internal constant`
global through `emitConstDictCell`; the Wasm emitter builds it as an immutable global with a constant initialiser, or
as today's inline construction when an instruction is not a constant expression. Measured against the cut base, one
box state, arms alternated:

| Claim | Result | Bar |
|---|---|---|
| `bintrees` instructions | -24.19% (callgrind), -23.73% (`perf stat`, `GC_MARKERS=1`), -24.05% to -24.08% (`perf stat`, no `GC_MARKERS`) | >= 24%: met by two of three harnesses |
| `bintrees` bytes allocated | 419,432,752 -> 209,717,584 (-50.00%) | #5069 "allocation halves": met |
| `check compiler/frontend/lexer.mdk` cells | -2.268% (22,064,018 -> 21,563,521) | >= 2.2%: met |
| emitter cost of the CLI self-build | CPU +1.9% (median of 4), instructions +0.27% (median of 4); spread between runs of one arm is 5% to 10% | within +1%: not shown (see Results 4) |
| all-constant allocation sites in the CLI's LLVM | 4,144 -> 69 | 0, or each listed: 54 are one family, 10 are not attributed |
| `mdk_alloc` call sites per function, same source graph | 0 functions rise, 642 fall, total 35,902 -> 32,357 | <= base: met |

The `bintrees` figure that the two later slices disagreed on (S-static-llvm -24.13% at 1,377,113,530; S-static-gap
-22.28% at 1,410,697,006) is not a code effect: on one box state the `llvm`, `gap` and `head` arms are
within 0.001% of each other (Results 2).

## Method and controls

Arms are separate checkouts (`git worktree add --detach <scratch>/<arm> <sha>`; `make medaka` with `MEDAKA_CODEGEN_JOBS=4`
and `nice -n 10`). Each arm builds its own benchmarks with its own `./medaka` under `MEDAKA_STRICT=1`. The box is shared (other
sessions ran builds during the series; load average 5 to 18), so instruction counts are the primary metric and CPU seconds are
reported with their spread. Nothing was written inside the repository except this directory.

| Measurement | Script (this directory unless noted) | Metric |
|---|---|---|
| `bintrees`, `exprsimp`, `startup` | `bench_arms.py` (4 arms, 5 repeats, arm order rotating) | `perf stat -e instructions:u` (min), bytes allocated by `allocBytes()`, CPU s (min / median / max) |
| `bintrees` callgrind | `callgrind_arms.sh` | Ir, `GC_MARKERS=1`, as the baseline report |
| `check` cells | `cells_arms.sh` + survey `histarm.py` | cells and instructions of an instrumented compiler, per arm |
| `check` un-instrumented | `check_arms.sh` | `instructions:u`, task-clock, 3 repeats alternating |
| CLI self-build | `cli_build.sh` (3 repeats, alternating), `emitter_cpu.sh` (4 repeats, alternating, clang a no-op) | emitter / clang / total CPU, `.ll` bytes, binary bytes; emitter instructions |
| same-source emitter comparison | `emit_ir_with.sh` + `perfn_alloc.py` | per-function `mdk_alloc` sites |
| remaining constant sites | survey `constsites.py` | all-constant allocation sites |
| #4411 pool | `global_rhs_count.sh` | zero-parameter bindings that are one `CStatic` root |
| Wasm | `wasm_arms.sh` | playground module bytes, `bintrees` Wasm CPU under node |

The benchmark sources are the baseline report's [mdk/*.mdk.txt](../2026-11-10-ocaml-haskell-baseline.1uUYEL/mdk/) (the scripts copy
them to `.mdk` in scratch). Raw outputs are in [results/](results/).

## Results

### 1. Micro-benchmarks (`perf stat`, `GC_MARKERS=1`, min of 5, arms alternating; [results/micro_perf_stat.md](results/micro_perf_stat.md))

| Workload | Arm (commit) | Instructions:u | vs base | Run-to-run spread | Bytes allocated | CPU s min / median / max |
|---|---|---:|---:|---:|---:|---|
| `bintrees` | base `4d0e0eeb9` | 1,790,414,776 | | 2.8 M | 419,432,752 | 0.209 / 0.277 / 0.448 |
| | llvm `a1a46807b` | 1,365,478,191 | -23.73% | 0.5 M | 209,717,584 | 0.143 / 0.254 / 0.415 |
| | gap `f6ab5ac51` | 1,365,472,631 | -23.73% | 0.5 M | 209,717,584 | 0.157 / 0.218 / 0.269 |
| | head `7962920e0` | 1,365,484,961 | -23.73% | 1.6 M | 209,717,584 | 0.155 / 0.192 / 0.284 |
| `exprsimp` | base | 1,597,362,904 | | 3.5 M | 247,285,024 | 0.264 / 0.273 / 0.296 |
| | llvm | 1,510,843,988 | -5.42% | 16.4 M | 226,461,472 | 0.254 / 0.271 / 0.313 |
| | gap | 1,510,802,873 | -5.42% | 2.9 M | 226,461,472 | 0.260 / 0.277 / 0.304 |
| | head | 1,511,167,827 | -5.40% | 15.4 M | 226,461,472 | 0.258 / 0.336 / 0.382 |
| `startup` | base | 712,129 | | 6.6 K | 5,328 | 0.001 |
| | head | 711,035 | -0.15% | 10.3 K | 5,328 | 0.001 |

stdout md5 is identical across the four arms for each program. `exprsimp` allocates 8.42% fewer bytes at head. The `startup`
floor does not move (the difference is inside the spread; `llvm` +0.14% and `gap` +0.12% are the same noise). CPU seconds of
`bintrees` overlap between arms at this size (0.2 s programs on a shared box); the instruction and byte counts carry the claim.

### 2. The bintrees discrepancy ([results/bintrees_variants.txt](results/bintrees_variants.txt))

Same binaries, same box state, three harnesses:

| Harness | base | llvm `a1a46807b` | gap `f6ab5ac51` | head `7962920e0` | head vs base |
|---|---:|---:|---:|---:|---:|
| callgrind, `GC_MARKERS=1` | 1,819,399,915 | 1,379,296,579 | 1,379,297,906 | 1,379,298,055 | **-24.19%** |
| `perf stat`, `GC_MARKERS=1` (min of 5) | 1,790,414,776 | 1,365,478,191 | 1,365,472,631 | 1,365,484,961 | -23.73% |
| `perf stat`, no `GC_MARKERS` (2 runs) | 1,814,749,641 / 1,813,949,737 | 1,377,941,560 / 1,377,297,376 | 1,377,763,653 / 1,377,189,794 | 1,377,826,030 / 1,377,666,201 | -24.08% / -24.05% |

- `llvm`, `gap` and `head` are the same program to within 1.5 M instructions in every harness: no commit after S-static-llvm
  changed `bintrees` (callgrind: 1,379,296,579 / 1,379,297,906 / 1,379,298,055). S-static-gap's 1,410,697,006 is not
  reproduced by any harness here: the `gap` binary built from `f6ab5ac51` gives 1,377.2 M to 1,377.8 M without `GC_MARKERS`, the
  conditions under which S-static-llvm's 1,377,113,530 was taken, and that figure is matched. The cause of the one 1,410.7 M reading is not
  identified; the commits are excluded. Instruction counts depend on the collector's marker-thread configuration
  (head: 1,365.5 M with `GC_MARKERS=1`, 1,377.8 M unset, 1,376.1 M with 2 markers), and a 33 M difference is of that size, so a
  different environment for that run is the likely cause, but it was not tested.
- The ratio depends on the harness by 0.5 percentage points: the collector's marker work scales with collections, which fall
  with allocation, so the base arm carries more of it under `perf stat`. Callgrind is the deterministic, filed method of the
  baseline report and is the figure for the #5069 comment: **1,819,399,915 -> 1,379,298,055 instructions (-24.19%)**, and bytes
  allocated by the program halve exactly.
- Why `bintrees` moved: `make d` returns a static `Node Leaf Leaf` for `d == 0` and allocates one `Node` per call otherwise; the
  leaf cell was half of all allocations (probe: `mk` has 1 `mdk_alloc` site, was 2).

### 3. `check` workloads: cells and instructions

Instrumented compiler per arm (`histarm.py`; both arms carry the histogram hook, which inflates instruction counts; cells are
exact; [results/check_cells.txt](results/check_cells.txt)):

| Workload | Metric | base `4d0e0eeb9` | head `7962920e0` | Change |
|---|---|---:|---:|---:|
| `check compiler/frontend/lexer.mdk` | cells | 22,064,018 | 21,563,521 | **-2.268%** |
| | bytes requested (binned) | 670,719,533 | 661,048,914 | -1.44% |
| | instructions:u | 6,290,743,776 | 6,182,035,352 | -1.73% |
| `check compiler/driver/medaka_cli.mdk` | cells | 510,384,136 | 504,772,011 | -1.10% |
| | bytes requested (binned) | 16,667,204,258 | 16,573,233,858 | -0.56% |
| | instructions:u | 177,036,451,825 | 175,999,577,179 | -0.59% |

Un-instrumented `./medaka check`, `GC_MARKERS=1`, 3 repeats alternating ([results/check_uninstrumented.txt](results/check_uninstrumented.txt)):

| Workload | base instructions:u (3 runs) | head instructions:u (3 runs) | Change of medians | Task-clock ms, base / head (min) |
|---|---|---|---:|---|
| lexer | 3,622,220,692 / 3,622,189,301 / 3,625,155,374 | 3,460,278,873 / 3,460,235,305 / 3,460,324,809 | **-4.47%** | 984 / 851 |
| `medaka_cli.mdk` | 141,432,676,564 / 139,759,590,426 / 143,522,765,921 | 141,558,448,152 / 141,255,557,540 / 139,474,454,327 | -0.12% (inside a 2.7% spread) | 49,909 / 48,555 |

The lexer check loses more instructions than the cell count alone suggests (avoided cells also avoid collector work); the
`medaka_cli.mdk` check is dominated by typechecking and shows no instruction change outside its run-to-run spread, although it
allocates 1.1% fewer cells.

### 4. CLI self-build (`medaka build --keep-ir compiler/driver/medaka_cli.mdk`, each arm's own tree)

Full builds, 3 repeats alternating, `MEDAKA_NO_OBJ_CACHE=1`, emitter and clang behind timing wrappers
([results/cli_selfbuild_full.txt](results/cli_selfbuild_full.txt)); CPU = user + sys seconds. The box was loaded and CPU drifts
upward across the series in both arms, so only same-repeat pairs are comparable:

| Repeat | base emitter / clang / total | head emitter / clang / total |
|---|---|---|
| 1 | 87.58 / 183.22 / 271.56 | 87.51 / 198.47 / 286.72 |
| 2 | 94.02 / 208.73 / 303.43 | 104.29 / 225.16 / 330.67 |
| 3 | 118.31 / 205.28 / 324.84 | 104.89 / 223.10 / 328.73 |

| Quantity | base | head | Change |
|---|---:|---:|---:|
| LLVM text (`.ll` bytes) | 85,745,525 | 85,705,308 | -0.05% |
| final binary (bytes) | 13,688,120 | 14,018,600 | +2.41% (+330,480) |
| clang CPU, paired by repeat | 183.2 / 208.7 / 205.3 | 198.5 / 225.2 / 223.1 | +8.3% / +7.9% / +8.7% (reported, not gated) |

Emitter cost, the gated figure ([results/emitter_cpu.txt](results/emitter_cpu.txt)): each arm's own `medaka_emitter` over
its own CLI graph, clang a no-op, `GC_MARKERS=1`, 4 repeats alternating:

| Arm | CPU s (4 runs) | median | Instructions:u (4 runs, G) | median |
|---|---|---:|---|---:|
| base `4d0e0eeb9` | 91.20, 95.98, 87.25, 91.80 | 91.50 | 224.91, 240.58, 225.22, 226.98 | 226.10 |
| head `7962920e0` | 88.78, 90.89, 97.77, 95.53 | 93.21 | 226.94, 228.81, 222.44, 226.50 | 226.72 |
| change | | **+1.9%** | | **+0.27%** (min -1.10%, mean -1.4%) |

The contract gate is "emitter CPU within +1% of base". The CPU point estimate is +1.8% to +1.9% (median, mean and min agree),
above the line; the spread between runs of one arm is 9.5% (87.25 to 95.98 s) and the instruction medians differ by 0.27%. The
measurement can neither show the gate met nor show it missed. The head arm also compiles a larger graph (the sprint added
`core_opt_static.mdk` and its arms, about 690 source lines). S-static-mark measured 48.35 s against 48.34 s on the
`llvm_emit_modules_main` entry with the pass alone.

### 5. Wasm ([results/wasm.txt](results/wasm.txt))

| Quantity | base `4d0e0eeb9` | head `7962920e0` | Change |
|---|---:|---:|---:|
| playground module (`playground_main.mdk`, raw, name section kept), bytes | 8,855,003 | 8,999,296 | +1.63% (+144,293) |
| `bintrees` Wasm module, bytes | 6,200 | 6,209 | +9 |
| `bintrees` Wasm under node 24, CPU s (5 runs) | 0.70 0.71 0.69 0.65 0.78 (min 0.65, median 0.70) | 0.40 0.37 0.36 0.42 0.45 (min 0.36, median 0.40) | -45% min, -43% median |

Both arms print the same integer (13107100). S-static-wasm's own figures were 8,874,623 -> 8,999,887 bytes and 0.45 -> 0.28 s
(different build, different base); the direction and size agree.

### 6. What remains allocating, and per-function allocation sites

All-constant `mdk_alloc` sites in the CLI's LLVM (`constsites.py`; [results/constsites_base.txt](results/constsites_base.txt),
[results/constsites_head.txt](results/constsites_head.txt)):

| Arm | `mdk_alloc` sites | all-constant sites |
|---|---:|---:|
| base `4d0e0eeb9` | 36,240 | 4,144 |
| gap `f6ab5ac51` (re-measured) | 32,217 | 69 |
| head `7962920e0` | 32,221 | 69 |
| prototype (survey) | 32,751 | 693 |

S-static-gap's report gave 154 for its tree; a fresh build of `f6ab5ac51` here gives 69, the same as head. The criterion is "0, or
each remaining site listed with the out-row that explains it". The 69, by function:

| Family | Sites | Out-row |
|---|---:|---|
| `Parser (x => ...)`: a constructor whose argument is a closed lambda's constant closure cell, in module initialisers (`mdk.init.frontend.parser` 47, `mdk.init.frontend.parse_engine` 7; header word 1271310319616) | 54 | closed lambda as a constructor argument (S-static-gap family D, not marked: a lambda body may hold `CStatic` roots and the marker forbids nesting) |
| `tools.gate_pack.budgetPoleFloorLines`: `[a, b, c, tok, "\n"]` consed onto `[]`, where `tok` is a let-bound local | 4 | a constant run between computed elements is neither prefix nor suffix, so `markSuffix` does not take it |
| `frontend.ast.fixedWidthMask`: `Some 4294967295` | 1 | Int >= 2^30 (recorded predicate exclusion) |
| `eval.externBindings` | 7 | not attributed |
| single sites: `llvm_emit.externEmitter`, `check_policy.runPlugin`, one generated lambda | 3 | not attributed |

So the "each listed with its out-row" half of criterion 4 holds for 59 of 69 sites; 10 are listed by function and not attributed.
Criterion 4's "0" is not reached.

Per-function `mdk_alloc` call sites (`perfn_alloc.py`; every `call ptr @mdk_alloc` and `@mdk_alloc_atomic`; defines keyed by
symbol with trailing digits stripped, summed per key):

- Same source graph, two emitters (head's `medaka` front end and Core passes; the emitter built from head's tree with
  `compiler/backend/llvm_emit.mdk` replaced by its S-static-mark version `4bab63099`, which treats `CStatic` as transparent,
  against head's emitter): 28,743 defines in both; **0 keys with more sites, 642 with fewer; total 35,902 -> 32,357**
  ([results/perfn_alloc_same_source.txt](results/perfn_alloc_same_source.txt)). This isolates the emitter change and is the
  criterion 4 check.
- Base against head, each on its own source graph ([results/perfn_alloc_cross_source.txt](results/perfn_alloc_cross_source.txt)):
  total 36,376 -> 32,357; 795 keys fall; 28 keys rise by 1 to 8 sites, 25 of which do not exist in base. All 28 are in modules
  the sprint edited (`core_ir_lower`, `core_ir`, `core_walk`, `core_lint`, `core_opt_lift`, `core_opt_static`, `extern_lower`,
  `wasm_emit`, `wasm_names`, `llvm_emit`): the new `CStatic` arm of a walker allocates one node. This is source growth, not an
  emitter effect.

### 7. The #4411 pool and `allDiagCodes`

`global_rhs_count.sh` ([results/global_rhs_head.txt](results/global_rhs_head.txt)): on the head CLI graph the `mark-static-data`
dump holds 3,803 `CStatic` roots (none nested). Zero-parameter bindings whose whole right-hand side is one `CStatic` root:
**147** (86 lists, 17 records, 43 constructor applications, 1 tuple). The spike counted 147 fully static allocating global
right-hand sides on the cut graph (87 list, 16 record, 43 constructor, 1 tuple). All 147 are now `internal constant` data and
the module initialiser only stores their address; what #4411 would change is that store, which is outside this sprint.

`allDiagCodes` (#4982) is not reachable from the CLI graph (no symbol for it in `medaka_cli.ll`; references exist only in
`diag_codes_test.mdk`). Compiled from a probe that uses it (`import support.diag_codes.{allDiagCodes}`; `length allDiagCodes` is
202), head's Core is `(CBind "...diag_codes__allDiagCodes" (CClause () (CStatic (CList ...))))` and the LLVM is a chain of
`internal constant` cons cells (`@mdk.gen.dictcell...201 = internal constant [3 x i64] ...`); `mdk.init.<diag_codes>` holds one
`store` of that address and no `mdk_alloc`. So it is emitted as constant data, and is a #4411 pool member only through the store.

### 8. Architecture census ([results/arch_census.diff](results/arch_census.diff), [results/arch_census_base_vs_head.diff](results/arch_census_base_vs_head.diff))

`make arch-census` at head against `arch-census-at-cut.txt` (taken at `5e929da97`, before `main` moved to `4d0e0eeb9`)
mixes the sprint with that movement of `main`. Against the base arm (`4d0e0eeb9`), the sprint's own delta: 703 -> 705 tracked
`.mdk` files, 406,432 -> 407,103 lines (+671); `compiler/backend/llvm_emit.mdk` 14,402 -> 14,431 (+29), `wasm_emit.mdk`
10,905 -> 10,966 (+61), `core_ir_lower.mdk` 3,931 -> 3,941 (+10); `compiler/ir` 35 -> 37 files, 18,066 -> 18,616 lines
(`core_opt_static.mdk` and its test). Against the cut file, `llvm_emit.mdk` reads 14,520 -> 14,431 (-89), which is `main`'s
change between `5e929da97` and `4d0e0eeb9`, not the sprint's.

### 9. Predicate decisions (recorded in the sprint's NOTES.md; not reopened)

Out: Float literals; negative Int/Float (`CUnOp "-"` over a literal); Int >= 2^30; negative I64; `CArray`; `Ref`; a literal at a
polymorphic (non-ground) type; a local read; a call; a closed lambda as a constructor argument. In: Int with |n| < 2^30, Char, Unit,
String (Wasm: `array.new_fixed` up to 256 bytes, longer falls back), positive U64/I64, nullary constructors, saturated constructor
applications (by `declaredCtorArity`), `CTuple`, non-empty `CList`, `::`, `CRecord`; after S-static-gap also `True`/`False`,
bare references to top-level functions with at least one parameter, and the constant suffix of a list with a computed element.
Lone leaves are never marked.

## Evidence and validation

Outputs: [results/](results/). Scripts (all in this directory): `bench_arms.py`, `callgrind_arms.sh`, `cells_arms.sh`,
`check_arms.sh`, `cli_build.sh`, `emitter_cpu.sh`, `emit_ir_with.sh`, `perfn_alloc.py`, `global_rhs_count.sh`, `wasm_arms.sh`.
Survey scripts used from [../2026-11-11-core-pass-ceilings.huvSpf/](../2026-11-11-core-pass-ceilings.huvSpf/): `histarm.py`,
`constsites.py`. Correctness of each arm: identical stdout md5 for all benchmark programs across all arms and identical Wasm
output. The `check` outputs were not diffed between arms. The engine matrix (`test/engine_fixtures/static_*.mdk`) and the gates
are the slices' and the end-of-sprint review's work, not rerun here.

Machine-local, not durable: the four arm checkouts, the alternate emitter, the kept IR and Core dumps, under a scratch
directory; the box is shared and was loaded during the series.

Reproduce, from a repository root at `7962920e0` with `$S` a fresh `mktemp -d` (every command below was run once, in this form,
for this report):

```sh
R=$PWD; P=$R/archive/perf/2026-11-11-static-data.s7Kq2d; S=$(mktemp -d); export MEDAKA_CODEGEN_JOBS=4
nice -n 10 make medaka                                                          # head arm = $R
for a in base:4d0e0eeb9cd2a785f8082586a0a74a778ba0d4d5 llvm:a1a46807b gap:f6ab5ac51; do
  git worktree add --detach $S/${a%%:*} ${a##*:}; nice -n 10 make -C $S/${a%%:*} medaka; done
python3 $P/bench_arms.py --work $S/bench --bench $R/archive/perf/2026-11-10-ocaml-haskell-baseline.1uUYEL/mdk \
  --arm base=$S/base --arm llvm=$S/llvm --arm gap=$S/gap --arm head=$R --names bintrees,exprsimp,startup --repeats 5
sh $P/callgrind_arms.sh $S/bench bintrees base llvm gap head
sh $P/cells_arms.sh $R/archive/perf/2026-11-11-core-pass-ceilings.huvSpf $S/cells base=$S/base head=$R
sh $P/check_arms.sh 3 base=$S/base head=$R
for i in 1 2 3; do sh $P/cli_build.sh $S/base $S/cli/base.$i; sh $P/cli_build.sh $R $S/cli/head.$i; done
sh $P/emitter_cpu.sh $S/emit 4 base=$S/base head=$R
sh $P/global_rhs_count.sh $R $S/rhs_head
sh $P/wasm_arms.sh $S/wasm base=$S/base head=$R
python3 $R/archive/perf/2026-11-11-core-pass-ceilings.huvSpf/constsites.py $S/cli/head.1/medaka_cli.ll
# same-source per-function comparison: an alternate tree whose emitter treats CStatic as transparent
git worktree add --detach $S/alt 7962920e0687331cb6542fcf243487fd0bf17e3c
git -C $S/alt checkout 4bab63099 -- compiler/backend/llvm_emit.mdk; nice -n 10 make -C $S/alt medaka
sh $P/emit_ir_with.sh $R $S/alt/medaka_emitter $S/ir_transparent
python3 $P/perfn_alloc.py $S/ir_transparent/medaka_cli.ll $S/cli/head.1/medaka_cli.ll
```

## Limits and follow-up

- One shared box with other sessions building during the series: emitter CPU of the CLI self-build varies 87 to 118 s for one
  binary. The +1% emitter gate can not be decided at that noise; a quiet-box rerun, or callgrind on the emitter, would.
  Emitter instruction counts vary 224.9 to 240.6 G for one binary even with `GC_MARKERS=1`.
- The `bintrees` instruction ratio depends on the harness by 0.5 percentage points, and the 24% bar is met or missed by that
  margin. One earlier reading (S-static-gap, 1,410,697,006) is not reproduced and not explained.
- 10 remaining all-constant sites (7 in `eval.externBindings`, 3 single) are not attributed to an out-row.
- Only the CLI, `bintrees`, `exprsimp` and `startup` were measured; the other twelve baseline programs were not rerun.
- Wasm module sizes are raw (name section kept), not the stripped, `wasm-opt`ed module the site ships.
- Follow-ups not done here: the closed-lambda constructor family (54 sites, parser combinators), a constant run between computed
  list elements, Float and negative literals, Int >= 2^30, and #4411 (the initialiser store).
