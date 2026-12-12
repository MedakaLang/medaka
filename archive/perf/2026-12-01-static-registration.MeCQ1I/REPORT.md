# Registering the compiler's static cells on startup

The installed CLI registers 33,226 static cell descriptors before executing the user's code. The descriptor array contains 29,632 distinct addresses. Sorting by the address bytes that vary reduced registration from 21,379,635 to 4,305,542 Callgrind instructions. An already sorted table now passes through the validation and duplicate checks in one traversal each.

## Installed command

Both binaries carried the same Medaka source fingerprint, b70e7b68fb8cba90e4110e9148f3c4133a8681d547fcf930164ec3bbda913f7c. The parent used the registry from 6f62fc556. The parent and candidate executable SHA-256 digests were 9d8e492d152fb7f8484995a34e8eb6b5c8866f44f630478cc9aa9f22ca70312d and 37ecfc6d9c68f6a01d00f2e5c8259d6d4cc5958fb7faa32cbe18d307e0e986e0.

Each sample launched a new process with the default collector. We alternated arm and case order, checked stderr and stdout, enabled MEDAKA_STRICT, and verified the linked VM selected user-only lowering in both installations. Wall time includes process launch. Medians comprise 15 pairs for elapsed time and peak RSS and seven separate pairs for perf user-space instructions and cycles. The runs used warm filesystem caches on a shared x86-64 Linux host. [Individual samples](installed-samples.tsv)

| Input | Elapsed, parent → candidate | Instructions, millions | Cycles, millions | Peak RSS, KiB |
|---|---:|---:|---:|---:|
| Four imports | 279.81 → 270.31 ms | 911.12 → 895.20 | 586.92 → 567.14 | 155,444 → 155,608 |
| Fibonacci at zero | 92.04 → 94.54 ms | 254.59 → 238.91 | 151.12 → 148.93 | 76,736 → 76,736 |

The instruction saving persisted on both workloads. The small-input median elapsed time rose by 2.50 ms. The candidate requests a temporary descriptor array for large unordered segments, 531,616 bytes for this image. If that request fails it falls back to qsort.

Run `medaka run --engine=vm test/stage_count_fixtures/startup4.mdk` for the four-import case. The small-input case runs the following file with `medaka run --engine=vm fib.mdk 0`.

```medaka
fib : Int -> Int
fib n = if n < 2 then n else fib (n - 1) + fib (n - 2)

main = match args ()
  [n] => println (fib (optionOr 0 (stringToInt n)))
  _ => println 0
```

## Isolated registration

From this directory, supply an unstripped x86-64 ELF CLI and the checkout to measure. Use the same extracted rows for both arms. The probe checks each registered length and rejects an interior address. Callgrind collects only during registration.

```sh
python3 extract-rows.py.txt "$CLI" /tmp/cell-rows.bin
python3 registry-probe.py.txt "$CHECKOUT" /tmp/registry-probe
valgrind --tool=callgrind --collect-atstart=no --toggle-collect=mdk_register_static_cells /tmp/registry-probe /tmp/cell-rows.bin
valgrind --leak-check=full --error-exitcode=89 /tmp/registry-probe /tmp/cell-rows.bin
```

Each arm checked 140,475 row occurrences across the image, sorted and reverse order, identical and scattered addresses, skipped address bytes and shuffled arrays bracketing the 256-row threshold. Ten Memcheck runs across the two arms and five input shapes reported zero errors and zero lost bytes. The immutable registered segment remains reachable for the process lifetime. The runtime fixture also passed at -O0 and -O2 with both collector interior-pointer configurations. [Isolated Callgrind counts](registry-counters.tsv)
