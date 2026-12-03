# Remembering recent static-cell lookups

A packaged VM running inferred numeric Fibonacci at 25 retired 3.30 billion user instructions, down from 5.49 billion. Median elapsed time fell from 414 to 274 ms on CPU 8 and from 461 to 278 ms on CPU 10. The same program with an explicit integer signature took 73–74 ms in both builds. A run consumes the Fibonacci input from the environment and prints 75025. [CPU 8 samples](cpu8.tsv) · [CPU 10 samples](cpu10.tsv)

The VM asks the runtime whether an address names a compiler-registered static object and how many bytes it holds. Generic arithmetic repeatedly asks for the same addresses while dispatching dictionary methods. Each thread now remembers 16 answers. Both the address and the most recently published segment must match. Every new segment therefore invalidates earlier hits and misses. The collector sees a hidden address in each entry, allowing a heap object to be collected after a registry miss. The table occupies 384 bytes per thread on this x86-64 system.

| Installed workload | CPU 8 before → after | CPU 10 before → after | Change in retired instructions |
|---|---:|---:|---:|
| Inferred numeric Fibonacci 25 | 414 → 274 ms | 461 → 278 ms | −39.8% |
| Integer Fibonacci 25 | 74 → 73 ms | 73 → 73 ms | −0.1% |
| 137 SQL parser checks | 1,380 → 1,371 ms | 1,438 → 1,452 ms | −5.6% |
| Four-import startup | 176 → 173 ms | 182 → 169 ms | −0.1% |

Allocation after the check phase differed by less than 0.01 MB on each case. Startup work changes very little by instruction count. Several wall-time controls varied in both directions. On CPU 6, the 32 KiB fallback parser took 205 → 179 ms with 24% fewer instructions. Its direct-parser control took 159 → 174 ms with 10% fewer instructions. The two 100,000-call package-method cases retired 27% and 31% fewer instructions. [Parser and callback controls](callbacks.tsv)

An independent instruction profile measured just bytecode execution on the later prelinked-call implementation. Generic Fibonacci at 20 fell from 274.72 to 231.99 million Callgrind instructions and eight SQLite scans from 330.49 to 320.92 million. The checksum and typed Fibonacci changed by less than 0.01%. The two profiles use different inputs, program revisions and measurement boundaries. [Scoped counters](scoped.tsv)

## Reproduction

Build parent `3acf524e52edec153b4a3fba637286a958ec9fce` and this runtime change separately with `make medaka`. Install the CLI, emitter, runtime and stdlib together under each root, then run `medaka interface write --stdlib` there. Both installations used 60 interface files. The parent CLI SHA-256 was `bd1f83ffce2b887e28d4aebd47e2d3686ca81815b7b988f056e2a6b22f3c641e`. The candidate SHA-256 was `601ec23ba172d215e27a8365cae6e4cce93448da17af23b21086660fd0eec94f`.

Run the [installed benchmark](measure.py.txt) as `taskset -c 8 python3 measure.py.txt BEFORE AFTER CHECKOUT SCRATCH`, then repeat on CPU 10. It checks stdout and linked execution, interleaves nine elapsed-time samples, takes three hardware instruction counts and measures allocation in three separate processes. The [callback benchmark](../2026-12-02-lifted-callback-stack.VVDXDk/measure.py.txt) takes the same four arguments. The machine was shared.

The registry probe cached a miss, registered the address on a second thread, then checked its exact size on the first. It passed 48 runs across two optimization levels and both Boehm interior-pointer settings. Removing the published-head check failed at that assertion on every run. Valgrind Memcheck reported zero errors using the repository's Boehm suppression.
