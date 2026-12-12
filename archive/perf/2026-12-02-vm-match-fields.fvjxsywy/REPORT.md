# Projecting fields in bytecode pattern matching

The bytecode emitter can skip a constructor or tuple field when the decision tree immediately drops that column or selects an arm without another column test. The arm binds from the saved subject. A wildcard in the arm pattern also consumes no field. A following guard or switch that can inspect a field still receives its saved value.

## Isolated execution

Control source is `3654fc856e42ff30d007e01597a37a19ecf7eb17`. The two object emitters were built from separate trees. The object emitter built directly at the control source reproduced all four control objects byte for byte. Each pair of objects ran in the same `test/vm/profile.c` executable, built with Debian Clang 21 at `-O2 -g -fno-lto` and a 256 MiB initial heap. Run the recursion and list sources from `test/diff_compiler_eval_scaling.sh` through `vm_object_main RUNTIME CORE SOURCE OBJECT`, then pass the object and returned entry index to the runner. Callgrind collected inside `mdk_vm_run` with `--collect-atstart=no --toggle-collect=mdk_vm_run`.

Building and walking an 8,000-element list returned 8,000 in each arm. Bytecode steps fell from 392,030 to 320,030 and Callgrind instructions from 26.92M to 20.37M. Peak frame count stayed at two and peak live words fell from 15 to 12. The two integer recursion controls and Fibonacci emitted equal-sized objects and used identical instructions and stack peaks in each pair. The Fibonacci program uses the usual two recursive calls and returns 75,025 at depth 25. [Execution samples and object sizes](execution.tsv).

Both new emission tests failed on the control, each finding one unnecessary field read. The candidate kept the head test and the read of field one. In a separate end-to-end control, nested tuple and list patterns, a guarded arm and failures that fall through to later arms all produced `[8, 2, 109, 2, 70, 1, 4, 0]` using eval and both the linked and closed VM paths. [Control program](nested-guards.mdk.txt).

## Linked CLI and hardware controls

The measured loop sums 100,000 list elements with a runtime offset of three and prints 5,000,350,000. The decision-tree spelling uses an explicit match. The control spells the same two branches as function clauses. Build each checkout with `make medaka` and run `medaka run --engine=vm FILE.mdk 100000 3` with that checkout's `MEDAKA_ROOT` and `MEDAKA_STRICT=1`. A separate link report on each arm confirmed user bytecode linked against the native library. Each timed kernel started after list construction. Each round launched both binaries in seeded random order. The shared build host ran 21 rounds pinned to CPU 5 and 31 pinned to CPU 9 after warmup. [Match workload](decision.mdk.txt), [CPU 5 samples](cpu5.tsv), [CPU 9 samples](cpu9.tsv).

| Source form | CPU 5 control → candidate (ms) | CPU 9 control → candidate (ms) | CLI Callgrind instructions at 8,000, less zero |
|---|---:|---:|---:|
| Explicit match | 16.727 → 13.187 | 14.596 → 13.255 | 29.87M → 25.19M |
| Function clauses | 9.622 → 9.973 | 9.035 → 10.781 | 20.97M → 20.97M |

The elapsed clause measurements prompted a second check. On CPU 4 a single ThinLTO runner executed each object with a fixed input of 100,000 and a 256 MiB initial heap. This counts list construction and execution in the same process. Seventeen interleaved rounds showed the explicit match falling from 367.72M to 313.22M user instructions and 61.20M to 51.47M user cycles. The clause controls produced byte-identical objects of 823 bytes and both used 261.31M instructions. The measured task times for those identical objects were 15.86 and 15.84 ms. The two-CLI timing difference on function clauses cannot be attributed to different instructions in the measured function. [Match source](runner-decision.mdk.txt), [clause source](runner-clauses.mdk.txt), [runner counts](runner-hardware.tsv), [linked CLI counts](cli-instructions.tsv).
