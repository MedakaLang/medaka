# Cost of source locations on VM calls

A refutable lambda, a dictionary-routed index and an unmatched method now report the same source location under linked VM execution and the evaluator. An error inside a callback with its own location still reports the callback body. Closed VM execution produces the evaluator's JSON ranges for the same programs. The [parity ledger](../../../test/eval_vm_divergence.txt) records remaining differences through prelude `apply` and native library callbacks.

## Ordinary execution

The control was `be673f8cf0995417bbca7325bd85d32ac8179aba`. Both runtimes ran the same instruction stream. Only the ISA version in the object header changed. The numbers are machine instructions inside `mdk_vm_run`, measured with Callgrind, clang `-O2 -g -fno-lto`, and `GC_INITIAL_HEAP_SIZE=268435456`. Each pair agreed on the result, VM steps, peak frames and peak words.

| Program | Control | With call locations |
|---|---:|---:|
| Fibonacci 25 | 100,034,335 | 101,126,954 |
| Non-tail recursion, depth 8,000 | 4,791,554 | 4,831,667 |
| List traversal, length 8,000 | 26,924,798 | 27,140,865 |
| Tail recursion, 8,000 iterations | 3,840,095 | 3,848,232 |

An earlier implementation checked every return for a pending location and took 101,491,133 instructions on Fibonacci. The revised runtime tags the suspended caller of a located application. Returning to that caller restores its previous tag and discards the completed application’s location.

## Repeated located applications

A second comparison used the revised runtime for both arms. One function stored a nullary closure in a local slot, then loaded, called and discarded its result 8,000 times before returning 42. The callee returned the constant 42. The control used `CALL_DYNAMIC`. The measured variant used `CALL_DYNAMIC_AT` with the same nonzero site each time. Callgrind counted 7,775,162 and 8,534,712 instructions respectively, a 9.8% increase for this short callee. Both executions took 40,004 VM steps and peaked at two frames and four words.

Use the [VM profile harness](../../../test/vm/profile.c) with `valgrind --tool=callgrind --collect-atstart=no --toggle-collect=mdk_vm_run`. The [operand decoding report](../2026-11-30-vm-operand-decode.7u7l6406/REPORT.md) describes the four ordinary workloads. These measurements cover execution after object loading.
