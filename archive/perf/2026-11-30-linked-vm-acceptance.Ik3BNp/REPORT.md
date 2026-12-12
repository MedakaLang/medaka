# Linked VM acceptance on November 30, 2026

The linked VM met the 10× Python target for both survey ports. It also completed
the million-string reversal and the 100,000-entry directory walk. Four-import
startup and recursive Fibonacci still missed their targets for switching the
default engine. [Interpreter design, section 9](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance).

| Workload | Linked VM | Comparison | Target | Result |
|---|---:|---:|---|---|
| Regex census, port 02 | 171.8 ms | Python 24.7 ms | ≤10× Python | 6.96× |
| TOML grouping, port 04 | 201.9 ms | Python 37.1 ms | ≤10× Python | 5.45× |
| Four-import startup | 217.3 ms | | <100 ms | 117.3 ms over |
| `fib 25` | 88.8 ms | native 2.49 ms | ≤10× native | 35.6× |
| Reverse one million distinct strings | 270.6 ms | | completes | length 1,000,000, first string `1000000` |
| Walk a flat directory of 100,000 files | 421.0 ms | | completes | 100,000 entries |

## Measurement

The compiler source was recovery head `c3a073a2a7e55f6d14fcfa8a30b551b8d526b22f` with
the runtime changes from dispatch head `67d00e405e166d0367f0e9187011dae805c16e6d`.
In a checkout of the recovery head, apply the diff between `b4b25b593` and the
dispatch head for `runtime/vm/interp.c` and `runtime/vm/stack.c`. Build it with
`make medaka` so the executable contains the native stdlib package. [Recovery MR](https://gitlab.com/medakalang/medaka/-/merge_requests/52).
[Dispatch MR](https://gitlab.com/medakalang/medaka/-/merge_requests/84).

The host ran Debian x86-64, Clang 21.1.8 and Python 3.13.5. All timed processes
were pinned to CPU 9. Medaka used `GC_INITIAL_HEAP_SIZE=2147483648`,
`MEDAKA_STRICT=1` and `MEDAKA_VM_LINK=require`. The clock measured the entire
fresh process, including startup. Each timed comparison takes the minimum of
three runs per arm. The two completion checks ran once. The host was shared.
[Individual samples](samples.json).

For each survey workload, run the tracked `entry.mdk` with the paths from its
`args` file resolved against its fixture directory. The Python originals are
`orig_02.py` and `orig_04.py` in the build host's retained
`/var/tmp/medaka-research/agent-scripts-survey-20261029/port_py/`. Every Python
and VM run exited zero and matched the fixture's `expected.out` byte for byte.
[Regex fixture](../../../test/vm_split_fixtures/port_02/).
[TOML fixture](../../../test/vm_split_fixtures/port_04/).

For startup, run `./medaka run --engine vm test/stage_count_fixtures/startup4.mdk`
and check for `hi`. For Fibonacci, use the runtime-argument program in the dispatch
report. Build with `./medaka build fib.mdk -o fib-native`, then compare
`./fib-native 25` and `./medaka run --engine vm fib.mdk 25`. Both printed
`75025`. The longer `fib 35` measurement in the dispatch report better isolates
execution from process startup. [Dispatch benchmark](https://gitlab.com/medakalang/medaka/-/blob/67d00e405e166d0367f0e9187011dae805c16e6d/archive/perf/2026-11-30-vm-dispatch.03GJJk/REPORT.md).

The reversal starts with one distinct decimal string per integer, checks the
length of the reversed list and reads its first element.

```medaka
import list.{reverse, head}

strings : Int -> List String -> List String
strings 0 acc = acc
strings n acc = strings (n - 1) (intToString n :: acc)

main =
  let ys = reverse (strings 1000000 [])
  println (length ys)
  println (optionOr "" (head ys))
```

For the directory walk, create 100,000 empty regular files named `0` through
`99999` in a temporary directory before starting the clock. Pass its path to
this program.

```medaka
import fs.{walkDir}

main = match args ()
  [dir] => println (length (resultOrPanic "walk" (walkDir dir)))
  _ => panic "directory required"
```

## Where the time went

In a separate instrumented run of four-import startup, `MEDAKA_PERF=1`
attributed 113 ms to loading, 102 ms to checking and 24 ms to work after
checking. The link report confirmed user-only lowering for startup and both
survey programs. These phase readings come from separate processes from the
timing table.

| Workload | Whole-process Callgrind instructions | Post-check allocation |
|---|---:|---:|
| Four-import startup | 1,318,181,340 | 27.55 MiB |
| Regex census | 1,225,528,274 | 76.45 MiB |
| TOML grouping | 1,326,963,100 | 113.69 MiB |

Callgrind 3.24.0 counted the main CLI process from entry to exit with cache
and branch simulation disabled. Post-check allocation is the difference in
Boehm's cumulative allocated bytes reported by `MEDAKA_PERF=1`. It includes
linking and executing the program. Each metric was taken in its own run, with
the same CPU and heap settings and a byte-for-byte output check.

## November 2 regex baseline

The tree-walking evaluator at `053ea4f71a1db44b19f1dfd2f2f52dc088924713`
ran the same tracked port 02 source with the same input files. In a fresh
checkout built by `make medaka`, run `./medaka run` with the fixture's entry
and arguments, the same heap setting and CPU affinity. Its output matched the
fixture. The instrumented execution took 25.35 s after checking and allocated
31,493,951,264 bytes. The combined linked VM allocated 80,167,872 bytes in
that interval, a 393-fold reduction. The evaluator also counted 584,257,606
evaluator operations. The VM uses a different instruction set.

Callgrind counted 238,543,641,097 instructions in the old evaluator and
1,225,528,274 in the linked VM, a 195-fold reduction on the same input.
A separate `perf stat -e instructions:u` comparison on CPU 8 counted
233,168,964,917 user instructions for the old evaluator and 1,235,341,539 for
the linked VM, about 189 times fewer. These counts include child processes.
