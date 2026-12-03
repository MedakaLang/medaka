# First-use startup and verified library bodies

The four-import program saved 60.2 million user instructions (8.0%) when an experimental compiler omitted most bodies in verified libraries before desugaring. The medians fell from 179 to 154 ms on CPU 8 and from 163 to 144 ms on CPU 10. Both exceed the 100 ms first-use target. A valid async entry and a valid stdlib test sibling each failed under the experiment. Keep the existing behavior for both. [CPU 8 samples](cpu8.tsv) · [CPU 10 samples](cpu10.tsv)

| Four-import startup | Original bodies | Omit after desugaring | Omit before desugaring |
|---|---:|---:|---:|
| CPU 8, median ms | 179.19 | 167.70 | 154.44 |
| CPU 10, median ms | 162.65 | 151.50 | 144.16 |
| CPU 8, million user instructions | 751.52 | 722.41 | 691.31 |
| CPU 10, million user instructions | 751.59 | 722.41 | 691.30 |

All three modes use the same executable. Each fresh process starts with one collector marker and a 256 MiB initial heap. Per CPU, the harness randomizes nine elapsed-time rounds and three separate rounds of hardware counters. The installed CLI supplies the reference stdout, stderr, status and link report. End-to-end SQLite parser time ranged from 1.19 to 1.33 s across the six combinations. Omitting bodies before desugaring reduced its instruction count by 1.4%. [Measurement driver](measure.py.txt)

## Where the bodies matter

The experiment asks the ordinary interface loader which stdlib modules it verified. For those modules it replaces function, implementation method, test and property bodies with an integer literal. The two execution-wrapper pins and all user modules retain their original code. A full-lowering fallback reads the original source again from the already loaded declarations. Both omission modes passed the million-byte parser, SQLite query, 137 SQL parser cases, gzip decompression and self-hosted typechecker workloads. [Experimental source transformation](probe.py.txt)

A verified interface can still lack information the current invocation needs. The async entry needs the scheduler's invocation view, and a stdlib test sibling needs its subject's private bindings. In both cases the typechecker selects the live body. The released compiler ran the async program and printed `start`, `[1, 2, 3]` and `46`. Both experiments rejected it with spurious type errors. A sibling that printed `Some 4` on the release failed similarly. The full-body control matched the release on both. This pins the decision at which a future optimization must retain access to the actual body. [Controls](controls.py.txt) · [Typechecker decision](../../../compiler/types/serve_policy.mdk)

The same controls compared closed VM execution, the evaluator, JSON reporting, disabled interfaces, a missing direct or transitive interface, a damaged transitive interface in ordinary and strict modes, and restoration of the original file. Each matched the installed CLI, including its diagnostics and route. The two failures above occur with fresh interfaces.

## Reproduction

Use rehearsal commit `5894db23bd61501f4d1c8750364dbfb11ffe0e47` and an extracted distribution built from its compiler sources. The measured installation had 60 module interfaces. Its CLI SHA-256 was `edb83fb4b29d94b18977fb5fb992313c75a8481089277975aa44449fe4ce670e`. Copy the checkout's compiler directory to a scratch directory as `$WORK/compiler`. Build the probe against the distribution's native package using the producer checkout's compiler fingerprint. The worker's LLVM optimization settings differ from the distributed CLI, so compare timings within the worker. [Package script](../2026-12-02-validated-vm-replay.KO5AQFTP/package.py.txt) · [Link script](../2026-12-03-observed-bytecode-inputs.9zhYM4wP/link.py.txt)

~~~sh
python3 probe.py.txt "$WORK"
"$CHECKOUT/medaka" build --allow-internal --keep-ir "$WORK/compiler/entries/first_source_run.mdk" -o "$WORK/worker-unlinked"
python3 package.py.txt "$INSTALL" "$WORK"
python3 link.py.txt "$WORK" "$INSTALL" "$CHECKOUT" worker
python3 controls.py.txt "$CHECKOUT" "$INSTALL" "$WORK/observed-worker" "$SCRATCH"
taskset -c 8 python3 measure.py.txt "$CHECKOUT" "$INSTALL" "$WORK/observed-worker" "$SCRATCH" measure
taskset -c 10 python3 measure.py.txt "$CHECKOUT" "$INSTALL" "$WORK/observed-worker" "$SCRATCH" measure
~~~

## Cost of loading the prelude

A separate worker used the unmodified run driver and a fresh process for every observation. One mode loaded the installed runtime and core declarations, facts and elaborated trees before timing an entry the process had never seen. Another ran a separate empty program first. A fourth ran an unrelated program with the same four imports. Each target executed once, on the linked route, with the installed command's output. [Worker](prelude.mdk.txt) · [Benchmark](prelude-measure.py.txt)

| Work done before timing the target | Four-import target, CPU 8 / 10 ms | Fibonacci 25, CPU 8 / 10 ms |
|---|---:|---:|
| None | 156.99 / 148.16 | 56.24 / 53.19 |
| Load the installed prelude | 137.41 / 126.55 | 40.43 / 38.88 |
| Run a separate empty program | 134.51 / 120.75 | 37.44 / 36.96 |
| Run another program with the four imports | 146.58 / 133.07 | 38.73 / 34.76 |

Loading the prelude ahead of the four-import program reduced its measured allocation from 154.72 to 137.24 MB. The complete process, including that preparation, took 173.08 / 159.05 ms on CPUs 8 / 10, compared with 173.88 / 164.69 ms when starting cold. Those nine-round medians measure how much work a shipped library environment would need to remove. The process also repeated the ordinary file and package checks. [CPU 8 samples](prelude-cpu8.tsv) · [CPU 10 samples](prelude-cpu10.tsv)

To reproduce, use a fresh copy of the original compiler directory and copy the worker to `$WORK/compiler/entries/first_source_run.mdk`. Repeat the build, package and link commands above. Run `prelude-measure.py.txt` with the checkout, distribution, linked worker, scratch directory and nine rounds, pinned to each measured CPU.
