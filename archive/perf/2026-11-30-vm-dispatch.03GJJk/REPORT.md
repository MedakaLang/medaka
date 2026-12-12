# Linked VM dispatch and stack pushes

The VM ran `fib 35` in 2.98 seconds on the Linux build box, down from 3.70
seconds. The native build took 0.047 seconds. The default-engine target of
ten times native remains open at about 63 times native. A production cycle
profile still attributes 86% of samples to `execute`, 2.5% to stack resize
and 2.5% to arithmetic. See [MedakaLang/medaka#5208](https://github.com/MedakaLang/medaka/issues/5208).

The baseline was `b4b25b5936d9ffabd14bceb07ada5f5b291e7076`. The candidate
was `089212415d201f69a445ed6e25ab6e7b94427e3c`. The bytecode, instruction
budget and stack limits were identical. Ordinary instructions reuse the current
frame, instruction operands are decoded at fixed offsets, and a push writes its
newly reserved word once.

## Production measurement

Build each checkout with `make medaka`. Build the native comparison with
`./medaka build fib.mdk -o fib-native`. Read the argument at runtime so both
engines perform the computation.

```medaka
fib : Int -> Int
fib n = if n < 2 then n else fib (n - 1) + fib (n - 2)

main = match args ()
  [n] => println (fib (optionOr 0 (stringToInt n)))
  _ => println 0
```

Run the native binary with `35` and each CLI with
`MEDAKA_STRICT=1 MEDAKA_VM_LINK=require ./medaka run --engine vm fib.mdk 35`.
All three printed `9227465`. Wall times are the median of five fresh processes
pinned to CPU 9, reversing their order on alternate rounds. They include startup.
Separate `perf stat -e instructions:u` runs gave 53.79 billion user instructions
before and 37.25 billion after. Both production CLIs used ThinLTO and Clang
21.1.8 on Debian x86-64.

## Execution measurement

Callgrind collected only `mdk_vm_run` in the standard `test/vm/profile.c`
harness at `-O2 -fno-lto`, with `GC_INITIAL_HEAP_SIZE=268435456`. One run
per cell used the same compiled bytecode in both runtimes. The three sizes
and source programs for the scaling gate are in
[test/diff_compiler_eval_scaling.sh](../../../test/diff_compiler_eval_scaling.sh).
The fib row uses the function above with `main = fib 25`.

| Program | Bytecode steps | Peak frames | Peak words | Before instructions/step | After instructions/step |
|---|---:|---:|---:|---:|---:|
| Tail recursion, 8,000 | 120,015 | 2 | 9 | 175.06 | 108.93 |
| Non-tail recursion, 8,000 | 104,012 | 8,002 | 32,006 | 191.49 | 127.19 |
| List build and walk, 8,000 | 440,037 | 2 | 17 | 167.68 | 106.16 |
| Fib 25 | 3,034,812 | 26 | 79 | 177.32 | 115.24 |

Each arm returned the same integer and reported the same step and peak space
counts. On the tail-recursive program alone, retaining the current frame cost
153.59 instructions per step, direct stack pushes cost 145.73, and the two
together cost 124.26. The final operand decode reduced that to 108.93.

## Validation

The VM integration suite passed 52/52 tests, including continuation entry and
return, stack growth, shared nested budgets and source locations. The VM-only
scaling gate passed all nine executions at sizes 2,000, 4,000 and 8,000.
At 2,000, tail recursion used 3,275,115 instructions for 30,015 VM steps.

```sh
./medaka test compiler/backend/bc_vm_test.mdk
JOBS=1 sh test/build_oracles.sh --build-one vm_object_main
EVAL_VM_ONLY=1 JOBS=1 sh test/diff_compiler_eval_scaling.sh
```
