# Checking static cell address bounds before binary search

The linked VM took 189,917,541 instructions to execute the 8,192-byte fallback parser on `43301ba210375ae0fb20123b430846f1b1a0a884`. A prototype that compared a key with each registered segment's first and last addresses before binary search took 196,147,358 instructions, 3.3% more. Both returned `8192`. Callgrind collected only during `mdk_vm_run`. The prototype also passed the static cell registry tests at `-O0` and `-O2` under both settings of `GC_ALL_INTERIOR_POINTERS`. We dropped the range check. [Parser](../2026-12-02-parser-transfer-ownership.KWTCTh/choice.mdk.txt)

| Whole linked command | Parent instructions, millions | Prototype instructions, millions |
|---|---:|---:|
| Empty fallback | 478.9 | 478.9 |
| Fallback, 32,768 bytes | 1,230.5 | 1,255.5 |
| Direct parser, 32,768 bytes | 665.8 | 671.9 |
| Option bind, 100,000 | 1,425.0 | 1,462.3 |
| Dictionary forwarder, 100,000 | 1,849.6 | 1,903.6 |
| Four-import startup | 618.8 | 618.8 |

These are median retired user instructions across three runs per installation. The measurements used CPU 10, one GC marker, a 256 MiB initial heap and identical source programs. The driver also recorded seven elapsed times per case and checked the outputs. [Samples](samples.tsv) · [Driver](../2026-12-02-lifted-callback-stack.VVDXDk/measure.py.txt)

To reproduce, build and install two copies of the parent with their own 60 stdlib interfaces. In the prototype insert the following lines before the binary search in the segment loop of `mdk_static_cell_bytes` in `runtime/medaka_rt.c`.

```c
if (key < (uintptr_t)segment->cells[0].address ||
    key > (uintptr_t)segment->cells[segment->count - 1].address) continue;
```

```sh
taskset -c 10 python3 measure.py.txt "$BEFORE" "$AFTER" "$CHECKOUT" "$SCRATCH"
MEDAKA_ROOT="$AFTER" MEDAKA_STRICT=1 MEDAKA_VM_LINK=require GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=268435456 valgrind --tool=callgrind --collect-atstart=no --toggle-collect=mdk_vm_run "$AFTER/medaka" run --engine=vm choice.mdk 8192
```
