# Packed source files in long-lived VM processes

Loading a second bytecode object could change the filename printed by a native trap in the first. Each load also retained a file table sized for the largest packed ID until process exit. With program-owned tables, a trap in the first object reports its own filename after either load order. A nested native callback returns to its caller's file table. Source paths are slices of the object's bytecode image and their lifetime follows the program.

## Measurements

Median peak process RSS in KiB, five fresh Linux processes per cell. The two binaries alternated order on successive laps. Both loaded the same tiny object with one source row and no user initializer work, released its handle after each load and explicitly collected every 16 loads. The first user ID in the linked CLI is 4097. ID 65535 is the unsigned 16-bit maximum.

| Loads | File ID | Parent | Program-owned |
| ---: | ---: | ---: | ---: |
| 1 | 4097 | 3688 | 3540 |
| 128 | 4097 | 7692 | 3596 |
| 128 | 65535 | 69704 | 3668 |

[Raw samples](rss.tsv) contain the process high-water marks from Linux procfs. RSS includes the runtime and collector. The probe measures repeated object loads and does not estimate memory pressure from concurrent compiler builds.

## Reproduction

Use parent `d7da2af39` and the revision containing this report, on Linux with clang, pthreads and Boehm GC. Set `probe` to the absolute path to [the probe](reload.c.txt) in the candidate checkout. Build once in each checkout root. The probe supplies the two fixed filenames of its native host.

```sh
clang -std=c11 -O2 -pthread -I. -Iruntime -x c "$probe" runtime/vm/*.c runtime/medaka_rt.c runtime/medaka_process.c -lgc -lm -o reload
GC_INITIAL_HEAP_SIZE=4194304 ./reload 1 4097
GC_INITIAL_HEAP_SIZE=4194304 ./reload 128 4097
GC_INITIAL_HEAP_SIZE=4194304 ./reload 128 65535
```

The package loader fixture checks the independent host files, sparse holes, highest ID, and overlapping IDs across two simultaneously live objects, including nested entry through a native callback.
