# Regions with and without the generational mode on `check`, ten rounds

**Status:** CLOSED RECORD.
**Date:** 2026-12-29
**Outcome:** remeasurement; a difference an earlier report read does not hold
**Sources:** `bd66ca20a2f8061292b6af2ce751b04f4685202f`, one binary under four settings
**Related work:** the report it remeasures,
[2026-12-28-runtime-regions-in-the-compiler.gJN9M2](../2026-12-28-runtime-regions-in-the-compiler.gJN9M2/REPORT.md)

## Conclusion

On a `check` of the compiler with regions on, the generational mode at 64 MiB makes
no measurable difference to CPU time and lowers peak memory by 17%. The paired
difference over ten rounds is +0.25 CPU-s for the two together, with a standard
error of 0.31, on a run of 13.4.

The earlier report read regions alone as 6% faster than the two together (15.59
against 16.65 CPU-s, six rounds). Ten interleaved rounds do not show that.

Against neither mode: regions alone take 28% less CPU time, the generational mode
alone 15% less, the two together 26% less.

## Method and controls

- **Workload.** `medaka check compiler/driver/medaka_cli.mdk`, with
  `MEDAKA_NO_CHECK_STORE=1`.
- **Configurations.** `off`: no variable. `on`: `MEDAKA_REGIONS=1`. `off-gen`:
  `MEDAKA_GC_GENERATIONAL=64`. `on-gen`: both.
- **Build.** One binary, by `MEDAKA_TWO_STAGE=1 MEDAKA_BUILD_UNITS=0 make medaka`
  (two stages, the whole program in one link, clang 21.1.8, ThinLTO). The earlier
  report's binaries were linked from units, so the absolute times of the two reports
  are not comparable.
- **Runs.** [measure.sh.txt](measure.sh.txt): one process a run, the four
  configurations in turn inside each of ten rounds, `nice`, memory capped at 10 GiB
  by `systemd-run`. Its paths are machine-local scratch.
- **Metric.** CPU seconds, user plus system, from `/usr/bin/time`; the mean of the
  rounds, with the range. Peak memory is the largest resident set of any round.
- **Machine.** AMD EPYC 9645, 12 cores, Linux 6.12, shared: the one-minute load
  average was 2.6 to 4.7 during the runs, 3.4 on average.

## Results

Ten rounds ([check.tsv](check.tsv)):

| Configuration | CPU-s, mean (range) | Against `off` | Peak memory |
|---|---:|---:|---:|
| `off` | 18.55 (16.83 to 20.10) | | 2,378 MiB |
| `on` | 13.41 (12.09 to 15.93) | -27.7% | 1,944 MiB |
| `off-gen` | 15.73 (14.53 to 16.91) | -15.2% | 1,676 MiB |
| `on-gen` | 13.66 (12.23 to 15.04) | -26.4% | 1,610 MiB |

`on-gen` less `on`, round by round, in CPU seconds: -0.48, +1.24, -0.89, +0.23,
+0.19, -1.33, +0.04, +1.68, +0.56, +1.26. The mean is +0.25, the standard deviation
0.97, the standard error 0.31. `on` took less CPU time in seven rounds of ten.

## Evidence and validation

- All forty runs exited 0 and printed the same bytes (the seventh column of
  [check.tsv](check.tsv) is one hash).
- The last column of each row is the load average when its run ended.

## Limits and follow-up

- One machine, Linux x86-64, shared. The claim is that the two configurations are
  not told apart at this spread, not that they are equal.
- `check` only. The emitter was not run again: the earlier report has `on` and
  `on-gen` at 60.21 and 60.00 CPU-s there, with 8% less peak memory for `on-gen`.
- Nothing here turns either mode on.
