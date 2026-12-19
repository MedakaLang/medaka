/* The collection headroom of ./medaka, which test/build_native_medaka.sh links
 * in at stage B (its provenance object includes this file) over the weak zeros
 * of runtime/medaka_rt.c. No other link takes this file: the emitter, the
 * probes and user programs keep libgc's own threshold.
 *
 * libgc collects after allocating about twice the live data it scanned, so a
 * `check` re-marks its live heap many times. With the threshold at
 * min(3 * N, N + 512 MiB), `check` of the whole compiler collected 19 times
 * instead of 42 and used about a quarter less CPU, and its peak RSS rose from
 * 1.06 to 2.19 GB; small checks did not move. The cap bounds what any one
 * process adds. archive/perf/2026-12-19-collector-and-convention-knobs.8jgBYK
 * holds the measurement.
 *
 * The values are source, so the runtime fingerprint covers them and a change
 * relinks a warm tree's ./medaka. */
const long long mdk_gc_headroom_factor = 3;
const long long mdk_gc_headroom_cap_bytes = 536870912;
