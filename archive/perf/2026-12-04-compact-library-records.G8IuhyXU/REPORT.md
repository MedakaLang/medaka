# Compact library records for first-use VM startup

The build can prepare the checked standard library before a user program exists. On default-switch candidate `a974364e88381eb34dc62271873993b2e5662e20`, an offset image of the captured environment occupied 28,730,772 bytes. A compact encoding with exact input checks occupied 6,821,407 bytes. Sharing immutable subtrees inside each record reduced it to 5,615,942 bytes. Both representations retained the reader's fallback paths for edited installations.

## What is prepared

The producer compiled a separate program importing the whole standard library. The resulting 122 records describe syntax and checked facts for 59 modules, three prelude records and the native package interface. The consumer looks up the current source, compiler, syntax and interface bytes supplied to the original readers. Type interfaces still take the caller's key, a fresh module serial and private mutable inference cells. Only the producer's built-in tables are interpreted. The candidate uses the capture and compiler hooks of the earlier experiment, and its constructor tags belong to that compiler build. [Capture and ordinary readers](../2026-12-03-installed-library-environment.0jteqh2r/REPORT.md) · [Hooks for the qualified source](modern-hooks.patch.txt)

Nodes are numbered within a record. Each constructor uses an index into 300 shape descriptors holding its tag, arity and pointer-field mask. Node references and tagged integer payloads use variable-length integers. Literal bytes are shared across the image. Large strings used exclusively as input keys use LZ4 blocks. Literal spans compare with the caller's bytes and each back-reference compares two slices of the caller's input. This preserves exact byte equality without allocating a decompression buffer. The runtime reader links without liblz4. The builder uses it to encode the blocks. [Encoder](encode.py.txt) · [Reader](read.c.txt)

The encoder assigns an immutable identity only after it has visited every child. Reference cells, their ancestors and any unresolved cycles keep distinct identities. Every read constructs its own checked type graph. Two source nodes with identical immutable contents can share an allocation within that graph. [Graph identity audit](audit.py.txt)

## Installed release-build measurements

The candidate used the distribution's stage B linker with 1,448 ThinLTO partitions, the same native package sources and an additional object for the records. The executable grew from 25,478,880 to 31,112,008 bytes. Its SHA-256 was `1c87c6e6661f78f92ac9881aa59a34c385d1cce88ee8a0b62744a3291bf7ae0b`. The unmodified release hash was `8925a40596ead2fa6e94c6bd241c87ac389211e17224ef2f6c01085c940943f8`.

Each entry is the median of nine fresh commands in shuffled order. The off arm is the candidate executable reading the ordinary library files. Hardware counts are medians of three separate runs with one collector marker. Both VM arms and the release checked exact command output and linked execution. The native Fibonacci arm executed the compiled program directly.

| Fixture | Release / off / image, ms on CPU 10, fixed 2 GiB initial heap | Release / off / image, ms on CPU 8, normal heap | Release / image, million instructions on CPU 10 |
|---|---:|---:|---:|
| Four fresh imports | 218 / 218 / 132 | 183 / 180 / 126 | 653 / 429 |
| Fibonacci 0 | 79 / 71 / 49 | 70 / 61 / 49 | 236 / 155 |
| Fibonacci 25 | 84 / 86 / 61 | 71 / 77 / 55 | 331 / 251 |
| Async | 196 / 220 / 156 | 181 / 184 / 145 | 684 / 502 |
| Regex | 237 / 237 / 163 | 201 / 198 / 180 | 877 / 699 |
| TOML | 260 / 250 / 218 | 223 / 240 / 193 | 1,012 / 835 |

On CPU 10 the minimum of the first three four-import processes fell from 182.02 to 125.74 ms. Fibonacci 25 took 49.84 ms against native's 3.46 ms under the same convention, or 14.4 times native. The targets are below 100 ms and at most ten times native. Median peak RSS for the four-import process fell from 181 to 116 MiB on CPU 10 and from 153 to 116 MiB on CPU 8. Ordinary-heap peak RSS for regex and TOML increased from 153 to about 156–157 MiB. [CPU 10 samples](release-cpu10.tsv) · [CPU 8 samples](release-cpu8.tsv) · [Measurement driver](qualified-run.py.txt)

The two installed builds also matched the native full and representative PDS transcripts, all 137 SQL expectations and an independent 65,536-byte gzip decode. Each used linked native libraries with zero library bytecode frames. The single timed round is a correctness control. [Application samples](application-controls.tsv)

The image removes enough work to justify a production design for generating and loading checked library data. The research producer captures live compiler objects, then patches generated IR. A shipping producer needs an explicit representation owned by the compiler and integrated with its package build. This experiment qualifies the prospective savings and the reader's fallback behavior.

## Fresh commands during development

An unseen program imported fs, regex, json and map and contained a user binding absent from the capture. Both current candidates loaded 12 checked module interfaces, 12 syntax records, the three prelude records and the package. Every command verified exact stdout, linked native libraries, zero bytecode library frames and user-only lowering.

The figures below are from an unpartitioned research CLI and the actual draft distribution. The two research builds have the same compiler and package objects. The release executable uses the normal partitioned ThinLTO link. Each CPU ran nine fresh processes per arm with ordinary collector settings and three separate hardware-counter samples with one marker.

| Program | Release / compact / shared instructions, millions, CPU 6 | Release / compact / shared median ms, CPU 6 | Release / compact / shared median ms, CPU 8 |
|---|---:|---:|---:|
| Four imports | 714 / 478 / 459 | 212 / 150 / 149 | 285 / 189 / 182 |
| Fibonacci 0 | 229 / 173 / 164 | 74 / 54 / 56 | 90 / 75 / 71 |
| Fibonacci 25 | 325 / 268 / 260 | 81 / 65 / 67 | 104 / 84 / 78 |
| Async | 725 / 562 / 546 | 224 / 174 / 163 | 265 / 220 / 224 |

An initial experiment on the earlier release compared the original offset reader and the compact unshared reader with literal input keys. On CPU 8 they took 133 and 137 ms for four imports compared with 202 ms for that distribution. The two research readers retired 418 and 447 million instructions respectively. [Earlier CPU 8](earlier-cpu8.tsv) · [Earlier CPU 6](earlier-cpu6.tsv) · [Current CPU 8](sharing-cpu8.tsv) · [Current CPU 6](sharing-cpu6.tsv) · [Driver](measure.py.txt)

## Correctness

The independent raw graph audit compared every reachable word and alias over all records. It visited 576,905 source cells and 845,580 links, including 268,797 repeated references. Assigning a distinct value to each of 3,525 mutable inference cells left the other read untouched. A deliberately incorrect encoder that merged structurally identical reference cells failed this check. Emulated ARM64 ran the x86-64-produced image against the same expectations in both Boehm interior-pointer modes. This tests the data and reader on these two little-endian 64-bit architectures. The compiler hooks and release link were exercised on Linux x86-64. [Cross-architecture audit](arm-audit.py.txt)

All 181 compressed keys matched the original bytes. All 6,146 individual one-byte edits were distinguished. Changed and missing installed files, strict mode, a private sibling, async, a denied library operation, a polymorphic import, JSON diagnostics, a closed VM and a relocated installation agreed with the baseline. Memcheck found no address errors in the graph audit with undefined-value checks disabled and the earlier Boehm stack-scan suppression. [Key comparison](key-check.py.txt) · [Fallback cases and suppression](../2026-12-03-installed-library-environment.0jteqh2r/REPORT.md)


## Reproduce

Use the source revision above, build its native compiler and emitter, then make and extract its distribution with `sh scripts/make_dist.sh "$DIST"`. Use absolute directories. `REPORT` names this report directory and `EARLIER` names the capture study linked above. `RAW`, `PLAIN`, `PACKED`, `LINK` and the results directories begin absent. `HARNESS` is an empty scratch directory. The Linux producer uses clang-21, Boehm GC and the LZ4 shared library.

```sh
cp "$EARLIER"/*.txt "$HARNESS/"
cp "$REPORT/modern-hooks.patch.txt" "$HARNESS/compiler-hooks.patch.txt"
python3 "$HARNESS/build.py.txt" "$SRC" "$RELEASE" "$RAW"
python3 "$REPORT/encode.py.txt" "$RAW/captures" "$PLAIN" --share
python3 "$REPORT/encode.py.txt" "$RAW/captures" "$PACKED" --share --key-blocks
python3 "$REPORT/key-check.py.txt" "$PLAIN" "$PACKED"
cp "$REPORT/read.c.txt" "$PACKED/read.c"
(cd "$PACKED" && clang-21 -c graphs.S -o graphs.o)
python3 "$REPORT/audit.py.txt" "$RAW" "$SRC" "$PACKED"
env GC_MARKERS=1 EXPECT_INTERIOR=0 "$PACKED/audit"
env GC_MARKERS=1 EXPECT_INTERIOR=1 GC_ALL_INTERIOR_POINTERS=1 "$PACKED/audit"
python3 "$REPORT/arm-audit.py.txt" "$RAW" "$SRC" "$PACKED" "$AARCH64_GC_PREFIX"
python3 "$REPORT/link.py.txt" "$SRC" "$RELEASE" "$RAW" "$PACKED" "$LINK"
python3 "$REPORT/qualified-run.py.txt" "$SRC" "$RELEASE" "$LINK" "$RESULT10" --cpu 10 --fixed
python3 "$REPORT/qualified-run.py.txt" "$SRC" "$RELEASE" "$LINK" "$RESULT8" --cpu 8
python3 "$EARLIER/controls.py.txt" "$SRC" "$RELEASE" "$LINK/medaka" "$LINK"
```

The cross audit expects Debian-style ARM64 GC headers and static libgc under `AARCH64_GC_PREFIX`, plus `qemu-aarch64` and `aarch64-linux-gnu-gcc`. The six application controls use the fixture and measurement scripts of the integer extern report with `--mode wall --rounds 1`. [Fixture and application drivers](../2026-12-04-vm-integer-externs.GAxsNgHp/REPORT.md)
