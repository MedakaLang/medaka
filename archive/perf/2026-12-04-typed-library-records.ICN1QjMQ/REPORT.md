# Compact typed readers for packaged standard-library interfaces

An installed Linux x86-64 release with file-backed typed records started the four-import program in **158 ms**, against **200 ms** for the ordinary GitLab release, across seven fresh processes each. The executable grew by **163 KB** and shipped **961 KB** of optional library data. The file-backed reader was the smaller of the two prototypes and stayed above the 100 ms release target. [Paired installed releases](disk-release-wall.tsv)

The earlier release with records embedded in its executable reduced four-import startup from **190 to 154 ms** against the GitLab release, seven fresh runs per executable. In the same candidate executable, selecting the ordinary reader or the compact reader gave **195 and 150 ms** over nine runs each. No-import startup was **66 ms** on either setting. The candidate CLI grew from 25,558,592 to 32,401,504 bytes. [Release comparisons](paired-release-wall.tsv) · [Reader comparisons](same-binary-wall.tsv)

## What is prepared

A typed Medaka program reads each ordinary, verified stdlib interface and writes a post-decode representation for each supported target profile. The encoding uses a stream of ASCII digits, an interned string pool, and separate identity spaces for type, effect and authority variables. The writer compares physical cells when two logical IDs collide and restores each value after comparison. It declines shapes outside the supported grammar. The consumer reconstructs checked Medaka values with fresh mutable cells on each use.

The compact reader plugs into the selected facts-section decoder. The ordinary file checks its compiler and source identity, target joins, lengths and SHA-256 digests. The carried-diagnostic block still goes through its original reader and checks. A section outside the catalog uses the ordinary decoder. No program bytecode, user result or host pointer is stored in this representation.

The embedded version compiles the streams into 59 Medaka modules. The file-backed version places both records for each module in an optional file beside its ordinary interface. The executable contains each optional file's SHA-256, its split point, and the two corresponding ordinary section hashes. It verifies the file before slicing or decoding it. Missing or changed files use the ordinary path. The current catalog covers 59 modules and both profiles. The prelude has a different format.

## Installed execution

The test used GitLab's installed CLI for tree c619673e3. The compiler and stdlib data at 757697772 are identical. Each executable used its own distribution and verified fresh interfaces. Every measured source command required a linked VM route. SQL checked its complete transcript, gzip checked its decompressed bytes, and both PDS runs checked the native repository transcript.

| Fresh command | GitLab release median | Embedded reader release median |
|---|---:|---:|
| Four imports | 190.18 ms | 154.05 ms |
| Typed Fibonacci 25 | 72.38 ms | 73.84 ms |
| gzip, 65,536 bytes | 1,015.84 ms | 993.24 ms |
| SQL parser | 1,398.46 ms | 1,376.90 ms |
| Representative PDS repositories | 4.887 s | 4.718 s |
| Full PDS repositories | 9.248 s | 9.131 s |

The same executable retired 716.18 million user instructions with the ordinary reader and 533.10 million with the compact reader on four imports, a 25.56% decrease. No-import instructions stayed at 227.40 million. In the separate 2 GiB acceptance run the compact reader's best of the first three four-import processes was 134.88 ms. Typed Fibonacci took 70.19 ms against 5.09 ms for the native executable. These elapsed measurements come from a shared host. [Hardware counters](same-binary-counters.tsv) · [Acceptance samples](release-targets.tsv) · [Seven applications in the same executable](installed-commands.tsv)

## File-backed release

The second distribution adds 163,232 bytes to the executable and 960,964 bytes across 59 optional library files. Its CLI SHA-256 is `43d6f26aff66d9dc11fe9547f266fc764b2bf895d13eb890bda29120c4212e12`. Its own writer regenerated all 118 records from the 60 interfaces emitted by its standard build. All optional files survived packaging unchanged.

| Same installed executable | Ordinary reader | File-backed reader |
|---|---:|---:|
| Four-import median, nine processes | 175.28 ms | 141.31 ms |
| No-import median, nine processes | 62.66 ms | 63.95 ms |
| Four-import user instructions, five processes | 713.31 million | 534.92 million |
| No-import user instructions, five processes | 224.60 million | 224.61 million |

The file-backed reader removed 25.0% of instructions on four imports. In the separate 2 GiB acceptance run, its best of the first three processes was 137.64 ms on four imports and 69.13 ms on typed Fibonacci 25, against 3.09 ms for native Fibonacci. The 100 ms and ten-times-native targets remain open. [Same executable with each reader](disk-reader-wall.tsv) · [Hardware counters](disk-counters.tsv) · [Release targets](disk-targets.tsv)

Reading four imports allocated 161,106,576 bytes in the ordinary path and 123,431,856 with file-backed records, a 23.4% reduction. The no-import command allocated 53,446,000 bytes with either setting. These are five-process medians from the executable’s own Boehm GC counter at normal program exit. [Allocation samples](disk-allocation.tsv)

In a separate native instruction sample of ten four-import processes, the GC heap block allocator accounted for 11.3% of samples, the Medaka allocator 10.1%, and hardware SHA-256 5.7%. Callgrind ran the scalar SHA-256 implementation and attributed 30.4% of instructions to it. Native profiling matters for estimating the benefit of further checksum work on this host. [Native instruction samples](disk-native-profile.tsv)

In five additional shuffled runs per setting, the file-backed reader reduced the median for regex from 206 to 189 ms, TOML from 240 to 214 ms and SQL from 1,409 to 1,382 ms. Full repository verification took 9.30 s with either reader. [Application samples](disk-applications.tsv)

Across seven fresh processes per installed executable, four-import startup measured 200.09 ms on the ordinary GitLab release and 158.15 ms with the file-backed distribution. [All six source commands](disk-release-wall.tsv)

Each of six changes to the installed path module’s optional file selected ordinary decoding for that module. The eleven other expected modules still used their compact records, with the same output, diagnostics and VM link receipt. Restoring the file restored all twelve hits. [Installed fallback controls](disk-controls.tsv)

## Correctness and regeneration

The normal build regenerated 60 ordinary interface files. All 118 module section hashes matched the original GitLab release inputs. The unmodified typed writer generated from format 11 produced all 118 format-12 records byte-for-byte identically to an independent encoder. Extending signed-integer support to the entire Int range produced the same records again. Only 10 section hashes were shared across those versions. The current streams occupy 735,702 bytes. Including the pools, counts and framing, the optional files occupy 960,964 bytes. The embedded selectors occupy 1,024,650 source bytes before formatting.

Every section reconstructed by either reader re-encoded to the ordinary canonical bytes. The file-backed reader also reproduced the complete ordinary logical graphs, including 6,336 distinct mutable cells and 7,066 repeated references. The dedicated authority test mutated one cell, checked aliasing within its scheme, and checked isolation between two readers with different receivers and fresh serials. The file-backed path preserved a carried warning and refused damaged carried bytes. Empty and truncated optional files, changed prefixes, extra bytes, a sibling module's file and a missing file all selected the ordinary reader. [Installed route and fallback controls](controls.tsv)

The signed writer and file-backed reader agreed with an independent arbitrary-precision encoder for 368 input values, including both ends of Medaka's 63-bit Int range. Collision tests used five key values in all three mutable-cell families. A mutation that collapsed equal-valued cells failed those tests. A new string spelling encoded normally, while an unsupported constructor or unsupported list shape declined preparation.

## Reproduction

Use an isolated clean checkout at c619673e3 and a matching ordinary release with fresh stdlib interfaces. Run `python3 build-study.py.txt MODE CHECKOUT INSTALL NEW_SCRATCH` from this report, choosing `embedded` or `disk`. The script invokes the typed writer, generates the catalog, installs the loader changes, formats, typechecks and stages the compiler sources in that checkout. Then run `make medaka` and `sh scripts/make_dist.sh OUTPUT_DIR` there. The optional disk records are included by the ordinary distribution script. The regeneration test reproduced all 66 compiler files of the embedded trial, all five compiler files of the disk trial, and all 59 optional files byte-for-byte.

The ordinary writer must be able to decode the installed interface version. A future compiler may need revised typed readers for new representations. Rebuilding the catalog can accelerate newly supported records. The ordinary path remains available for omitted records. The format and environment switches in this experiment are private to the research build.

For integer and alias controls, run `python3 small-integer-and-alias-controls.py.txt CHECKOUT INSTALL NEW_SCRATCH`. The probe uses its own compiler copy. For timing, use `VM_FACTORY_MODE=off` for the ordinary reader or `VM_FACTORY_MODE=on` for compact records. `VM_FACTORY_MODE=trace` additionally prints the module names served. Use `MEDAKA_VM_LINK=require`, and check the route report before comparing timings.
