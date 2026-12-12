# Resolving unary-call operands during bytecode loading

On this x86-64 build box, the public linked VM computed Fibonacci 35 in 796 ms, down from 975 ms. The smaller Fibonacci 25 command took 70 ms on both revisions. Resolving the operands once helps programs that execute the same call many times. It leaves most of the cost of starting a small program in place. [All public command samples](public.tsv)

The baseline is `c7f7619362e0cfc16559ab9b9c3be4283014ba8f` and the change is `110159e0ffade4e619fcf82600cc719ad74bfd0f`. Both contain the same frontend, bytecode instruction set and native library. The loader already recognizes local unary calls whose argument is a local slot combined with an integer constant. After validation it now stores the constant, operator, original slot, source location, callee and return offset in an object-owned table. Dispatch uses the table on that path. The original instructions inside the sequence remain valid branch destinations. [Runtime implementation](../../../runtime/vm/interp.c) · [MedakaLang/medaka#5208](https://github.com/MedakaLang/medaka/issues/5208)

## Execution

| Fixed bytecode workload | Baseline user instructions | Revised user instructions | Baseline ms | Revised ms |
|---|---:|---:|---:|---:|
| Fibonacci 25 | 102,116,548 | 95,075,812 | | |
| Non-tail recursion, depth 8,000 | 4,898,442 | 4,666,666 | | |
| Tail recursion, 8,000 | 3,432,002 | 3,432,002 | | |
| Count a list of 8,000 | 20,313,954 | 20,313,954 | | |
| Construct and sum 8,000 elements | 18,188,283 | 18,188,283 | | |
| Fibonacci 35 | | | 755.9 | 629.1 |
| Count a list of 320,000 | | | 50.6 | 50.7 |
| Tail recursion, 640,000 | | | 17.3 | 17.1 |

The elapsed columns include loading an existing object in the C probe. They give medians of nine shuffled, paired runs after two warm-ups on logical CPU 7. A second run on CPU 9 put Fibonacci 35 at 755.5 and 644.2 ms. Callgrind counted only execution inside `mdk_vm_run`. Each pair returned identical output, instruction steps, peak frame count and peak word count. Storing decoded operands for integer branches as well made the tail control slower on both CPUs. A full dispatch table and a direct shortcut into the callee frame also failed to give a consistent elapsed-time improvement. [CPU 7 samples](cpu7.tsv) · [CPU 9 samples](cpu9.tsv) · [Callgrind counts](instructions.tsv)

On this machine each decoded row occupies 32 bytes. Fibonacci uses two rows and reserves eight (256 bytes). The non-tail depth probe uses one row in the same initial capacity. The tail and list controls allocate no table. A 260-function test uses 259 rows and reserves 512 (16 KiB).

## Public command

| Fresh process, median ms | Baseline VM | Revised VM | Native |
|---|---:|---:|---:|
| Four imports | 177.9 | 174.0 | |
| Fibonacci 0 | 62.2 | 64.4 | 2.5 |
| Fibonacci 25 | 70.0 | 69.6 | 2.8 |
| Fibonacci 35 | 974.8 | 795.6 | 50.1 |

Each installation contained its own compiler, runtime, stdlib and 59 interfaces generated with `medaka interface write --stdlib`. Fifteen shuffled fresh runs on CPU 7 followed two warm-ups. Both engines used the same project directory, inputs and arguments. The VM ran with `MEDAKA_STRICT=1`, `MEDAKA_VM_LINK=require`, `MEDAKA_ROOT` pointing to the installation and `GC_INITIAL_HEAP_SIZE=268435456`. Each VM program first demonstrated `path=linked` with the link report enabled. Timed runs compared exact stdout, empty stderr and successful exits. The native executable was built once from the same Fibonacci source. These revisions predate the separate manifest lookup improvement. [Fibonacci source](../2026-12-02-vm-direct-call-ranges.Nne5jo/argument-fib.mdk.txt) · [Four-import source](../../../test/stage_count_fixtures/startup4.mdk)

## Reproduction and fault checks

For the fixed-object measurements use the source fixtures from the direct-call range study, replacing the numeric workload size for the elapsed samples listed above. Generate each object once with `MEDAKA_VM_LINK=closed medaka test --vm-probe build input.mdk entry input.mdk`. Build the C probe from each revision with Clang 21 and run the same object and numeric entry against both binaries. [Bytecode input fixtures](../2026-12-02-vm-direct-call-ranges.Nne5jo/REPORT.md)

```sh
clang-21 -std=c11 -O2 -g -fno-lto -pthread -Iruntime -Iruntime/vm \
  test/vm/profile.c runtime/vm/*.c runtime/medaka_rt.c runtime/medaka_process.c \
  -lgc -lm -ldl -o probe
GC_INITIAL_HEAP_SIZE=268435456 valgrind --tool=callgrind \
  --collect-atstart=no --toggle-collect=mdk_vm_run ./probe entry.bco "$(cat entry)"
```

A 69,120-case comparison varied arithmetic, scalar versus heap operands, callee slots, located versus unlocated calls, and all three execution limits. It compared results, instruction steps and stack peaks on success and the function, byte offset, reason and stack-limit flag on failure. In the 260-function regression the correct result is 33,930. Deliberately truncating the table index to one byte made it hit the stack limit. Both unmodified optimization levels passed the runtime suite, and the VM scaling gate passed three workload sizes for each of its three workload shapes. [Regression case](../../../compiler/backend/bc_vm_test.mdk)
