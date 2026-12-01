# Interpreter startup on the shared Debian build machine

For a fresh process running a source file that prints `hi`, OCaml 5.3.0 took 33 ms, Medaka’s VM took 58 ms, and GHCi 9.6.6 took 149 ms. With list, array, map and set imported, the same programs took 38, 118 and 152 ms. The difference between the two Medaka workloads was 60 ms. For this comparison, loading a small group of dependencies cost about as much as the entire hello-world invocation.

| Workload | GHCi 9.6.6 | OCaml 5.3.0 | Medaka VM |
|:---|---:|---:|---:|
| Interactive process to first evaluated output | 106.7 [101.9–117.8] | 31.6 [30.5–36.9] | — |
| Source hello, through process exit | 149.0 [136.7–161.3] | 33.3 [31.7–36.9] | 58.0 [56.0–64.9] |
| Source hello with four library imports, through exit | 151.9 [145.8–158.6] | 37.7 [35.9–46.1] | 118.2 [111.7–124.5] |

Values are milliseconds, median [25th–75th percentile]. Medaka’s [startup fixture](../../../test/stage_count_fixtures/startup4.mdk) imports fs, regex, json and map. It took **197.3 [190.8–210.1] ms** in the same measurement. Executing OCaml bytecode prebuilt with `ocamlc` took 3.2 [2.9–3.5] ms. Compilation happened before that timing. The three languages use different implementations of the four libraries.

## Reproduction

Use an installed Medaka tree with the CLI from GitLab revision `39097f1485a61d575d48624e62c71187294ef7a2`, its runtime and standard library, and 59 compiled interfaces. With the three interpreters and `ocamlc` on PATH, run the [benchmark](benchmark.py.txt) from a checkout.

```sh
taskset -c 7 python3 path/to/benchmark.py.txt /path/to/installation test/stage_count_fixtures/startup4.mdk /var/tmp
```

The benchmark writes the source fixtures and starts each command once per round in seeded random order. Two warmup rounds precede the 31 measured rounds. Each sample starts a new process on CPU 7. Filesystem caches stay warm and the runtimes use their default garbage collector settings. GHCi and OCaml skip user initialization. Interactive timing ends on receiving an evaluated marker over a pipe, before quitting. Source and prebuilt-bytecode timing ends at process exit, with stdout, stderr and exit status checked. The Medaka measurement uses `run --engine=vm` with its ordinary link selection. [All 310 measured invocations](samples.tsv)

## Files opened while loading the four imports

A separate Linux `strace -f -e openat` run counted distinct successfully opened paths. GHCi opened 18 compiled `.dyn_hi` interfaces and one source file. OCaml opened five `.cmi` interfaces and one source file. Medaka opened five `.mdki` interfaces, five `.mdkd` syntax files, one `.mdke` file and 60 `.mdk` source files. Medaka validates the installed standard library sources against the compiled package fingerprint. A separate hardware-counter measurement put the full source fingerprint at 14.0 million instructions. The open counts alone do not measure where the rest of the startup time goes. [Fingerprint measurement](../2026-12-01-stdlib-readers.eKlql1/REPORT.md)

## Repeated run and interpreter execution

A second run with the portable harness gave 34.4 ms for OCaml source hello and 38.4 ms for the same script with four opens. Medaka took 63.8 and 120.9 ms. GHCi took 155.9 and 159.0 ms. On this Debian installation `ocamlobjinfo /usr/bin/ocaml` lists Stdlib__List, Stdlib__Array, Stdlib__Map and Stdlib__Set among the compilation units already linked into the toplevel. Its interface loader reads the corresponding compiled signatures and checks consistency using the recorded import digests. [Second run](repeat.tsv) · [OCaml 5.3 interface loader](https://github.com/ocaml/ocaml/blob/5.3.0/typing/persistent_env.ml)

For a separate execution measurement, both programs read a runtime argument, sampled wall time immediately before and after the same recursive Fibonacci function and printed its result. On CPU 8 the medians for `fib 35` were 273.8 ms in OCaml bytecode and 854.9 ms in the Medaka VM. Each returned 9,227,465. One warmup round preceded 11 measured rounds, with seeded randomized order, fresh processes and ordinary collector settings. The timers exclude argument handling, source processing and printing. The whole commands took 277.8 ms for the prebuilt OCaml bytecode and 918.8 ms for the Medaka source invocation. The zero-input controls took 3.7 ms and 62.1 ms through exit. These figures apply to recursive integer arithmetic on this host. [Fibonacci timings](recursion.tsv) · [OCaml source](fib.ml.txt) · [Medaka source](fib.mdk.txt)

Build the OCaml example with `ocamlc -I +unix unix.cma fib.ml -o fib.byte` and run `ocamlrun fib.byte 35`. Run the Medaka example with `medaka run --engine=vm fib.mdk 35` in the same installation. OCaml’s emitted body uses integer offsets of −1 and −2 and one-argument applications. Medaka’s VM also has a fast path for exact unary calls with an integer argument. [OCaml 5.3 interpreter](https://github.com/ocaml/ocaml/blob/5.3.0/runtime/interp.c) · [Medaka’s unary call measurements](../2026-12-01-vm-unary-calls.pPsG4z/REPORT.md)

## Where Medaka spends the time

A separate CPU 8 comparison timed a prebuilt Medaka object using the CLI's private test worker. Prebuild with `medaka test --vm-probe build SOURCE OBJECT SOURCE`, then time `medaka test --vm-probe run OBJECT` in a fresh process. The worker loads the saved entry index and bytecode file, links them against the built-in package and invokes the entry with no program arguments. OCaml used `ocamlrun hello.byte`. With two warmup rounds and 31 randomized measured rounds, Medaka took 9.2 ms [8.2–10.7] and OCaml took 2.1 ms [2.0–2.4] for prebuilt hello. Source hello took 72.6 ms and 36.0 ms respectively. The prebuilt Medaka four-collection and acceptance cases took 9.2 and 8.5 ms. All six commands printed the same line. [Prebuilt and source samples](prebuilt.tsv)

The installed VM on the same revision was measured separately on CPU 6 with timestamps and cumulative allocation counters at the run driver boundaries. The table shows elapsed milliseconds and decimal megabytes allocated since the previous marker. Each cell gives the median of 15 fresh processes after one warmup, with the five workloads and two binaries run in seeded random order. The clock includes any garbage collection during each interval. Both installations used the ordinary collector, had all 59 interfaces, required package linking, and produced the expected output.

| Stage | Hello, ms | Hello, MB | fs/regex/json/map, ms | fs/regex/json/map, MB |
|:---|---:|---:|---:|---:|
| Load source imports | 0.2 | 0.02 | 11.9 | 11.9 |
| Load prelude syntax | 2.0 | 2.0 | 2.0 | 2.0 |
| Desugar imports | 0.03 | 0.0 | 11.2 | 9.3 |
| Load prelude interfaces | 15.1 | 14.5 | 13.6 | 14.5 |
| Open and validate package | 11.9 | 12.3 | 11.1 | 12.3 |
| Load module interfaces | 0.04 | 0.0 | 31.9 | 44.6 |
| Resolve | 1.5 | 1.5 | 22.9 | 18.6 |
| Typecheck and elaborate | 10.6 | 8.8 | 50.2 | 27.8 |
| Collect frontend diagnostics | 0.04 | 0.0 | 7.4 | 5.7 |
| Check target | 0.08 | 0.02 | 21.5 | 23.2 |
| Lower and link | 11.9 | 13.0 | 18.6 | 25.7 |

Hello took 78 ms through exit on the control build and 82 ms on the instrumented build. The four-import fixture took 251 ms and 240 ms respectively. This cohort ran at a different time from the cross-language comparison. The eleven module interfaces account for 45 MB of cumulative allocation in the four-import case. Those costs and the time spent elaborating suggest two places to investigate reuse of compiled library data.

The [marker patch](phase-markers.diff.txt) applies to the revision above with `git apply --unidiff-zero`. Build and install that CLI, generate its interfaces, set `MEDAKA_VM_LINK=require`, and run the fixtures as fresh processes. Subtract adjacent marker timestamps and allocation counts from stderr. The [full stage medians](phase-medians.tsv) and [individual samples](phase-samples.tsv) include the list/array/map/set workload and the regex and TOML ports.
