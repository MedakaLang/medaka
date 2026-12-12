# Temporary file creation in a native program

On Debian x86-64 with clang 21.1.8, 500 sequential create-and-remove pairs took a median of 8.30 ms with `temp.createFileIn` and 532.08 ms with an external `mktemp`. The compiler's VM archive cache previously spawned that command once per publication. This measurement covers the temporary-file step. It does not measure compiling or publishing an archive.

Both paths run in the same native binary built with default flags. Both create an empty file in the same parent, remove it with `removeFile`, and print the completed count. The baseline reproduces the command pattern on queue commit `fba2e76c201a65d6fb070ed1ae976777fe30e9ad`. The candidate uses the library committed with this report.

| Time for 500 pairs (ms) | Run 1 | Run 2 | Run 3 | Run 4 | Run 5 | Median |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| External `mktemp` | 559.21 | 565.06 | 511.05 | 477.72 | 532.08 | 532.08 |
| `temp.createFileIn` | 8.30 | 9.40 | 7.76 | 9.18 | 7.61 | 8.30 |

The driver warms each mode, alternates their order, and times each process from launch through exit. It checks the count and the empty directory after each measured run. Times include name generation, the filesystem operations, and, for the external command, process creation and output collection. The measurements used a local filesystem under `/var/tmp`. Process startup cost, filesystem choice, and host load affect the result.

## Reproduce

From the repository root, run the following commands with Python 3 and `mktemp` available.

```sh
probes=archive/perf/2026-11-23-temp-entry.gA6JA1
work=$(mktemp -d /var/tmp/medaka-temp-bench.XXXXXX)
make medaka
MEDAKA_STRICT=1 ./medaka build "$probes/bench.mdk" -o "$work/bench"
python3 "$probes/measure.py" "$work/bench" "$work"
```
