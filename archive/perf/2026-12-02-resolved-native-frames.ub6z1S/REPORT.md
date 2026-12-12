# Reusing a resolved native callback in the VM

The linked VM used 18.6% fewer instructions during 32 pre-parsed SQLite queries on a 150-row database. Scanning 128 times took 18.4% less elapsed time on CPU 8 and 8.9% less on CPU 9. Each query read the table through the project's Medaka SQLite implementation. The same change reduced the cost of compiled callbacks in the byte parser and dictionary forwarder. [SQLite workload](cost.mdk.txt)

The VM resolves a dynamic call to check its arity and ownership. If application fills a native frame, its last word is the underlying closure and its argument slots hold the saturated arguments. The dispatcher now uses the native entry it just resolved when it enters that frame. Other frame entries perform their usual callable check. Site restoration, argument handling, execution limits and lookup of the current program's adapter still run. [Runtime](../../../runtime/vm/interp.c)

## Application measurements

Each cell is the median time in milliseconds for 128 operations, timed inside the program. Opening the database and parsing the two initial statements happen before the clock starts. The scan alternates an equality filter and a null check. Both the scan and the combined operation returned a total of 4,544 rows, checked against SQLite. Each CPU had a warmup and seven randomized rounds with fresh processes and an independently built native control. [CPU 8 samples](cpu8.tsv) · [CPU 9 samples](cpu9.tsv)

| Operation | CPU 8 parent | CPU 8 revised | CPU 8 native | CPU 9 parent | CPU 9 revised | CPU 9 native |
|---|---:|---:|---:|---:|---:|---:|
| Parse SQL | 99.1 | 117.6 | 6.2 | 109.3 | 86.2 | 5.4 |
| Scan with a parsed query | 662.0 | 540.2 | 32.3 | 622.8 | 567.4 | 28.1 |
| Parse and scan | 751.2 | 663.2 | 43.4 | 765.9 | 682.6 | 36.3 |

Parsing alone was slower on one CPU and faster on the other. The instruction measurement covered a shorter run of each program, with Callgrind collecting only inside `mdk_vm_run`. Parsing 32 times fell from 376.5 million to 328.6 million instructions. The 32 scans fell from 1,947.1 million to 1,584.0 million. In the scan, instructions charged directly to native closure recognition fell from 383.1 million to 191.5 million. A zero-repetition scan, which still opens the database and parses both statements, fell from 22.7 million to 19.8 million. [Execution profiles](callgrind.tsv)

## Other programs

| Whole linked command | Parent instructions, millions | Revised instructions, millions |
|---|---:|---:|
| Fallback parser, 32,768 bytes | 1,313.3 | 1,047.7 |
| Direct parser, 32,768 bytes | 669.3 | 621.0 |
| Option bind, 100,000 calls | 1,440.8 | 1,149.6 |
| Dictionary forwarder, 100,000 calls | 1,857.3 | 1,424.5 |
| Direct list walk, 100,000 elements | 466.3 | 465.0 |
| Four-import startup | 618.8 | 618.8 |

Each count is the median of three hardware counter samples. Every process checked its result. The revised fallback also finished the 1,000,001-byte input, and Memcheck reported zero errors on 2,048 bytes with the repository's Boehm suppressions. Eleven failing callbacks produced byte-identical JSON errors, including source ranges, on eval, the closed VM and the linked VM. [Callback samples](callbacks.tsv) · [Callback timing driver](../2026-12-02-lifted-callback-stack.VVDXDk/measure.py.txt)

## Reproduce

Build and install parent `6e1f122f8756b5e2626613eb36c985e21118df61` and the revised runtime separately, with their 60 matching stdlib interfaces. The measured CLI binaries had SHA-256 `739d6f8b465f6697bda59060f07b83fc1038d3d37aa02472f26fb066b8fd5581` and `7bc6aa879eb2cb0fae18b3727d3b81b1cd8cc5aafee8ca429e6a2ee80a087b98`. Run the following in this report's directory. The first command prints a scratch directory with the database and program for the profile. Repeat the timed command on CPU 9 and the profiling command with each installation as `INSTALL`. The timing driver sets the collector to one marker and a 256 MiB initial heap. Every VM warmup requires the linked route. [Measurement driver](measure.py.txt)

```sh
taskset -c 8 python3 measure.py.txt "$BEFORE" "$AFTER" "$CHECKOUT" cost.mdk.txt "$SCRATCH"
MEDAKA_STRICT=1 MEDAKA_ROOT="$INSTALL" MEDAKA_VM_LINK=require GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=268435456 valgrind --tool=callgrind --collect-atstart=no --toggle-collect=mdk_vm_run "$INSTALL/medaka" run --engine=vm "$RUN/sqlite/cost.mdk" "$RUN/input.db" scan 32
```
