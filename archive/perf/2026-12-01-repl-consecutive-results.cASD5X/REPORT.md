# REPL cost across 200 consecutive expression results

An expression exports one value as `it`. The compiler can replace the preceding expression in the next check once the new result exists. A declaration pins the scope it captured. A test stores a closure over 41, replaces `it` twice, and still gets 42 from the closure. An expression that fails to check leaves the previous session available.

| Last eight input latencies, median | Parent A | Candidate A | Parent B | Candidate B |
| --- | ---: | ---: | ---: | ---: |
| Input 16 | 26.40 ms | 26.20 ms | 25.78 ms | 18.54 ms |
| Input 64 | 41.36 ms | 23.16 ms | 35.83 ms | 20.69 ms |
| Input 128 | 57.20 ms | 23.43 ms | 54.22 ms | 20.80 ms |
| Input 200 | 80.69 ms | 24.30 ms | 82.15 ms | 17.01 ms |

At input 200 the checked type and program facts allocated 67.0 MB per input on the parent and 9.9 MB on the candidate. Object compilation allocated 26.1 MB and 15.3 MB respectively. At input 16 the candidate already allocated 9.9 MB and 15.3 MB. Resident memory at input 200 was 72.6–72.7 MiB on the parent and 33.0–37.8 MiB on the candidate. Each figure comes from the same persistent worker that checked and executed the expressions. [All 800 samples](timings.tsv)

## Method

The parent was `0be7dcbb8`. Both versions used the same compiler to build the measurement worker, loaded the checked prelude from disk, and linked the real native standard library. The worker starts with a mutable counter declaration, receives the expression `1` and then receives `it + 1` 199 times. The harness verifies every result before sending the next input. Each run uses a fresh process pinned to CPU 7. The order was candidate, parent, parent, candidate. Times include reading the input, resolving and checking it, emitting and loading the object, executing it and receiving its reply. The worker also records elapsed time and allocated bytes around checking and object compilation independently. Each expression is checked as a host invocation.

To reproduce on Linux, build `medaka` in each checkout. From this report directory run the following command separately for each checkout. The harness builds a temporary copy of the compiler sources and links its worker to that checkout's standard library. Select an available CPU on your host.

```sh
TMPDIR=/var/tmp/medaka-scratch taskset -c 7 python3 measure.py "$checkout" > samples.tsv 2> stages.log
```

The native regression also processes 200 inputs and checks every returned integer and the served-module count at each step. The ordinary test runs without a performance threshold. The timings here cover repeated expressions in an established session. Accumulating distinct named declarations is a different workload. [Native session tests](../../../compiler/tools/repl_session_test.mdk) and [worker source](worker.mdk.txt)
