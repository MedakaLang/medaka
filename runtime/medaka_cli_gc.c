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
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <gc.h>

#ifdef GC_MDK_HEADROOM
void mdk_gc_configure(void) {
  long long factor = 3;
  const char *headroom = getenv("MEDAKA_GC_HEADROOM");
  if (headroom != NULL) factor = strtoll(headroom, NULL, 10);
  if (factor > 1) GC_mdk_set_headroom((GC_word)factor, (GC_word)536870912);
}
#endif

/* A ./medaka linked or copied as `medaka_emitter` is the emitter: many scripts
 * run a file of that name.  compiler/driver/medaka_cli.mdk reads the variable.
 * As the emitter it answers `buildFingerprint` with the emitter's digest, which
 * the build writes into this file's translation unit beside ./medaka's own
 * (test/build_native_medaka.sh, the provenance object). */
extern const char mdk_emitter_fingerprint_str[];
extern const char *mdk_build_fingerprint_said;

void mdk_program_named(int argc, char **argv) {
  const char *mode = getenv("MEDAKA_EMITTER_MODE");
  int emitter = mode != NULL && strcmp(mode, "1") == 0;
  if (!emitter && argc >= 1 && argv[0] != NULL) {
    const char *slash = strrchr(argv[0], '/');
    if (strcmp(slash != NULL ? slash + 1 : argv[0], "medaka_emitter") == 0) {
      setenv("MEDAKA_EMITTER_MODE", "1", 1);
      emitter = 1;
    }
  }
  if (emitter && mdk_emitter_fingerprint_str[0] != '\0')
    mdk_build_fingerprint_said = mdk_emitter_fingerprint_str;
}

/* Whether stdin holds input it has already taken from the descriptor, which poll
 * cannot see; 1 when the C library gives no way to tell. */
static int mdk_stdin_has_buffered(void) {
#if defined(__GLIBC__)
  return stdin->_IO_read_ptr < stdin->_IO_read_end;
#elif defined(__APPLE__)
  return stdin->_r > 0;
#else
  return 1;
#endif
}

/* `medaka mcp` stays open between calls, on a machine that runs several. A call can
 * leave the heap many times the size of what is still live, and libgc keeps that
 * space for the next allocation. So once a second has passed without a request, and
 * the heap, or what a collection found free in it, is well above what the last such
 * pause left, it is collected and the free blocks are unmapped. The free space is what
 * shows that a server moved to a smaller project, for which the heap never grows.
 *
 * That takes several collections: the second lets go of a small object block that was
 * in use before (reuse-busy-empty-blocks.patch), and a free block is unmapped two
 * collections after that. A request ends it after the collection that is running; one
 * that comes within the second never waits.
 *
 * The headroom above is for a command that ends; here it would only raise the peak.
 *
 * Other commands return at once: only a server knows that nothing is running while
 * it reads. */
#define MDK_IDLE_MS 1000
#define MDK_IDLE_HEAP ((size_t)192 << 20)
#define MDK_IDLE_GROWTH ((size_t)128 << 20)
#define MDK_IDLE_MIN_ROUNDS 4
#define MDK_IDLE_MAX_ROUNDS 8

void mdk_awaiting_line(int argc, char **argv) {
  static int is_server = -1;
  static size_t held = 0;
  static size_t spare = 0;
  if (is_server < 0) {
    is_server = argc > 1 && strcmp(argv[1], "mcp") == 0;
#ifdef GC_MDK_HEADROOM
    if (is_server && getenv("MEDAKA_GC_HEADROOM") == NULL) GC_mdk_set_headroom(1, 0);
#endif
  }
  /* The heap size libgc gives leaves out what is unmapped. */
  size_t heap = GC_get_heap_size();
  if (!is_server || heap < MDK_IDLE_HEAP) return;
  if (heap < held + MDK_IDLE_GROWTH && GC_get_free_bytes() < spare + MDK_IDLE_GROWTH)
    return;
  if (mdk_stdin_has_buffered()) return;
  struct pollfd input = { .fd = 0, .events = POLLIN };
  if (poll(&input, 1, MDK_IDLE_MS) != 0) return;
  for (int round = 1; round <= MDK_IDLE_MAX_ROUNDS; round++) {
    GC_gcollect_and_unmap();
    size_t left = GC_get_heap_size();
    if (round >= MDK_IDLE_MIN_ROUNDS && left >= heap) break;
    heap = left;
    if (poll(&input, 1, 0) != 0) return;
  }
  held = GC_get_heap_size();
  spare = GC_get_free_bytes();
}
