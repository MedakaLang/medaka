# Reusing VM frames across exact tail calls

The linked VM executed 6.0% fewer user instructions for a direct list walk and 6.5% fewer for list construction followed by summation. A captured callback fold saved 2.3%, and Fibonacci saved 0.3%. These figures subtract the same program's zero-input instruction count. Each figure is the median of five hardware-counter rounds with the linked package required. [Instruction samples](instructions.tsv)

An exact tail call already places its outgoing arguments above the current frame. When the destination has the same number of slots, the interpreter can copy the arguments down, clear the old locals, closure and outgoing arguments together, and resume dispatch with the new function. This works between different functions as well as for self recursion. Functions with different frame widths continue through the resizing path. OCaml's APPTERM family also moves arguments into the retiring frame. Medaka's collector scans its operand buffer, so vacated roots must be cleared. [OCaml interpreter](https://github.com/ocaml/ocaml/blob/5.3.0/runtime/interp.c#L493-L538)

| Freshly linked CLI, kernel time in ms | CPU 7 before | CPU 7 after | CPU 9 before | CPU 9 after |
|---|---:|---:|---:|---:|
| Walk a list | 10.38 | 9.91 | 11.30 | 9.62 |
| Construct and sum | 15.16 | 14.60 | 16.57 | 13.80 |
| Fold with a captured callback | 17.32 | 16.77 | 16.57 | 16.91 |
| Fibonacci 30 | 77.95 | 73.67 | 90.14 | 76.00 |

These are medians of 17 shuffled paired rounds after two warmups per CPU on the shared Debian x86-64 build host. The counter, rotating arguments and mutually recursive functions each ran 400,000 iterations on two additional CPUs. The rotation and mutual recursion medians improved on both. The self counter was 4.6% slower on CPU 8 and 10.8% faster on CPU 10. The Fibonacci timing moved much more than its instruction count. Wall-time differences on this machine should be read alongside the retired instruction counts. [CPU 7](cpu7.tsv), [CPU 9](cpu9.tsv), [loop samples](loops.tsv)

## Execution in isolation

The two builds used the interpreter at `e12539dd5dbc30a60e48fa3145fdc552f475639a` with and without the equal-width path. Callgrind measured identical closed bytecode under each runtime, collecting only `mdk_vm_run`. With a 256 MiB initial heap, the closing Boehm allocation count minus its count immediately before entry was 8,816 bytes for each run. Each variant produced the expected integer, executed the same number of VM steps and peaked at three frames and eleven words. The equal-width change reduced Callgrind instructions from 190.0 million to 162.4 million in both the self counter and mutual recursion, and from 214.8 million to 187.2 million in the rotation. The self-only variant improved the counter but left mutual recursion close to its original cost. Rebuilding every tail frame with a single general move saved fewer instructions in all three loops. [Callgrind and allocation measurements](callgrind.tsv)

For the public runs, copy each loop fixture to a file ending in `.mdk` and run `MEDAKA_STRICT=1 MEDAKA_VM_LINK=require taskset -c 8 ./medaka run --engine=vm FILE.mdk 400000`. The output is the answer followed by seconds inside the loop. The other four programs use the inputs and commands from the callback-buffer measurement. For the isolated runs, keep the same function definitions and replace the argument-reading main with the call at 400,000 iterations, then build a closed probe object and use the VM profile harness. [Counter](self.mdk.txt), [mutual recursion](mutual.mdk.txt), [argument rotation](rotate.mdk.txt), [list and Fibonacci workloads](../2026-12-02-vm-callback-buffers.aTPLoYQ6/REPORT.md), [VM profile harness](../../../test/vm/profile.c)

For each of single-function and mutually recursive calls, 36,400 combinations of input, step budget, frame limit and word limit produced identical values or fault reasons, function indexes and offsets. A nullary tail-call regression checks that the next activation cannot read a stale local slot.
