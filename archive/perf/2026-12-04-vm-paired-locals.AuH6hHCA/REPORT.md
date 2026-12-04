# Pairing adjacent bytecode local loads

A common transition in the PDS repository driver was two successive local loads. Running them in one dispatch reduced instructions on its full corpus by 2.21% and cycles by 2.15%. The representative subset, SQL and gzip also retired fewer instructions, but their median cycle counts rose slightly. We parked the change. OCaml's specialized stack-load opcodes provided the comparison. [OCaml 5.3 interpreter](https://github.com/ocaml/ocaml/blob/5.3.0/runtime/interp.c)

The linker recognized pairs in validated functions after its existing instruction specializations. The second load remained a valid jump destination. With sufficient stack space and execution budget, the first dispatch performed both loads and charged both steps. Otherwise it used the normal first-load path. A fixture ran both paths through a function with a jump into the second load. The 216 combinations of branch, word limit and step limit matched the control on result or fault, instruction offset, step count and peak stack use where reported. [Experiment](pair.py.txt) · [Boundary checks](boundaries.py.txt)

## Measurements

Medians of three fresh processes on CPU 10 after a warmup. The driver shuffled workload and arm order in each round and used one GC marker with Linux perf user counters. Both arms used the same compiler, package, inputs and runtime build flags. Both PDS arms received the same bytecode object with direct fixed-width integer instructions and had to print the native transcript. Gzip had to reproduce the original bytes. This was an exploratory runtime build on one shared host. [Raw samples](samples.tsv)

| Workload | User instructions, billions | Cycles, billions |
|---|---:|---:|
| Full PDS corpus | 120.383 → 117.720 | 37.415 → 36.610 |
| Representative PDS corpus | 52.875 → 51.864 | 19.207 → 19.276 |
| SQL | 7.939 → 7.879 | 5.007 → 5.036 |
| Gzip, 64 KiB | 10.243 → 10.059 | 3.216 → 3.238 |
| Fibonacci 25 | 0.361 → 0.364 | 0.170 → 0.162 |
| Four imports | 0.824 → 0.824 | 0.474 → 0.480 |

To reproduce, prepare the integer study's object replay and native references at its pinned commits. The runtime checkout `SRC` is `bc85c23715a48970a0944254b00b25e0e99232da`. Set `OBJ` to its counting/replay build directory, `FIX` to its fixture and transcript directory, `INSTALL` to its rehearsal installation and `TRIAL` to an empty directory. Use absolute paths throughout. [Replay and inputs](https://gitlab.com/medakalang/medaka/-/tree/66cfeb0cda7e58181add543738344394009521a3/archive/perf/2026-12-04-vm-integer-externs.GAxsNgHp) · [Measurement driver](measure.py.txt)

~~~sh
python3 pair.py.txt "$SRC" "$OBJ" "$TRIAL"
python3 boundaries.py.txt "$SRC" "$OBJ" "$TRIAL"
VM_REPLAY_INSTALL="$INSTALL" VM_REPLAY_OBJECT="$OBJ/candidate-repo-index.bco" \
  python3 measure.py.txt "$SRC" "$TRIAL/base" "$TRIAL/pair" "$FIX" "$FIX" "$TRIAL/cpu10" --cpu 10 --rounds 3
~~~
