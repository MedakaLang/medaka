# VM operand-stack costs

The linked VM ran `fib 35` in 2.58 s, down from 2.79 s on the build box.
The native executable took 0.0449 s. All three printed `9227465`. This
leaves the VM at 57 times native on this input. The default-engine target is
10 times native. [MedakaLang/medaka#5208](https://github.com/MedakaLang/medaka/issues/5208)

The baseline was `8cdfa9cf628a5a83ee29653ef6a8a404acf6db18` and the measured candidate was
`4bfaf0580520993d15f81f87ad27d6376c1b5cf7`. Fixed-arity operations write their result into a
live operand slot. A binary reduction clears the discarded word so the
collector can release its old value. Ordinary pushes inline the bounds and
capacity tests. The instruction-budget tick still charges the root of the
active execution and checks the current scope's deadline.

## Production measurements

Both CLIs were built with `make medaka` on Debian x86-64 using Clang 21.1.8
and the default ThinLTO build. The input reads its argument at runtime.
The program and build instructions are in the [dispatch report](../2026-11-30-vm-dispatch.03GJJk/REPORT.md).
Each sample ran a fresh process pinned to CPU 9. The native control used the
baseline compiler. The order reversed on alternate rounds. The seven wall
samples include startup. Three separate `perf stat -x, -e instructions:u`
samples counted user instructions. [Raw samples](samples.tsv)

| Median | Baseline VM | Candidate VM | Native |
|---|---:|---:|---:|
| Wall time (seconds) | 2.7873 | 2.5800 | 0.0449 |
| User instructions | 37,008,270,547 | 34,574,639,442 | 493,466,252 |

## Execution measurements

Callgrind counted instructions inside `mdk_vm_run` on the same previously
validated bytecode in each arm, using `test/vm/profile.c` at `-O2 -fno-lto`
and `GC_INITIAL_HEAP_SIZE=268435456`. The middle column isolates arithmetic
and projection writing into operand slots. The final column adds the inline
push and budget checks. Each case returned its expected value and reported
the same step count, peak words and peak frames in all three arms. [Execution counts](execution.tsv)

| Input | Baseline instructions/step | In-place results | With inline checks |
|---|---:|---:|---:|
| Fib 25 | 115.24 | 109.72 | 90.36 |
| Tail recursion, 8,000 | 108.93 | 103.60 | 83.86 |
| Non-tail recursion, 8,000 | 127.19 | 120.73 | 100.96 |
| List build and walk, 8,000 | 106.16 | 100.65 | 83.17 |

The VM integration suite passed 52 tests, including nested instruction and stack
budgets, GC roots, continuations and source locations. The scaling gate passed
all nine executions.

```sh
MEDAKA_STRICT=1 MEDAKA_VM_LINK=require ./medaka run --engine vm fib.mdk 35
JOBS=1 sh test/build_oracles.sh --build-one vm_object_main
EVAL_VM_ONLY=1 JOBS=1 sh test/diff_compiler_eval_scaling.sh
./medaka test compiler/backend/bc_vm_test.mdk
```
