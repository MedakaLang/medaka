# Manifest discovery and VM startup

Looking for an absent `medaka.toml` used to list every name in the directory. A single directory with 16,000 unrelated files added 98 million user instructions to `medaka run`. Checking for the entry directly removes that dependency while still reporting an unreadable manifest when the entry is a dangling or looping link. Against the packaged baseline, median four-import startup fell from 333 ms to 169 ms in a checkout with wide ancestor directories. The project target is under 100 ms. [Interpreter acceptance criteria](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance)

## Public workloads

| Program | Baseline ms | Revised ms | Baseline user instructions, millions | Revised user instructions, millions |
|---|---:|---:|---:|---:|
| Four imports | 332.79 | 168.60 | 952.38 | 725.01 |
| Fibonacci 25 | 221.27 | 63.18 | 569.30 | 343.69 |
| Regex census | 333.61 | 173.97 | 1,105.29 | 877.93 |
| TOML grouping | 370.00 | 201.12 | 1,233.96 | 1,006.55 |

Both installations ran the same source and arguments from the same directory hierarchy. Wall times are medians of 21 fresh processes after two warm-ups. Instruction counts are medians of seven separate `perf stat -e instructions:u` runs. The order of programs and installations was shuffled each round. Each command required linked bytecode, exited zero, emitted empty stderr, and matched the expected stdout. The initial GC heap was 2 GiB and the process was pinned to CPU 7 of the shared Debian x86-64 EPYC 9645 guest. Wall times depend on system load and directory layout. [Individual observations](ports.tsv) and [input programs](../2026-12-02-linked-run-acceptance.xm1fvRlY/REPORT.md#reproduce)

The baseline is the packaged merge-train build for `f8cd69a2dc9ffbcb8bfb6a8931dbab14ed8dda44`. The candidate is a fresh native build of that base with the manifest entry lookup in this change. Both installations used their matching runtime and stdlib and generated the stdlib interfaces before measurement. Callgrind and system-call tracing of the startup regression showed extra directory reads, UTF-8 string processing and allocation while walking up the source path. [Baseline pipeline](https://gitlab.com/medakalang/medaka/-/pipelines/3141204929)

## Isolating directory width

| Unrelated sibling files | Baseline median ms | Revised median ms | Baseline user instructions, millions | Revised user instructions, millions |
|---:|---:|---:|---:|---:|
| 0 | 109.05 | 75.41 | 228.34 | 228.37 |
| 1,000 | 95.13 | 79.08 | 234.45 | 228.37 |
| 4,000 | 105.18 | 75.02 | 252.77 | 228.37 |
| 16,000 | 167.20 | 76.49 | 326.06 | 228.37 |

Create a package root with a `medaka.toml` containing a `[package]` section and `name = "width"`. Under it create four directories, each with a `main.mdk` containing `main = println 42` and the indicated number of empty sibling files. From each directory run the following command using absolute paths. Shuffle the directory order once per round, warm each once and take the median of seven fresh runs. Here wall time includes the perf wrapper. All runs printed exactly `42` and a newline, and the link report confirmed linked user code. The previous packaged compiler from pipeline 3140978173 provides a third arm from before the regression. Its medians ranged from 228.21 to 228.29 million instructions across the same directory sizes. [All three width sweeps](width.tsv)

```sh
env MEDAKA_ROOT="$install" MEDAKA_STRICT=1 MEDAKA_VM_LINK=require \
  MEDAKA_VM_LINK_REPORT="$report" GC_INITIAL_HEAP_SIZE=268435456 \
  perf stat -e instructions:u -- "$install/medaka" run --engine=vm "$PWD/main.mdk"
```

The regression test measures allocation for a missing manifest before and after creating 512 sibling files. The listing implementation exceeded the test's allowance (44,944 bytes against a 20,464-byte ceiling). The direct lookup passed. Public evaluator and VM checks also agreed across eight manifest states, including malformed contents, directories, and live, dangling and looping links. [Manifest tests](../../../compiler/support/manifest_test.mdk)
