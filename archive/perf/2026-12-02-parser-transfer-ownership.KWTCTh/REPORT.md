# Checking transfer buffers during nested parser callbacks

The linked VM took 14.23 billion instructions to scan 64,000 bytes with `byteparser.orElse`. Checking a normal transfer buffer without searching every suspended VM stack reduced that to 1.94 billion. After subtracting startup, the revised parser took about 22,830 instructions per byte from 4,000 through 64,000 bytes. It returned the input length at every size. [Parser](choice.mdk.txt) · [Measured counters](scaling.tsv)

| Input bytes | Earlier million instructions | Revised million instructions |
|---:|---:|---:|
| 0 | 478.9 | 478.8 |
| 4,000 | 618.3 | 570.2 |
| 8,000 | 853.8 | 661.4 |
| 16,000 | 1,612.7 | 844.1 |
| 32,000 | 4,282.6 | 1,209.4 |
| 64,000 | 14,230.2 | 1,939.8 |

A parser without the alternative took 845.6 and 844.7 million instructions at 64,000 bytes. The closed VM ran the alternative in 3.48 and 3.47 billion instructions. In a separate comparison the linked VM scanned 32,000 bytes in 1.11 billion instructions before the package acquired raw callback entries. The repeated ownership search was a regression in the callback branch. [Direct parser](direct.mdk.txt)

Native stack depth remains a separate issue. The alternative created in the compiled library tail-calls its bytecode fallback through a captured closure. Valgrind Massif sampled peak stacks of 520,072 and 4,149,280 bytes at inputs 256 and 2,048 before the ownership change, and 525,200 and 4,146,224 after. The revision preserves the checks on size, exact heap base and ownership. Its O0 and O2 transfer tests cover a vector borrowed from a suspended parent and a separately owned uncollectable vector.

## Reproduce

Build the baseline at `90c076d974da233b035f71b483015876b0d9ef59` and that revision with the ownership change. The installed executables had SHA-256 `943f5c14cc0206070395636e72df2c8c074bc34c6b1b28daa0043833d5b5ce0d` and `0f8bd33420c730580826abd6a5f64510f06212cb39d8eaecf085aada1050cfbb`. Each used its own runtime, stdlib and 60 installed interfaces. Copy the fixtures to `.mdk` files in a project. With `MEDAKA_ROOT` pointing to each installation, set `MEDAKA_STRICT=1`, `GC_MARKERS=1`, `GC_INITIAL_HEAP_SIZE=268435456` and `MEDAKA_VM_LINK=require`. The counters include starting the CLI and running the entire parser. One sample per build and size was collected on the shared Linux host. The native samples in both series ran the same prebuilt executable.

```sh
taskset -c 9 perf stat -e instructions:u,cycles:u,page-faults "$MEDAKA_ROOT/medaka" run --engine=vm choice.mdk 64000
valgrind --tool=massif --stacks=yes --time-unit=i --max-snapshots=150 "$MEDAKA_ROOT/medaka" run --engine=vm choice.mdk 2048
```

The previous study's other workloads ran in nine shuffled rounds after warmup. The `option`, `optionOrElse` and `compose` loop medians improved on both CPUs. The compiled list fold took 5.2% longer on CPU 7 and 2.7% less time on CPU 9. The startup control varied from 0.8% faster to 7.1% slower. [CPU 7](cpu7.tsv) · [CPU 9](cpu9.tsv) · [Callback workloads](../2026-12-02-package-tail-callbacks.t35R0V/REPORT.md)
