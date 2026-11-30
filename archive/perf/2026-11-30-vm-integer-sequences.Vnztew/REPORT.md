# Executing a local Int and constant in one VM dispatch

**2026-11-30.** This report compares `5f9b4f03cebebeb6767439d85d34aea960169618` with the runtime changes in the commit containing this report. The workload comes from MedakaLang/medaka#5208 and the acceptance table in MedakaLang/medaka#4805.

The linked CLI executed `fib 35` in 1.74 s, down from 2.00 s, against 0.049 s native. The shorter `fib 25` saved 7.6% of whole-command instructions. Its wall time remained around 0.10 s, about 32 times native. The acceptance target is 10 times native.

## Why these instructions

The transition from loading a local to loading a constant accounted for 19% of the instruction transitions in the recursive Fibonacci object. The next operation was usually an integer comparison or subtraction. The loader marks the first instruction in its private copy after validating the complete object. The other two instructions retain their byte offsets and can still be branch destinations. The dispatch accounts for all three original steps and their maximum stack usage. It uses ordinary execution when the available stack space or instruction budget requires an intermediate check.

Two earlier prototypes tested for the sequence on every slot load, or consulted a separate table. Both cost extra instructions on the list workload. Marking the opcode in the private code image removed that lookup and required no extra allocation.

## Execution and load costs

Both runtimes read identical bytecode. The entry result, bytecode steps, maximum frames and maximum words agreed in each pair. The tail, depth and list workloads use 8,000 elements or calls. Execution and object validation were measured in separate Callgrind runs.

| Workload | Execution Ir before | Execution Ir after | Change | Additional load Ir |
|---|---:|---:|---:|---:|
| Fibonacci 25 | 176,268,688 | 140,336,517 | −20.4% | 314 |
| Tail recursion | 6,256,195 | 4,360,132 | −30.3% | 299 |
| Non-tail recursion | 7,308,617 | 6,117,393 | −16.3% | 249 |
| List build and walk | 27,988,812 | 26,996,806 | −3.5% | 1,166 |

On the standalone `fib 35` runner, median retired user instructions fell from 21.74 billion to 17.32 billion, cycles from 5.36 billion to 4.74 billion and wall time from 1.69 s to 1.48 s. Both arms returned 9,227,465 after 298,607,029 steps, with 36 frames and 74 words at peak.

| Whole command | Control wall | Candidate wall | Native wall | Control user instructions | Candidate user instructions |
|---|---:|---:|---:|---:|---:|
| Fibonacci 25 | 0.1036 s | 0.1055 s | 0.0033 s | 473,595,335 | 437,787,553 |
| Fibonacci 35 | 1.9988 s | 1.7431 s | 0.0488 s | 22,953,658,873 | 18,549,153,287 |

## Reproduction and checks

Build each tree with `make medaka`. For whole-command timings pass the input at runtime, with `GC_INITIAL_HEAP_SIZE=2147483648 MEDAKA_STRICT=1 MEDAKA_VM_LINK=require ./medaka run --engine vm fib.mdk 35`. Build the same source once with `medaka build` for the native arm. Both inputs use this program.

```medaka
fib : Int -> Int
fib n = if n < 2 then n else fib (n - 1) + fib (n - 2)
main = match args ()
  [n] => println (fib (optionOr 0 (stringToInt n)))
  _ => println 0
```

For object timings, use `main = fib 25` or `main = fib 35` and emit the BCO once with `test/bin/vm_object_main stdlib/runtime.mdk stdlib/core.mdk fib.mdk fib.bco`. Its stdout gives the entry index. The three scaling workload generators and standalone runner build are in `test/diff_compiler_eval_scaling.sh`. Each runtime used clang 21, `-O2 -g -fno-lto`, the same Boehm library and `GC_INITIAL_HEAP_SIZE=268435456`. Measure the runner with `valgrind --tool=callgrind --collect-atstart=no --toggle-collect=mdk_vm_run`, substituting `mdk_vm_load` for the loader. Hardware runs used CPU 9 and alternating arm order on the shared Linux box. Wall entries are medians, nine runs for the standalone runner and CLI 25, seven for CLI 35. Hardware instructions use three to five runs. All individual measurements are in [samples.json](samples.json).

Object tests checked both interior branch targets, exact budget and stack fault offsets, and refusal of the private opcode in an input object. The same tests passed at `-O0` and `-O2` with both collector interior-pointer settings. Sixteen typed source cases compared parent and candidate output and exit status across closed text, closed JSON and linked execution, including located overflow and division or remainder by zero. The VM scaling gate checked all three shapes at three sizes.
