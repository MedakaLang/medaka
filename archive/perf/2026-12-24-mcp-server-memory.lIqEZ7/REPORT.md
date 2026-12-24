# What `medaka mcp` holds in memory on the compiler's own tree

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** measurement, and one rejected attempt (a larger starting heap). No change to the server.
**Sources:** `0cd1e23e4fd2fde5249f74436c90d4de48fa9964` with the change of PR #5904's follow-up
(`compiler/tools/import_hints.mdk`) on top, which does not touch the index.
**Related work:** [the idle return of memory](../2026-12-20-libgc-reuse-busy-empty-blocks.LHaCOn/REPORT.md),
[session checks](../2026-12-24-mcp-session-checks-and-field-uses.yVKvM8/REPORT.md).

## Conclusion

A server that has indexed the compiler's tree and sat idle holds 730 MB, of which
257 MB is live. One check of a module that 210 files depend on raises that to
2.2 GB held and 984 MB live. In both states the server holds about twice its live
data, and the cause is the same: what survives a call is small objects, and they
are spread over blocks that were otherwise full of the call's garbage. The
collector does not move objects, so a block with one survivor in seven stays
mapped.

The peak is higher still: 1.34 GB while the index is built, 3.5 GB during the hub
check. The collector is 42% of the samples of the cold index build.

A larger starting heap does not pay: 2 GiB takes the cold first call from 13.5 s
to 11.0 s and adds 1 GB to the peak.

## Method and controls

- **Workload.** The compiler workspace of the MCP evaluation (`scripts/mcp_bench`):
  523 project files, 17.5 MB of source, and the library. The server ran with that
  directory as its working directory.
- **Calls.** `medaka_find {"query": "zzzzqq"}` as the first call, which builds the
  index and finds nothing; then, for the second state,
  `medaka_check {"paths": ["ir/core_walk.mdk"]}`.
- **Binary.** `./medaka` of the sources above, the default build of a development
  tree (units), default heap settings, `GC_FREE_SPACE_DIVISOR` unset.
- **Resident size.** `VmRSS` and `VmHWM` of `/proc/<pid>/status`, after each answer
  and after 8 s without a request, by which time the server has given back what it
  can (`runtime/medaka_cli_gc.c`).
- **Live size.** `GC_dump()` called in the idle server through gdb, its output sent
  to a file with `GC_LOG_FILE`; [heap_summary.py](heap_summary.py) totals the
  "Blocks in use" rows. Live bytes are marks times size; a block's capacity is its
  objects' bytes rounded up to a page. [heap_dump.py](heap_dump.py) is the driver.
- **Profile.** `perf record -F 499` over one server run of initialize and the first
  call, flat by symbol.
- **Load.** The box ran other work throughout: load average 15 to 20 on 12 cores.
  Sizes do not depend on it; the times do, and are one or two runs each.

## Results

Resident size, one run of each state (a second run of the first agreed within 1%):

| State | Peak (MB) | After 8 s idle (MB) |
|---|---:|---:|
| after initialize | 28 | 28 |
| index built (first call, 10.0 to 11.4 s) | 1,344 | 728 |
| index and one hub check (26.8 s) | 3,592 | 2,247 |

Heap of the idle server ([after the index](heap-after-index.txt),
[after the hub check](heap-after-hub-check.txt)):

| State | Heap (MB) | Unmapped (MB) | Capacity of blocks in use (MB) | Live (MB) |
|---|---:|---:|---:|---:|
| index built | 1,286 | 658 | 623 | 257 |
| index and one hub check | 3,165 | 1,145 | 1,887 | 984 |

Where the capacity is, index built:

| Kind, object size | Live objects | Capacity (MB) | Live (MB) | Fill |
|---|---:|---:|---:|---:|
| fields, 32 bytes | 1,570,189 | 210.8 | 50.2 | 0.24 |
| fields, 48 bytes | 278,215 | 95.3 | 13.4 | 0.14 |
| pointer-free, 48 bytes | 180,877 | 45.0 | 8.7 | 0.19 |
| pointer-free, 32 bytes | 51,904 | 30.5 | 1.7 | 0.05 |
| pointer-free, 64 bytes | 338,232 | 29.0 | 21.6 | 0.75 |
| objects of 4 KiB and more | 2,598 | 129 | 129 | 1.00 |

After the hub check the 32-byte fields class alone is 15,056,164 live objects,
482 MB live in 1,105 MB of blocks.

Cold index build, share of samples: `GC_mark_from` 30.0%, `GC_header_cache_miss`
4.6%, `GC_reclaim_generic` 2.5%, `GC_mark_local` 2.5%, `GC_generic_malloc_many`
2.3%. No compiled function is above 1.5%.

A larger starting heap (`GC_INITIAL_HEAP_SIZE`), initialize and the first call under
`/usr/bin/time`, two runs each:

| Starting heap | Wall (s) | User (s) | Peak (MB) |
|---|---:|---:|---:|
| default | 13.5, 13.9 | 15.8, 15.9 | 1,344, 1,354 |
| 256 MiB | 12.7, 14.0 | 14.8, 15.7 | 1,347, 1,346 |
| 1 GiB | 12.0, 12.4 | 13.1, 13.7 | 1,425, 1,422 |
| 2 GiB | 11.2, 10.8 | 10.8, 10.7 | 2,344, 2,346 |

## Evidence and validation

- [heap-after-index.txt](heap-after-index.txt) and
  [heap-after-hub-check.txt](heap-after-hub-check.txt): the summaries. The dumps
  themselves (3 MB and more) were machine-local and are not kept.
- The idle sizes of the two methods agree: 728 MB resident against 628 MB mapped
  (1,286 less 658) after the index, 2,247 against 2,020 after the check.
- Nothing was changed, so no correctness check applies.

## Limits and follow-up

- One tree, the largest there is. A project of three files and the library builds
  its index in 0.5 s; its sizes were not measured.
- The dump says how large the survivors are, not which tables they belong to. The
  32-byte objects are records of two or three fields and list cells; which lists of
  `compiler/tools/refindex.mdk` (`Indexed`) and of the session's kept checks hold
  them is not attributed.
- What would address both the peak and the fill is an index that is written out and
  read back compact, which is how gopls cut its memory and its start (its v0.12);
  a server would then hold the packed tables and not the remains of a build. That is
  a design of its own. A shorter step is to bound how long the checked modules of a
  hub are kept: they are 730 MB of the live data above.
