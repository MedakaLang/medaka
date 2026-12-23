# The C runtime compiled once, not in every link

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement
**Sources:** baseline `b78d9b567` (`test/build_native_medaka.sh` as it stood there); candidate
the change this report is filed with, on the same commit.
**Related work:** [the report on the end of a build](../2026-12-23-build-tail.YS4AdC/REPORT.md),
filed with the same pull request.

## Conclusion

Both ThinLTO links of `test/build_native_medaka.sh` (the partitioned whole-program link and
the link of a unit build) were handed the C runtime as sources: `runtime/medaka_rt.c`, the 17
files of `runtime/vm/`, `medaka_process.c` and `medaka_stdio.c`, 15,375 lines. The clang
driver compiles sources given to a link one after another, so every link of the compiler, of
the emitter and of each oracle compiled the runtime again: 3.5 s under this box's load.

The build now compiles each source to thin bitcode before the link, several at once, and
keeps the objects in the partition object cache under the digest of the runtime's sources
and clang's arguments. A relink of the compiler from warm stores took 4.5 to 4.7 s and takes
1.8 s; the whole-program link went from 5 s to 2 s on the script's own figure.

The binary is the same file: with the same commit string baked in, the old and the new
script produce byte-identical `medaka` binaries, in a unit build and in the default build.

## Method and controls

- Box: 12 cores, shared; load average 12 to 22 through the runs. Builds through the build
  slots under a memory cap, the build cache off (`MEDAKA_BUILD_CACHE_DIR=`) and
  `.medaka.srcstamp` removed before each, so each run links.
- Unit build (`evidence/rtpair.sh.txt`, output in `evidence/units-relink.txt`):
  `MEDAKA_BUILD_UNITS=1 MEDAKA_STORE_CUTOFF=1` with warm stores and no edit, twice with the
  baseline script and three times with the candidate. The link's time is read from the
  timestamped lines (`evidence/tsrun.py.txt`): from the line that starts the codegen to the
  `codegen:` line. The first candidate run compiles the runtime's objects; the other two
  take them from the cache.
- Whole-program build (`evidence/rtpair3.sh.txt`, output in
  `evidence/whole-program-relink.txt`): the default build, twice with each script.
- Identity: the baseline runs of the first series baked `b78d9b567` and the candidate's
  `b78d9b567-dirty`, which is the only difference `nm -S` and `readelf -S` show between
  them (`mdk_build_commit_str`, 10 bytes against 16). `evidence/rtpair2.sh.txt` runs the
  baseline once more with a tracked document edited, so both bake the same string; the
  whole-program series does that from the start.
- The cost of the compile alone (`evidence/compile-serial.txt`): each source compiled with
  the link's flags, one after another.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| Unit build, no edit, relink | start of codegen to `codegen:` line, s | 4.5, 4.7 | 1.9, 1.8 (objects cached) | -2.8 s |
| The same, first run with the candidate | the same, s | | 4.2 (objects compiled, 2 at once) | |
| Unit build, no edit, three more relinks | the same, s | | 1.8, 1.8, 1.8 | |
| Whole-program build, relink | "ThinLTO link" on the script's line, s | 5, 5 | 2, 2 | -3 s |
| Whole-program build, relink | whole command, s | 52.0, 49.7 | 46.3, 42.8 | |
| The runtime's 21 sources, compiled one after another | s | 3.5 | | |

`cmp` of the binaries: unit build, baseline against candidate, identical; whole-program
build, baseline against candidate, identical; candidate runs among themselves, identical.

## Evidence and validation

- Byte-identical binaries, as above, so nothing about the compiler that is built moves.
- `test/diff_compiler_partition_stability.sh` and `test/check_fingerprint_parity.sh`, which
  read functions out of the build script: pass.
- A leaf edit built with the candidate (`evidence/leaf.txt`, `1 lowered, 1 compiled`): link
  3 s on the script's line, where the builds of the report beside this one show 6 to 7 s.
- The three further relinks are in `evidence/units-relink-more.txt`, and the unit build's
  identity run in `evidence/units-identity.txt`.
- Not run: a build after an edit to a runtime source (the objects' key is the digest of the
  runtime's sources, and an object is kept only when no runtime source moved after that
  digest was taken); a build with no object cache (the cksum floor), which compiles the
  objects in every link, several at once; macOS, whose link takes the same objects.

## Limits and follow-up

- The link cache of this box (`$MEDAKA_SCRATCH/medaka-thinlto-cache`, lld's own) held
  625,559 files and 41 GB when this was measured, growing by some 135,000 files a day until
  lld's default week of expiry. A walk of it takes 1 s warm, and lld walks it in one link
  every twenty minutes. No policy is set for it; a shorter expiry would bound both.
- The object key trusts the digest of the runtime's sources for the headers they include,
  and the toolchain's identity for the system's, as the build cache of whole binaries does.
