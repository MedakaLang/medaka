# Keeping the bytecode cursor and reusing validated instruction layout

The VM keeps the cursor of its executing bytecode frame in a local. Calls and
continuations save the resume offset in the frame. The loader already used one
byte per code byte to identify instruction starts. It now records operand width
and the number of stack inputs there as well. Counts of 62 and above are read
in full from the original instruction. The live stack underflow check and
per-step instruction budget still run at every bytecode instruction.

## Native CLI

The comparison uses the compiler on `4fb39188b` and the same source revision
with this runtime change. Each executable links its own C interpreter and
native stdlib package. On the Debian build host, CPU 9, seven alternating
rounds ran the runtime-argument `fib 35` program from the
[dispatch benchmark](../2026-11-30-vm-dispatch.03GJJk/REPORT.md). Use the same
environment for both CLI runs, with `MEDAKA_STRICT=1` and `MEDAKA_VM_LINK=require`.
Three separate `perf stat -x, -e instructions:u` rounds recorded user
instructions. Every run printed `9227465`. Elapsed time includes process
startup. [Samples](samples.tsv)

| Engine | Median seconds | Median user instructions |
|---|---:|---:|
| VM before | 2.9499 | 34,574,649,935 |
| VM with cursor and layout | 2.3412 | 32,364,932,310 |
| Native | 0.0499 | 493,459,936 |

The candidate took 46.9 times the native wall time on this input.
MedakaLang/medaka#5208 retains its ten-times-native target.

## Isolated execution

The same four encoded programs ran through the `test/vm/profile.c` harness in
all arms. Callgrind counted inclusive `mdk_vm_run` instructions at `-O2 -fno-lto`
with `GC_INITIAL_HEAP_SIZE=268435456`. Each arm returned the same value, step
count and peak word and frame counts for each program. [Execution counts](execution.tsv)

| Fixture | Before | Local cursor | Cursor and layout |
|---|---:|---:|---:|
| fib | 90.36 | 89.28 | 85.36 |
| tail | 83.86 | 83.00 | 79.46 |
| depth | 100.96 | 99.96 | 96.11 |
| list | 83.17 | 82.94 | 79.48 |

Build the harness and the depth, tail and list fixtures with
`EVAL_VM_ONLY=1 JOBS=1 sh test/diff_compiler_eval_scaling.sh`. The fourth
fixture uses the same integer Fibonacci definition with `main = fib 25`.
Use `valgrind --tool=callgrind --collect-atstart=no --toggle-collect=mdk_vm_run`
on the harness, supplying the object and entry index. Run
`./medaka test compiler/backend/bc_vm_test.mdk` for the public VM tests.
