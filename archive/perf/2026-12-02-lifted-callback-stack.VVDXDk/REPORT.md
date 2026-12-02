# Native stack use by a compiled parser closure

The linked VM completed a 1,000,001-byte scan with `byteparser.orElse` and returned `1000001`. The parent build failed on that input with `E-STACK-OVERFLOW`. The first parser rejects each input byte, so the closure returned by `orElse` repeatedly calls the fallback parser with its captured state. The change gives that closure a VM entry that can transfer its tail call to the existing compiled `runBP` export.

| Parser | Input bytes | Parent peak stack, bytes | Revised peak stack, bytes |
|---|---:|---:|---:|
| Fallback | 256 | 520,072 | 54,584 |
| Fallback | 2,048 | 4,149,280 | 54,584 |
| Direct | 256 | 30,904 | 16,552 |
| Direct | 2,048 | 30,904 | 18,776 |

Valgrind Massif sampled peak stack use across the whole process. In a separate wall-clock run the revised fallback finished the million-byte input in 2.47 s and the direct parser in 0.72 s. The package gate also checks a successful first alternative and two closures with different captures. Three failing parsers preserved the same JSON fault and source range across eval, the closed VM and the linked VM. [Fallback parser](../2026-12-02-parser-transfer-ownership.KWTCTh/choice.mdk.txt) · [Direct parser](../2026-12-02-parser-transfer-ownership.KWTCTh/direct.mdk.txt)

Memcheck reported zero errors on the 2,048-byte fallback with the [repository's Boehm suppressions](../../../sqlite3/test/gc.supp). Four contexts were suppressed.

Each lifted callback has one body shared by the ordinary and VM entry points. Emitting both bodies independently in an intermediate implementation produced 1, 7, 31 and 127 VM entries at nesting depths 1, 3, 5 and 7. Sharing the body produced 1, 3, 5 and 7 entries. At depth 7, emitted IR fell from 1,895,356 to 1,531,161 bytes, including package support. Clang compiled it at both `-O0` and `-O2`.

## Execution cost

| Whole command | Parent ms | Revised ms | Parent instructions, millions | Revised instructions, millions |
|---|---:|---:|---:|---:|
| Fallback, empty | 141.09 | 142.79 | 478.9 | 478.9 |
| Fallback, 8,192 bytes | 202.19 | 189.89 | 666.8 | 687.5 |
| Fallback, 32,768 bytes | 313.83 | 253.05 | 1,230.6 | 1,313.3 |
| Direct parser, 32,768 bytes | 174.49 | 156.20 | 665.8 | 669.3 |
| Four-import startup | 190.10 | 218.15 | 618.8 | 618.8 |
| Option bind, 100,000 | 208.29 | 187.66 | 1,425.0 | 1,440.8 |
| Dictionary forwarder, 100,000 | 216.82 | 224.53 | 1,849.6 | 1,857.3 |
| Direct list walk, 100,000 | 93.28 | 85.67 | 466.3 | 466.3 |
| Compiled fold with callback, 100,000 | 108.89 | 124.84 | 536.4 | 536.4 |

The 32,768-byte fallback retired 6.7% more user instructions. The table gives medians from two complete release installations on one shared Linux host, with one warmup, seven elapsed samples and three independent perf samples, shuffled across both installations on CPU 9. Other builds ran during sampling. The four-import control took 28 ms longer with the same instruction count, so elapsed-time changes of that size are difficult to attribute here. Every warmup checked the linked route. Every timed run checked the answer. [Raw samples](samples.tsv)

## Reproduce

Build the parent at `43301ba210375ae0fb20123b430846f1b1a0a884` and this revision with their corresponding emitters, runtimes and 60 installed stdlib interfaces. The installed binaries had SHA-256 `432ab1ea5a7f9c9d96207d5377ec94cba0e578646d1ac2af2efb07278f09f9a7` and `739d6f8b465f6697bda59060f07b83fc1038d3d37aa02472f26fb066b8fd5581`. Use the fixture names above as `.mdk` files in a project for the stack measurements. The timing driver sets the collector and link policy and copies its fixtures. [Timing driver](measure.py.txt)

```sh
taskset -c 9 python3 measure.py.txt "$BEFORE" "$AFTER" "$CHECKOUT" "$SCRATCH"
MEDAKA_ROOT="$AFTER" MEDAKA_STRICT=1 MEDAKA_VM_LINK=require GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=268435456 valgrind --tool=massif --stacks=yes --time-unit=i --max-snapshots=150 "$AFTER/medaka" run --engine=vm choice.mdk 2048
```
