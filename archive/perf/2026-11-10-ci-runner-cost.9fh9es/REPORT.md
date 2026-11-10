# Aggregate CI runner cost

**Status:** First hosted improvement measured; 20% goal not yet reached.
**Date:** 2026-11-10 UTC.
**Sources:** baseline checkout `bcccf751176ef095843dc92d78d6117526687dcc`;
the completed optimization's full run used
`259f7c2a9133b6e186123706ada19f8de064642c`.

## Baseline

The objective is at least 20% less aggregate runner execution time than
9,962 seconds: at most 7,969 seconds per comparable full CI run. Runner queue
waits are excluded; setup, build, test, and artifact steps remain included.
Adding runners or moving unchanged work to a different workflow is not a saving.

[PR #5043](https://github.com/MedakaLang/medaka/pull/5043) reported a 29.1%
execution critical-path improvement but only 1.7% aggregate runner savings.
The Actions API's job start/end timestamps independently reproduce its final
aggregate. [jobs.json](jobs.json) retains every job, including the small jobs.

| Run | Event | Jobs | Sum of job durations |
|---|---|---:|---:|
| [42714487240](https://github.com/MedakaLang/medaka/actions/runs/42714487240) | workflow_dispatch | 23 | 9,962 s |
| [42735450549](https://github.com/MedakaLang/medaka/actions/runs/42735450549) | merge_group | 23 | 9,804 s |

The merge-group run spent 4,968 s in the eight differential jobs, 2,613 s in
in-language jobs, 1,036 s in compiler soundness, 485 s in Wasm, and 702 s
elsewhere. Its timing artifacts contain 183 gate names with 8,259.83 s of
individual elapsed times. Gate durations overlap within each runner; that sum
is not aggregate runner time and must not be substituted for the job metric.

The two runs are corroboration, not repeated samples of an identical revision.
Future comparisons must account for coverage, cache conditions, and concurrent
changes, including the independently developed partition cache in PR #5049.

## Preliminary local experiments

The host is shared. These are single observations used to choose experiments,
not confidence estimates or CI speedup claims. The compiler and emitter were
built in this checkout. Each command ran `medaka test --native` on
`compiler/types/tc_unify_test.mdk`, with `MEDAKA_STRICT=1`, `MEDAKA_PERF=1`,
`MEDAKA_TEST_JOBS=1`, and `GC_INITIAL_HEAP_SIZE=2147483648`.

| Probe settings | Elapsed s | User s | System s | Emitter s | Clang s |
|---|---:|---:|---:|---:|---:|
| Default `-O0` | 21.18 | 19.29 | 2.84 | 7.08 | 1.06 |
| `MEDAKA_TEST_CLANG_OPT=-O1` | 27.71 | 25.62 | 3.21 | 7.73 | 6.42 |
| `-O0`, `GC_MARKERS=1` | 22.82 | 19.24 | 3.13 | 8.05 | 1.19 |

Increasing the disposable probe's optimization level lost on this workload.
Changing its marker count showed no useful CPU reduction. Neither warrants a
default change from these measurements. Native probes and the long-lived shared
oracle have different build/execution tradeoffs; the latter is the next trial.

A DWARF perf sample of emitter self-emission identified typechecking, allocation,
and LLVM physical-output scanning as costs. The recording lost 471 samples and
is only directional evidence. The user subsequently approved a bounded optimization of that LLVM audit
scanner. No general language change is included. Subsequent instruction measurements use
bounded Valgrind workloads.

## Shared-oracle optimization trial

The unchanged multicall source was built with `ORACLE_OPT=-O0` and `-O2`,
using `FORCE=1 JOBS=1 sh test/build_oracles.sh --build-multicall`.
The optimized build's linker was limited to two workers with a local CC wrapper.
Both binaries use the same source revision, emitter, fixtures, and runtime.
The optimized build cost 223.43 s elapsed and 223.80 CPU-s on this shared host;
the first build did not collect a comparable CPU total. That extra build cost
must be included in hosted validation.

Eight fixed engine fixtures ran through `eval_autoprint_main` three times per
arm, reversing arm order in the second repetition. Every exit status, stdout,
and stderr matched across arms and repeats. The fixture list and individual
observations are in [oracle-opt-trial.json](oracle-opt-trial.json); the local
measurement driver is [oracle-opt-trial.py](oracle-opt-trial.py).

| Metric | `-O0` | `-O2` | Reduction |
|---|---:|---:|---:|
| CPU-s, all 24 runs | 2.751 | 2.003 | 27.2% |
| Elapsed s, all 24 runs | 2.808 | 2.048 | 27.0% |
| Callgrind Ir, `list_ops.mdk` | 806,575,156 | 468,351,564 | 41.9% |

Callgrind measured the complete oracle invocation with `GC_MARKERS=1` and a
2 GiB initial heap, using the same argv as the corresponding fixture row.
Its stdout matched between arms. These results establish cheaper oracle
execution on these inputs; they do not establish a whole-CI saving.

## Implementation under validation

The multicall adds the three Wasm entry points and the playground entry point,
each delegating to the same exported entry function as its standalone binary.
CI builds that shared executable with `ORACLE_OPT=-O2`. Differential shards,
the Wasm job, and compiler soundness download the same artifact. Standalone
profiling oracles and native test probes retain their existing optimization.

The single-traversal gate uses the supplied entry binaries when CI explicitly
sets `ORACLE_MULTICALL_PROVIDED=1`; absent files fail instead of falling back.
Without that contract, local execution retains standalone compilation. Every
assertion, fixture, native/Wasm comparison, and repeated-emission check remains.
The cost model charges no per-shard Wasm build when multicall supplies it;
the existing standalone cost test and a new shared-cost regression both pass.

The derived schedule still contains 183 differential gates. Reachability checks
report 222/224 registry entries with the same two existing exceptions and zero
unreachable entries. CI generation and fail-safe job guards pass. The gate
command sibling suite passes 49/49 tests. Only `gate_pack.mdk` belongs to the
compiler snapshot corpus; entry modules are outside its eight directories.
Its desugar/mark snapshot was refreshed after the fresh compiler build.

The expanded optimized oracle built in 240.55 s elapsed, 241.11 CPU-s, with
6.5 GB peak RSS and the same two-worker linker cap. Saved standalone binaries
from the baseline matched it on 125 raw/typed/modules/playground cases, including
repeated-emission state modes and failures: identical exit, stdout, and stderr.
[route-comparison.json](route-comparison.json) records arguments and hashes.
The original evaluator fixtures also remained identical after adding the new
imports: 3.314 CPU-s baseline versus 2.424 CPU-s candidate over 24 invocations
each ([expanded-eval-trial.json](expanded-eval-trial.json)).

Two diagnostics-oracle comparisons also matched all three channels. Checking
`lex_main.mdk` used 1.542 versus 1.128 CPU-s; `wasm_emit_modules_main.mdk`
used 32.119 versus 23.213 CPU-s (O0 versus O2). These use the unchanged-source
oracle builds, isolating optimization from the additional dispatch routes;
[diagnostics-opt-trial.json](diagnostics-opt-trial.json) contains observations.

With the supplied-oracle contract enabled, the native single-traversal gate
passed 7/7 tests and TMC parity passed 1/1. These retained the runtime, ABI,
first-trap, known-refusal, missing-executable, helper-manifest, and helper-census
assertions. Full-suite and snapshot-suite execution is delegated to hosted CI
under the shared-host policy; the changed cost-model snapshot was reviewed.

## First hosted result

[Full run 42743620677](https://github.com/MedakaLang/medaka/actions/runs/42743620677)
at `ccaf4f8e66ce4bd8647e2c820574c96a2b787724` ran all 183 differential gates.
Its only failure was the exact child-reaping assertion already documented in
issue #4969. Retrying that shard passed. The successful job set totals **8,971 s**,
**9.9% below** the 9,962 s baseline. Including the failed 352 s shard attempt,
the workflow actually consumed **9,323 s**, only **6.4% below** baseline.
[first-hosted-run.json](first-hosted-run.json) preserves the accounting.

The shared-oracle producer built from scratch in both compared runs: baseline
98 s for its build step, candidate producer job 234 s including setup/upload.
No cache hit is counted as an oracle optimization. In-language jobs and the
compiler build varied despite receiving no relevant algorithm change; one
hosted sample does not establish a precise recurring percentage. The 20% goal
remains open and this branch has not yet landed.

The MCP harness fix under validation waits up to two seconds for an already
terminated child to disappear or become a zombie, retaining a live-child
negative control. Its replacement artifact is a copy of the installed ELF
with an inert trailer, whose changed digest is asserted; stale-digest rejection,
successful replacement, workspace separation, and semantic delegation remain
checked. This removes a whole compiler rebuild from a lifecycle test. It no
longer tests rebuilding the compiler inside that lifecycle scenario; compiler
build, cold bootstrap, and fixpoint gates retain that responsibility.

A further six-fixture trial of compiler-produced runtime/prelude object reuse
matched program outputs but did not reduce build CPU time, so no edge-corpus
change was made from it.

## LLVM audit scanner trial

The scanner now reads compact `ByteBlock` storage, reuses punctuation strings,
and checks prefixes without making substrings. One traversal attributes origins
and collects coverage/reference defects, avoiding a rebuilt token list. Separate
defect accumulators preserve the previous diagnostic order. Inventory still
runs before reporting use defects, and receipt origins retain precedence.

The sibling suite passes 30/30, including a new two-function diagnostic-origin
and ordering regression. In an isolated compiler-source copy, that test passed
unchanged and failed separately when enclosing origins were discarded and when
coverage defects were dropped; [scanner-mutations.json](scanner-mutations.json)
records those controls. The full targeted LLVM coverage, symbol, symbol-name,
and preamble suites passed 54/54. Both isolated benchmark arms were built by the same
saved baseline emitter with production ThinLTO and `-O2`. The successful
receipt workload allocates **40,242,400 → 19,101,808 bytes** and executes
**158,748,529 → 94,410,052 instructions** (52.5% and 40.5% reductions).
Both arms accept the input and return 300,037 bytes of stripped text.
[scanner-isolated.json](scanner-isolated.json) records the measurements and
[scanner-receipts-probe.mdk.txt](scanner-receipts-probe.mdk.txt) retains the probe.
The probe imports the compiler through a local project dependency; allocation
counts bracket `finishCheckedText`, while Callgrind counts the whole process.
These are focused measurements, not whole-compiler or hosted CI savings.

An earlier 12,000-line unregistered-IR workload exercised only the rejection
path. Before traversal fusion, compact storage and string changes reduced its
allocation 18.0% and instructions 7.8% with ThinLTO. Without LTO, compact storage
alone increased instructions, so a nonproduction link would have misled this
experiment. After two forced rebuilds, 89 module fixtures all produced identical exit
status, emitted bytes, and stderr against the saved baseline emitter. Aggregate
CPU for this single alternating-order sample was 18.770 s baseline versus
17.031 s candidate (9.3% lower). Each invocation used one GC marker and a 2 GiB
initial heap. [scanner-emitter-comparison.json](scanner-emitter-comparison.json)
contains every result; [scanner-emitter-comparison.py](scanner-emitter-comparison.py)
is the reproduction driver. The cold-seed self-compilation gate passed C3a and C3b byte-for-byte. It used
213.21 CPU-s / 213.69 elapsed with one GC marker and a 2 GiB initial heap.
Its candidate run overlapped a bounded sibling-test run, so this is a validation
observation rather than a paired fixpoint speedup claim.

The MCP lifecycle gate passed twice locally; its timed run used 78.55 s elapsed
and 19.09 CPU-s. Its nine Python protocol tests include live-child rejection
and terminated-child acceptance. Hosted validation remains necessary.

## Rejected fixpoint optimization

Applying clang `-O1` to the intermediate fixpoint executables passed both C3a
and C3b, but cost 332.62 CPU-s / 333.34 elapsed versus default `-O0` at
265.47 CPU-s / 266.01 elapsed. The four links grew from approximately 4–5 s
each to 37–40 s each, outweighing faster emission. No fixpoint optimization
flag was changed.

## Combined scanner and harness hosted result

[Full run 42760155931](https://github.com/MedakaLang/medaka/actions/runs/42760155931)
at `728d296c1d1675cfb0c2321b7951d51dba224fc4` passed all 23 jobs and all
183 distinct differential gates without a retry. Aggregate execution was
**8,764 s (146m04s), 12.0% below baseline**. The 20% target is still unmet.
[scanner-hosted-run.json](scanner-hosted-run.json) retains every job and step,
plus all gate timings. The shared oracle was rebuilt, not restored: its build
step took 210 s, and the entire producer job took 306 s.

The three in-language shards used 2,104 s versus baseline 2,348 s (10.4% lower).
Compiler soundness used 574 s versus 794 s. All assertions and routes remain;
these are single hosted observations, not repeated-sample confidence estimates.

Two differential setup steps took 279 s and 233 s. The former's apt log records
26.8 MB fetched in 4m17s, including a retried optional `libbabeltrace1` download
pulled in by Valgrind's recommended GDB package. The test steps themselves took
708 s and 591 s. Queue waits were substantial but excluded from all totals.

## Shared package downloads under validation

The build job now downloads the shard package set once into a run-local apt
archive and shares it with the downstream jobs. Each consumer still updates
its package indexes and performs a normal apt install, selecting current
versions and fetching any missing archive. The existing compiler toolchain
fingerprint checks remain. This is an archive of package downloads within one
workflow, not a cross-run installed-toolchain cache; producer download and
upload time counts in the aggregate. Cold seed-health stays independent.

Installations omit optional recommended packages, including GDB, which no
repository test or script invokes. Valgrind, its libc debug dependency,
Callgrind annotation tools, and all explicitly requested tools remain installed.
Local checks exercised producer, consumer, and standalone shell paths with a
mock package manager, including a cache path containing spaces; these check
command wiring, not real package installation. CI guard and coverage gates
passed, and all eight consuming job definitions transitively depend on the
producer. [Full run 42764790125](https://github.com/MedakaLang/medaka/actions/runs/42764790125)
at `ce229d80c5c64e46dfba03cfdbd34cfb7f157c6a` passed all 23 jobs and 183 gates
without retries. Its aggregate was **8,532 s (142m12s), 14.4% below baseline**;
[packages-hosted-run.json](packages-hosted-run.json) contains the complete accounting.
The producer fetched 22.1 MB in one second and uploaded a 22,069,278-byte
artifact. A consumer reported `Need to get 0 B/266 kB of archives` and passed
compiler provenance validation. The new action hash invalidated the ThinLTO
cache: this run's compiler build was cold (340 s total), whereas the baseline
restored a cache (196 s total). The oracle was rebuilt from source. These cache
conditions and the variation across test-job timings limit precision; the
20% target remains unmet.

## Reusing the independent seed bootstrap under validation

`seed-health` and `build` previously both called `bootstrap_from_seed.sh` on
identical seed and source bytes. `seed-health` retains its independent cold
bootstrap and now supplies that successful starting emitter to `build`.
The consumer verifies the revision, seed hash, and emitter hash, and refuses
transported source/toolchain stamps. The ordinary build still reconstructs
both the current emitter and CLI. The separate self-compilation fixpoint is
unchanged and retains its own bootstrap chain and byte comparisons.

A fresh local cold bootstrap passed in 117.22 s elapsed / 116.92 CPU-s.
Executing the workflow artifact handlers in a scratch checkout accepted the
intact result and rejected, separately, a wrong revision, changed seed bytes,
changed emitter bytes, a source stamp, and a toolchain stamp. Restoring the
original inputs passed again. CI guard and coverage checks passed.

[Full run 42768559175](https://github.com/MedakaLang/medaka/actions/runs/42768559175)
at `8c7a6e9feadb3f7c8b271ee465298e587fb5dbc3` passed all 23 jobs and 183
distinct gates without retries. It used **8,878 s (147m58s), 10.9% below
baseline**. [seed-reuse-hosted-run.json](seed-reuse-hosted-run.json) records
every job and gate. Both this run and the baseline restored warm ThinLTO
intermediates and rebuilt the oracle. The build log confirms validated seed
artifact reuse followed by both current-source rebuild stages; the build job
took 174 s versus baseline 196 s.

The latest total is worse than the previous 8,532 s observation despite removing
duplicate work. In-language jobs alone varied from 2,104 s through 2,328 s to
2,485 s across the three successful runs, without another test/compiler source
change between the last two. These observations establish passing full runs
with lower aggregate cost, not a precise recurring saving or a 20% result.

## Further rejected trials

Relinking identical multicall IR at `-O3` cost 203.44 CPU-s versus 178.21 at
`-O2`. Eight evaluator fixtures repeated three times matched on status, stdout,
and stderr, but consumed 2.913 versus 2.896 CPU-s. Callgrind's `list_ops` count
fell only from 434,568,187 to 429,004,181 instructions (1.3%). Retain `-O2`.
The evaluator timing overlapped a bounded link, so instruction counts are the
stronger evidence; neither result justifies the extra link cost.

A scratch scanner experiment reused common word tokens as well as punctuation.
It reduced instructions by 5.4% on a synthetic store-heavy input but did not
improve the receipt-heavy input. It was not applied without evidence of a
meaningful whole-compiler benefit.

Reprofiling `tc_unify_test.mdk` gave 22.76 s elapsed, 22.68 CPU-s, including
4.54 s for the original-module typecheck and 7.61 s for probe emission. The
original-module pass also supplies property planning and preserves a verdict
independent of generated probe declarations. No shortcut was applied.

## Reproduction and outstanding work

Job data: `gh run view RUN --json jobs`; sum each job's `completedAt - startedAt`.
Gate data: `gh run download 42735450549 --pattern 'gate-timings-*'`.
Machine-local logs for the preliminary trials are `/tmp/medaka-unify-*.perf`
and `/tmp/medaka-unify-*.out`; they are not durable repository artifacts.

Still required: land through the merge queue. The self-imposed 20% stretch
target remains unmet; the latest measured saving is 10.9%.
