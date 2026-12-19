/* The collector settings of ./medaka, which test/build_native_medaka.sh links in
 * at stage B: its provenance object includes this file and is compiled with the
 * same GC flags as the link, so the gc.h read here matches the libgc linked. This
 * mdk_gc_configure overrides the weak no-op in runtime/medaka_rt.c. No other
 * link takes this file: the emitter, the probes and user programs keep libgc's
 * own threshold.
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
 * MEDAKA_GC_HEADROOM=<factor> overrides the factor; 1 turns it off. Against a
 * libgc without the patch (GC_PREFIX, or the system fallback) this compiles to
 * nothing. The values are source, so the runtime fingerprint covers them and a
 * change relinks a warm tree's ./medaka. */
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
