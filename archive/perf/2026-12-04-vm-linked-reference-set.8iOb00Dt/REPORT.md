# Reusing the lowered program's external names during VM linking

The linked CLI collected the same set of references three times per user program. It now collects them once and uses that set to classify the program, select its library instances and select native bindings. The session compiler shares the set between its two consumers as well. This saved another 30.7 MiB of preparation and execution allocation on the PDS insertion command. The four-import script's instruction count changed by less than 0.1%.

## Installed commands

The control was `e2ccc59c20d08e7afe6557d9cf9b0bf46ca1af20`, which already includes linear reference collection. The candidate was `171a6fbbdab9584a5b7940ee2e412eaa39d6cbd6`. Both archives were created before committing their respective source edits. Their installed executable SHA-256 values were `395748e140463425069cd7bf0b19be7b893242b8da748b1b40965703bb1a6044` (control) and `78bfe754db8968ccedfd3da2fbb0efd4cb83eb2626ea49de7b7ca298b747ffcb` (candidate).

| Workload | VM preparation and execution allocation, MiB (CPU 8) | Whole-process user instructions, change (CPU 8 / 6) | Elapsed ms, control → candidate (CPU 8 / 6) |
|---|---:|---:|---:|
| PDS insertion, zero records | 754.12 → 723.39 | −1.68% / −1.02% | 3681 → 3519 / 2661 → 2735 |
| PDS insertion, 1,000 records | 1306.42 → 1275.68 | −0.83% / −0.47% | 5754 → 5269 / 4632 → 4574 |
| PDS Merkle tree vectors | 167.02 → 162.17 | −0.97% / −0.98% | 615 → 600 / 500 → 489 |
| SQLite parser corpus | 399.82 → 388.79 | −0.82% / −0.81% | 1517 → 1407 / 1208 → 1174 |
| Four-import script | 21.55 → 21.55 | −0.05% / −0.04% | 204 → 233 / 162 → 161 |

The same Linux host ran both CPU cohorts with one GC marker. Allocation and instruction counts are medians of three fresh processes per arm. Uninstrumented elapsed times are medians of five. Wall times varied with load, particularly on the short script. The evidence supports lower allocation and instruction counts on the larger programs. [CPU 8 samples](cpu8.tsv) · [CPU 6 samples](cpu6.tsv)

## Objects and reproduction

An x86-64 GDB breakpoint captured the complete bytecode object at the public VM load boundary. Each installation used its own verified stdlib, presented under the same name for both runs. The control and candidate produced identical bytes and link reports for all four sources. The PDS insertion object was 1,333,490 bytes. Every case used user-only lowering and had zero bytecode frames from the libraries. Object sizes and hashes can change when source paths change. The comparison checks the two arms within the same invocation. [Object sizes, hashes and link routes](objects.tsv)

Build a distribution for each source and extract it as described in the [allocation report](../2026-12-04-vm-clause-references.TeI5WAaZ/REPORT.md). Use its [measurement driver](../2026-12-04-vm-clause-references.TeI5WAaZ/measure.py.txt) with the same source, both installed roots, a fresh output directory and an available CPU. The driver checks the three SQLite result groups, the four-import output, actual insertion counts and all Merkle tree vectors against native. The object comparison uses this command with the same source and installations. [GDB reproducer](objects.py.txt)

```sh
python3 objects.py.txt "$control_install" "$candidate_install" "$source" "$scratch/objects"
```
