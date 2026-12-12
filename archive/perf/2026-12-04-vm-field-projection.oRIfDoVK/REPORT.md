# VM field projection

The linked VM previously checked whether a value was a tuple or list, then looked up its constructor and checked the allocation again. FIELD_GET now obtains the heap or registered-static cell size once. A constructor must fit in full before any of its fields can be read. Dictionary projection retains its own ownership check.

## Saved program results

Both field readers ran in the same x86-64 executable in each of 16 placements of native code and static data. The runner loaded the same saved bytecode for each pair and checked every output. The percentages are median within-placement changes. The gzip case verifies all 65,536 decompressed bytes, and the SQL parser checks 87 round trips, 38 rejections and 12 rendered shapes.

| Workload | User instructions | User cycles |
|---|---:|---:|
| SQL parser | −7.71% | −3.32% |
| gzip | −7.31% | −10.67% |
| Generic Fibonacci 25 | 0.00% | +0.20% |
| Typed Fibonacci 25 | 0.00% | −0.03% |

The SQL and gzip instruction reductions held at every placement. An earlier installed experiment had recorded a generic Fibonacci instruction regression with two separately linked executables. The earlier trial also changed a general cell helper. This version confines the new size lookup to projection. [Paired hardware counters](paired-layouts.tsv) · [Earlier experiment](../2026-12-03-vm-fields-and-patterns.nusngv8G/REPORT.md)

At one fixed placement, full PDS repository verification used 0.63% fewer instructions and 4.44% fewer cycles. The representative subset used 0.62% fewer instructions and 0.90% fewer cycles. Five shuffled rounds per arm compared the complete output to the native transcript. [Repository samples](saved-repositories.tsv)

## Field and GC checks

The reference matrix tried 960 projections per run across six headers, eight storage lengths, heap and static storage, and ten field indices. It checked the result or refusal against the actual word capacity, including the complete constructor bound. The parent and candidate matched at O0 and O2 with interior pointers disabled, enabled and incremental GC. The ARM64 candidate passed under emulation in all three modes. Boehm GC's allocation rounding changes how many projections fit. The observed selection counts were 159 or 176, and each matched the extent oracle for that run.

The runtime self-test and dictionary, global and result ownership tests passed at O0 and O2. The static table test covers a truncated registered constructor and the largest field index. Memcheck found zero address errors in the field matrix with undefined-value checks disabled and the existing conservative-GC stack suppression. [Projection matrix and build instructions](../2026-12-03-vm-fields-and-patterns.nusngv8G/REPORT.md)

## Installed source commands

A normal Linux x86-64 build and distribution passed the 60-interface freshness check, all 56 bytecode tests, all 84 VM driver tests and 30 command comparisons. The candidate executable has SHA-256 `8ff0a09df585016d69dfb3c7e25cdb3c70b0efee8b3575a6ad809e2829a31011`. The control used the GitLab release at c619673e3. Each executable used its own installed libraries. The table gives medians of seven fresh processes for elapsed time and five for user instructions.

| Source command | Control | Field change | User instructions |
|---|---:|---:|---:|
| Four imports | 195.08 ms | 206.09 ms | -0.02% |
| Typed Fibonacci 25 | 75.12 ms | 77.32 ms | -0.01% |
| SQL parser | 1,395.73 ms | 1,465.87 ms | -2.35% |
| gzip | 1,065.87 ms | 1,001.05 ms | -3.15% |
| Representative repositories | 5,161.59 ms | 5,058.31 ms | -0.38% |
| Full repositories | 9,499.29 ms | 9,996.43 ms | -0.43% |

The installed gzip command improved on both measures. SQL and full repository verification retired fewer instructions and took longer in this sample. The four-import and Fibonacci instruction counts moved by at most 0.02%. These shared-host measurements establish no general elapsed-time improvement for source commands. [Elapsed samples](installed-wall.tsv) · [Hardware counters](installed-hardware.tsv)
