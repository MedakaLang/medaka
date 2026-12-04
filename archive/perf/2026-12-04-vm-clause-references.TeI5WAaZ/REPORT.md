# Collecting references in wide Core clauses

A fresh linked VM run of the PDS insertion command with zero inserts allocated 237 MiB less during VM preparation and execution. Across two CPUs the whole command retired 7.0% fewer user-mode instructions. The four-import script's instruction count moved by 0.01%.

## Change and scope

The bytecode backend walks the Core expression tree to find the names a module takes from outside. Appending each node's names to an accumulated immutable list copied all prior names. The revised walk prepends each name and reverses the result once per clause. Patterns, multiple names belonging to a single node, repeated references and sibling clauses retain their original order. This change affects preparation of the linked program.

Control source `53bb1ad695b38603b2cc0f172389b15c3b6b3584`, candidate source `e2ccc59c20d08e7afe6557d9cf9b0bf46ca1af20`. Both release archives were built with `scripts/make_dist.sh` and contained 60 installed stdlib interfaces. The candidate executable was built before committing that source, and its version therefore reads `53bb1ad69-dirty`. The control executable SHA-256 is `314b1e14a6cc00fde662aef1062e3ac9a3e7e7821e0cb9e357f783efa6b5e327`. The candidate is `395748e140463425069cd7bf0b19be7b893242b8da748b1b40965703bb1a6044`.

## Allocation scaling

A tuple containing alternating references to two foreign names always produced the same sorted pair. Allocation covers the call to `foreignNames` after constructing the input.

| References | Control bytes | Candidate bytes |
|---:|---:|---:|
| 256 | 1,547,312 | 145,408 |
| 512 | 5,619,152 | 307,200 |
| 1,024 | 21,639,952 | 636,896 |
| 2,048 | 85,161,040 | 1,327,776 |

With the new regression tests applied to both source revisions, the order test passed on both. Doubling the width from 512 to 1,024 breached the test's threefold allocation ceiling on the control. The candidate passed both tests.

## Installed commands

Values are medians. Instructions cover the whole process. Allocation covers the phase named `eval` by `MEDAKA_PERF`, which includes VM preparation. Fresh-process elapsed times include loading and checking. The two CPU columns are separate randomized runs on the same shared Linux host.

| Workload | Phase allocation, MiB, control → candidate (CPU 8) | Whole-command instructions, change (CPU 8 / 10) | Elapsed ms, control → candidate (CPU 8 / 10) |
|---|---:|---:|---:|
| PDS insertion, zero records | 991.25 → 754.12 | −7.02% / −7.02% | 3892 → 3319 / 3597 → 3222 |
| PDS insertion, 1,000 records | 1543.54 → 1306.42 | −2.05% / −2.06% | 6641 → 5754 / 5733 → 5461 |
| PDS Merkle tree vectors | 182.08 → 167.03 | −5.53% / −5.55% | 660 → 670 / 629 → 610 |
| SQLite parser corpus | 415.72 → 399.82 | −0.46% / −0.47% | 1520 → 1526 / 1446 → 1429 |
| Four-import script | 21.55 → 21.56 | +0.01% / +0.01% | 201 → 201 / 189 → 196 |

Independent peak resident memory measurements with ordinary GC settings gave 233.0 → 219.8 MiB for zero inserts, 233.5 → 227.0 MiB for 1,000 inserts and 156.4 → 156.4 MiB for SQLite. These are medians over five fresh processes on CPU 6. The 237 MiB cumulative allocation saving includes reclaimed temporaries.

Every measured command required the linked route. Each arm reported zero library bytecode frames and user-only lowering. The vector fixture matched a separately compiled native executable byte for byte. Both insertion cases checked the actual record count. SQLite checked all three groups of results, and the short script printed the expected line.

## Reproduction

Build each revision in its own worktree with `make medaka`. Use `sh scripts/make_dist.sh <absolute-output-directory>` in each worktree and extract each archive into its own directory. The scripts take absolute paths and require Linux CPU affinity. Substitute available CPU numbers. Use a fresh scratch directory for the probe.

```sh
cp "$report/probe.mdk.txt" "$scratch/probe.mdk.txt"
python3 "$report/probe.py.txt" "$control_source" "$control_install" "$scratch" control
python3 "$report/probe.py.txt" "$candidate_source" "$candidate_install" "$scratch" candidate
python3 "$report/measure.py.txt" "$control_source" "$control_install" "$candidate_install" "$scratch/first" --cpu 8
python3 "$report/measure.py.txt" "$control_source" "$control_install" "$candidate_install" "$scratch/repeat" --cpu 10
python3 "$report/rss.py.txt" "$control_source" "$control_install" "$candidate_install" "$scratch/memory" 6
```

The timing and instruction harness uses one GC marker, checks all outputs, shuffles workload and arm order, and runs three allocation and hardware-counter samples and five elapsed-time samples per arm. The separate RSS harness checks outputs and shuffles both orders using the default collector. Raw observations are in [cpu8.tsv](cpu8.tsv), [cpu10.tsv](cpu10.tsv) and [rss.tsv](rss.tsv).
