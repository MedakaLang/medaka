# Vendored Boehm GC (bdwgc)

The runtime's collector, built from source so every platform links the same
libgc with the same patches.

| File | What it is |
|---|---|
| `gc-8.2.8.tar.gz` | bdwgc 8.2.8's release tarball, unmodified, from `https://github.com/bdwgc/bdwgc/releases/download/v8.2.8/gc-8.2.8.tar.gz`. sha256 `7649020621cb26325e1fb5c8742590d92fb48ce5c259b502faf7d9fb5dabb160`, the same bytes as Debian's `libgc_8.2.8.orig.tar.gz`. |
| `skip-empty-block-lists.patch` | One line in `GC_allochblk`: an empty block free list is skipped without a call. bdwgc's master branch has the same test; no 8.2 release does. Measured in [the report](../../archive/perf/2026-12-18-libgc-empty-block-lists.KdasVc/REPORT.md). |
| `collection-headroom.patch` | Adds `GC_mdk_set_headroom(factor, cap)`: libgc allocates `min(factor * N, N + cap)` bytes between collections instead of its threshold `N`. The default leaves libgc unchanged; only `./medaka` and `./medaka_emitter` set it (`runtime/medaka_gc_headroom.c`). Not upstream. Measured in [the report](../../archive/perf/2026-12-19-collector-and-convention-knobs.8jgBYK/REPORT.md). |
| `reuse-busy-empty-blocks.patch` | The sweep keeps an empty block whose size was in use since the previous collection on that size's lazy-sweep list instead of returning it to the block heap, and lists the objects of a block with no marks in one pass (`GC_build_fl`) instead of testing each mark bit. Not upstream. Measured in [the report](../../archive/perf/2026-12-20-libgc-reuse-busy-empty-blocks.LHaCOn/REPORT.md). |
| `initial-mark-stack.patch` | `GC_mark_init` starts the mark stack at 256 times libgc's initial size (1,048,576 entries, 16 MiB of address space that is untouched until used). libgc grows the stack only after an overflow, and an overflow drops entries and makes the marker rescan the heap. Not upstream. Measured in [the report](../../archive/perf/2026-12-23-libgc-initial-mark-stack.YfthVZ/REPORT.md). |
| `build.sh` | Verifies the tarball, unpacks it, applies the patches in the order its `PATCHES` lists them, builds a static, position-independent `libgc.a` without debug info, puts the headers and the archive in `prefix/` and prints that path. Two builds from the same inputs give the same bytes. |

`prefix/` is a build product and is not tracked. `build.sh` rebuilds it when
its inputs change (the tarball, the patches, `build.sh` itself, the C compiler or
the platform), and shares built prefixes between checkouts through
`$MEDAKA_SCRATCH/medaka-libgc-cache`. It needs `cc` (or `$CC`), `make`, `patch`
and `tar`.

## Who uses it

The compiler's own build (`test/build_native_medaka.sh`, run by `make
medaka`), the cold bootstrap (`test/bootstrap_from_seed.sh`) and the oracle
build (`test/build_oracles.sh`) call `build.sh`. `medaka build` looks for
`runtime/bdwgc/prefix` beside the runtime it compiles (`detectGC` in
`compiler/driver/build_cmd.mdk`). Each takes `GC_PREFIX` first, when it is
set; the system libgc (pkg-config, then Homebrew, then a bare `-lgc`) is the
fallback when the vendored one is absent or did not build.

## Updating

Replace the tarball, update `VERSION` and `TARBALL_SHA256` in `build.sh` and
the table above. Drop `skip-empty-block-lists.patch` once the release carries
the change, and rebase `collection-headroom.patch`, `reuse-busy-empty-blocks.patch` and `initial-mark-stack.patch`, which upstream does not have. Check `LICENSE-bdwgc` against the new release's README.
