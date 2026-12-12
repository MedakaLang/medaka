# First use of a prepared standard-library environment

A previously unseen user program that imported fs, regex, json and map ran in 83 and 79 ms on two CPUs when the process already held its verified library environment. A comparison process that had already run a different program with the same imports took 151 and 152 ms. The prepared environment reduced allocation during the new entry from 135.7 to 69.7 MB. It retained the full library declarations and handled both an async entry and a private stdlib test sibling.

These times start after the process has prepared the libraries. Including preparation and process launch, the prepared runs took 275 and 258 ms. For Fibonacci 25, which imports only the automatic prelude, the prepared worker still took 44 and 41 ms inside the target invocation. The paired native process took 2.4 and 3.3 ms. Each cell below is the median of nine shuffled rounds. [CPU 8 samples](prepared-cpu8.tsv) · [CPU 10 samples](prepared-cpu10.tsv) · [Benchmark](measure.py.txt)

| Unseen target | Earlier program with the same library imports, CPU 8 / 10, ms | Reused library environment, CPU 8 / 10, ms | Prepared modules used |
|---|---:|---:|---:|
| Four imports | 151 / 152 | 83 / 79 | 11 |
| Async main | 161 / 157 | 107 / 102 | 9 |
| Regex survey | 176 / 163 | 122 / 119 | 7 |
| TOML grouping | 198 / 190 | 169 / 167 | 5 |
| Fibonacci 0 | 39 / 35 | 40 / 35 | 0 |
| Fibonacci 25 | 44 / 41 | 44 / 41 | 0 |

## What the worker reused

Each fresh worker first checks a different file containing only the target's library imports and a unit main. The timed program reads the actual source and side files. The probe compares the canonical module path, source, syntax-file bytes and compiler identity before returning a parsed library tree. It reuses that tree's desugared form by generation. An unchanged, trusted prefix of verified dependencies with the same prelude generation can reuse its successful resolution, including its scope and exports. The ordinary facts reader checks source and import identities, section bytes and receiver keys. The target still checks its own source, dispatch, capabilities and package applicability. The worker also compares the three prelude side files across preparation. A changed prelude side file ends this experiment. [Probe transformation](probe.py.txt)

An independent installed CLI supplied the exit status, stdout, stderr and package-route result for 14 controls. Both programs gave the same result for a changed user dependency, an edited library source, missing and damaged syntax or interface files, strict-mode rejection, disabled interfaces, closed execution, JSON output and the valid async and sibling cases. A call to an installed library wrapper around a refused process builtin produced the ordinary refusal. The harness changes the specified file while the preparation program is blocked reading stdin, then releases it to start the unseen target. [Control driver](controls.py.txt)

## Release rehearsal

A separate run built and packaged the unarmed default-switch draft at revision `0f53298ece21d92d58f792e0d36cb6e9c27b8862`. The archive contained 60 installed stdlib interfaces. Its CLI SHA-256 was `1bb5affa75e991b377d083f1eb6442efd735880bcc13210ddc58a01307d194e7`. All six bare-run workloads used the linked VM and lowered user code. The comparison below follows the existing acceptance protocol, which uses the minimum of the first three fresh processes after warmup. The ordinary run used the archive's own stdlib discovery and default collector settings. [Acceptance samples](acceptance.tsv) · [Ordinary settings](default-gc.tsv) · [Draft revision](https://gitlab.com/medakalang/medaka/-/commit/0f53298ece21d92d58f792e0d36cb6e9c27b8862)

| Workload | Acceptance settings | Ordinary settings |
|---|---:|---:|
| Regex survey / Python | 193.32 / 26.58 ms | 168.11 / 21.90 ms |
| TOML survey / Python | 233.97 / 44.01 ms | 188.92 / 37.02 ms |
| Four-import startup | 165.42 ms | 148.31 ms |
| Fibonacci 25 / native | 71.55 / 3.20 ms | 58.44 / 3.54 ms |
| Reverse one million strings | 232.52 ms | 223.47 ms |
| Walk 100,000 files | 306.84 ms | 291.95 ms |

The four-import budget is under 100 ms. The Fibonacci budget is within ten times native. The archive also passed the million-byte parser, the SQLite grouped query, the 137 SQL parser cases, byte-for-byte gzip decompression and the self-hosted typechecker fixture. Each used the linked package and reported zero library frames. The Unicode 17 case-mapping conformance test passed with both the native and VM test engines. [Release protocol and workloads](https://gitlab.com/medakalang/medaka/-/tree/0f53298ece21d92d58f792e0d36cb6e9c27b8862/archive/perf/2026-12-02-linked-run-acceptance.xm1fvRlY)

## Reproduction

The preparation prototype used compiler sources from rehearsal `9312c226cbb7612c047d04874b1dc77465b3f3d6` and an installation with compiler fingerprint `9111067bc2f34d1f80dde6f20aa45657c48ae48af4de0084944a0cd6e0e64e0e` and 60 installed interfaces. Copy the compiler directory into a scratch directory named by `WORK`, run the probe transformation, and build the worker using the commands below. The package and link scripts recreate the worker's native stdlib and embed the installation's compiler fingerprint. The worker and public CLI have different optimization settings. Compare the prepared and warm modes within the same worker. [Package script](package.py.txt) · [Link script](link.py.txt)

~~~sh
python3 probe.py.txt "$WORK"
"$CHECKOUT/medaka" build --allow-internal --keep-ir "$WORK/compiler/entries/prepared_libraries.mdk" -o "$WORK/worker-unlinked"
python3 package.py.txt "$INSTALL" "$WORK"
python3 link.py.txt "$WORK" "$INSTALL" "$CHECKOUT" worker
python3 controls.py.txt "$CHECKOUT" "$INSTALL" "$WORK/observed-worker" "$SCRATCH"
taskset -c 8 python3 measure.py.txt "$CHECKOUT" "$INSTALL" "$WORK/observed-worker" "$SCRATCH" 9
taskset -c 10 python3 measure.py.txt "$CHECKOUT" "$INSTALL" "$WORK/observed-worker" "$SCRATCH" 9
~~~
