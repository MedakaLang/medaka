# Passing a U64 shift result directly to its next arithmetic instruction

The public U64 shifts in PDS use literal counts. After guarded forwarding, those calls become VM instructions. A shift followed immediately by U64 arithmetic can pass its result as 64 raw bits. The load-time rule marks the shift as the start of the existing arithmetic sequence. A shift takes an Int count, so it only starts a sequence. A jump to the operation after the shift still enters that operation normally. [Guarded forwarding](../2026-12-04-guarded-forwarding.am1PqM5I/REPORT.md)

## Application allocations

Both hosts executed the same PDS object against the compiled standard library that the object names. They matched the native transcripts. On the full corpus, 9,357,459 fewer U64 results reached the box allocator. On the representative corpus the reduction was 3,663,169. The count was taken at the common box allocator. [Counts](allocation-counts.tsv) · [Instrumentation](../2026-12-04-vm-u64-intermediates.XvScYv3R/count-results.py.txt)

The first prototype ran the full bytecode in 5.76 seconds at the median versus 6.08 seconds in a separate control executable. It retired 2.12% fewer instructions in five shuffled pairs. A second comparison used the final shared shift helper. Full and representative PDS retired 2.03% and 2.02% fewer instructions. SQL changed by −0.01%, gzip by −1.79% and generic Fibonacci by +4.10%. The PDS elapsed median improved for the full program and worsened for the representative subset in this cohort. These samples include loading the bytecode and initializing its native package. Source compilation is outside the measurement. [Prototype samples](trial-execution.tsv) · [Revised runtime samples](runtime-execution.tsv)

Callgrind attributed 53,024,161 instructions to `mdk_static_cell_bytes` on generic Fibonacci in the baseline executable and 135,571,753 in the revised executable. Total instructions changed from 2,003,421,267 to 2,085,967,931. The main interpreter function executed 861,644,212 instructions in each. The shift optimization can change static addresses through the link layout even in code that executes no shifts.

To isolate that effect, a single host selected either ordinary shifts or shift sequences at load time. With the same executable layout, full and representative PDS each retired 2.45% fewer instructions over five shuffled pairs. Full PDS took 5.45% less elapsed time at the median. On both Fibonacci fixtures, gzip and SQL the instruction difference was below 0.01%. The four-import fixture used 0.08% more instructions. [Same-executable samples](same-image.tsv)

## Installed compiler

The production distribution contained 60 installed interfaces. Its CLI SHA-256 was `341ce235a895aad83fa20259e14cf94447e36c86bbcadf9a9367b919f3a278d1`. Its source matched `58d974f4f`; the build began before that commit and carries the parent’s dirty version stamp. The baseline CLI SHA-256 was `8716c0003f2147f3b0fcafc2daa451d546f8eb379a90666b9ca97c1ff703e8e8`. Both ran the normal installed source command and checked linked execution.

Across five shuffled pairs on CPU 6, full PDS retired 102.11 versus 99.99 billion instructions (−2.08%), and representative PDS retired 44.92 versus 44.23 billion (−1.54%). Cycles fell by 3.05% and 1.51% respectively. Seven ordinary wall-time pairs on CPU 8 measured full PDS at 10.16 versus 10.06 seconds, and the representative subset at 5.22 versus 5.32 seconds. Four-import instructions changed by less than 0.01%, with elapsed medians of 196.5 and 209.4 ms. Gzip used 2.22% more instructions and took 3.63% longer at the median in the ordinary wall cohort. A separate fifteen-pair run on CPU 7 measured 3.32% more gzip instructions and 0.24% fewer cycles. Generic Fibonacci used 7.14% fewer instructions in that cohort. Executable layout influences these workloads even when they execute no shift sequences. [Installed counters](installed-hardware.tsv) · [Wall samples](installed-wall.tsv) · [Generic Fibonacci and gzip](installed-generic.tsv)

All 944 field and 1,028 scalar reference vectors passed; twelve signed SQLite row IDs survived writing, reading and integrity checking. All eighteen public shift and branch checks passed on the installed compiler, with identical closed and linked narrowing-error diagnostics. [Arithmetic and SQLite driver](../2026-12-04-vm-u64-intermediates.XvScYv3R/vectors.py.txt) · [Public controls](../2026-12-04-guarded-forwarding.am1PqM5I/controls.py.txt)

## Arithmetic and resource limits

The object and integer tests passed under ordinary, incremental and forced collections at both O0 and O2. Memcheck recorded zero address errors with undefined-value checks off and the existing Boehm conservative-stack suppression. The limit fixture ran both branch paths for counts −1, 0, 1, 3, 63 and 64, nine word limits and eighteen instruction limits. All 3,888 results agreed across runtimes and directions, including each reported offset on a limit and the tagged arithmetic answer on success. [Limit fixture](limits.c.txt) · [Boehm suppression](../2026-12-03-installed-library-environment.0jteqh2r/bdw-stack.supp.txt)

## Reproduce

Use the guarded-forwarding source at `583e88fc99a6e0ca9792898652fd0f10fc76247d` for `BASE_SRC` and the shift implementation at `58d974f4ff60aef37d9f7477f861b3a123ac2dc6` for `SRC`. Build both with `make medaka` and package them with `sh scripts/make_dist.sh`. Extract each distribution. The following commands use an empty Linux scratch directory, an absolute `REPORT` path and an installed baseline CLI at `BASE`. The two distributions carry matching package metadata. [Installed comparison and input generator](../2026-12-04-vm-integer-externs.GAxsNgHp/REPORT.md)

```sh
DRIVERS="$SRC/archive/perf/2026-12-04-vm-integer-externs.GAxsNgHp"
python3 "$DRIVERS/inputs.py.txt" "$SRC" "$BASE" "$INPUTS"
MEDAKA_EMIT_HALF=package "$BASE_SRC/medaka_emitter" "$BASE_SRC/stdlib/runtime.mdk" "$BASE_SRC/stdlib/core.mdk" "$BASE_SRC/stdlib" > "$WORK/package.ll"
clang-21 -O2 -x ir -c "$WORK/package.ll" -o "$WORK/package.o"
python3 "$REPORT/build-host.py.txt" "$BASE_SRC" "$WORK/package.o" "$WORK/host-control"
python3 "$REPORT/build-host.py.txt" "$SRC" "$WORK/package.o" "$WORK/host-product"
python3 "$REPORT/measure-bytecode.py.txt" "$SRC" "$BASE" "$WORK" "$INPUTS" "$GENERIC" 4
python3 "$DRIVERS/measure.py.txt" "$SRC" "$BASE" "$CANDIDATE" "$INPUTS" "$INPUTS" "$COUNTERS" --mode hardware --cpu 6 --rounds 5
python3 "$DRIVERS/measure.py.txt" "$SRC" "$BASE" "$CANDIDATE" "$INPUTS" "$INPUTS" "$WALL" --mode wall --cpu 8 --rounds 7
```

`GENERIC` is the unannotated Fibonacci source written by the [installed generic Fibonacci driver](../2026-12-04-prepared-layout-collisions.B0WFDGNY/distribution.py.txt). The bytecode host uses the repository's split-package runner with an instruction allowance of two billion for the full PDS corpus.
