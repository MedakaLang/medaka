/* The collection headroom of the compiler's own binaries. runtime/medaka_cli_gc.c
 * (./medaka) and runtime/medaka_emitter_heap.c (./medaka_emitter) include this, so
 * each link takes one definition; this mdk_gc_configure overrides the weak no-op in
 * runtime/medaka_rt.c. The including file is compiled with the same GC flags as its
 * link, so the gc.h read here matches the libgc linked.
 *
 * libgc collects after allocating about twice the live data it scanned, so a
 * `check` re-marks its live heap many times. With the vendored
 * runtime/bdwgc/collection-headroom.patch, the threshold here becomes
 * min(3 * N, N + 512 MiB). `check` of the whole compiler then collected 16
 * times instead of 31 and ran 12% fewer instructions, and its peak RSS rose
 * from 1.68 to 2.14 GB; small checks did not move. The cap bounds what any one
 * process adds. archive/perf/2026-12-19-collector-and-convention-knobs.8jgBYK
 * holds the measurement.
 *
 * The emitter, from its 128 MiB initial heap: emitting compiler/entries/parse_main
 * collected 12 times instead of 26 and ran 17% fewer instructions, at 565 MB peak
 * RSS against 375; hello did not move. From the build's 1 GiB the CLI graph ran 5%
 * fewer. From 1 GiB the stdlib package emit ran 30% MORE (the threshold is lower
 * than libgc's own for that heap), so test/build_native_medaka.sh turns it off for
 * that emit.
 *
 * MEDAKA_GC_HEADROOM=<factor> overrides the factor; 1 turns it off. Against a
 * libgc without the patch (GC_PREFIX, or the system fallback) this compiles to
 * nothing. */
#include <stdlib.h>
#include <gc.h>

#ifdef GC_MDK_HEADROOM
void mdk_gc_configure(void) {
  long long factor = 3;
  const char *headroom = getenv("MEDAKA_GC_HEADROOM");
  if (headroom != NULL) factor = strtoll(headroom, NULL, 10);
  if (factor > 1) GC_mdk_set_headroom((GC_word)factor, (GC_word)536870912);
}
#endif
