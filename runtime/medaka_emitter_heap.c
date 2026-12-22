/* The initial GC heap of ./medaka_emitter, which test/build_native_medaka.sh
 * links in at stage A over the weak `mdk_gc_initial_heap_bytes` of
 * runtime/medaka_rt.c. No other link takes this file: user programs keep the
 * weak 0.
 *
 * Every `medaka build` and native `medaka test` runs the emitter, which from
 * Boehm's 64 KiB start collects 14 to 46 times. Over ten emitter calls (hello,
 * six stdlib test files, two bench fixtures, pds/serve), 128 MiB cut every
 * one's instructions, by 5.7% to 32%, at +22 to +104 MB maxrss. 64 MiB made
 * map_test 4.8% worse: fewer collections that land at larger live heaps can
 * cost more. archive/perf/2026-12-15-emitter-heap-and-core-fold.2Ggvbd/REPORT.md
 * holds the measurement.
 *
 * The same link takes the collection headroom ./medaka has.
 *
 * The value is source, so the emitter's source fingerprint covers it and a
 * change relinks a warm tree's emitter. */
#include "medaka_gc_headroom.c"

const long long mdk_gc_initial_heap_bytes = 134217728;
