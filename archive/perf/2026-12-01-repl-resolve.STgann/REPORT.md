# Resolving a growing REPL history

Reusing each accepted module's resolved declarations and export surface reduced the instructions for a 128-input resolver workload from 734 million to 22 million. Each new declaration imported the previous result. The VM session tests separately cover shadowing, a closure that survives redefinition, and continuing after a rejected input. Refs MedakaLang/medaka#4807.

| Inputs | Resolve the entire history each time | Resolve each new module once |
|---:|---:|---:|
| 1 | 911,216 | 903,840 |
| 16 | 12,180,434 | 2,762,543 |
| 64 | 173,971,999 | 10,159,845 |
| 128 | 733,563,742 | 22,452,015 |

Both arms ran in the same native binary on CPU 7 of the Debian x86-64 build host. Each parsed and desugared the same modules before resolving them with an empty prelude. Each assembled the accumulated graph and checked it for resolver errors after every input. Both returned the input count and zero errors. Numbers are the median of five fresh processes per size and arm, counting user-space instructions. They include process startup, parsing, and validation. Type inference, bytecode emission, and execution are outside this measurement.

The compiler APIs used by the probe are present at `372de47e2`. From the repository root, copy the probe into the compiler project and build it:

```sh
entry_dir=compiler/entries
probe="$entry_dir/measure_repl_resolve.mdk"
cp archive/perf/2026-12-01-repl-resolve.STgann/resolve-history.mdk.txt "$probe"
./medaka build --allow-internal "$probe" -o /tmp/measure-repl-resolve
taskset -c 7 perf stat -r 5 -e instructions:u /tmp/measure-repl-resolve fresh 128
taskset -c 7 perf stat -r 5 -e instructions:u /tmp/measure-repl-resolve saved 128
```
