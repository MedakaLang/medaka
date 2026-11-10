/* Probe: an inline free-list allocator (mdk_alloc's shape) whose granule
 * formula disagrees with libgc's runtime interior-pointer mode.
 *
 * libgc's NORMAL-kind descriptor skips an object's last word whenever
 * GC_all_interior_pointers is on (it assumes the extra byte is there).  If an
 * allocator computes granules WITHOUT the byte while the collector runs WITH
 * interior pointers on, a 16-byte cell is one granule and its second word --
 * the payload of `Some x`, a Float's double, a Box's value -- is never traced.
 *
 *   cc -O0 -o igp inline_granule_probe.c /usr/lib/x86_64-linux-gnu/libgc.a -lpthread
 *   ./igp nobyte                                  # flag off, no byte: consistent
 *   GC_ALL_INTERIOR_POINTERS=1 ./igp nobyte       # env turns flag back on: inconsistent
 *   GC_ALL_INTERIOR_POINTERS=1 ./igp byte         # today's +1 formula: consistent */
#define GC_THREADS
#include <gc.h>
#define GC_ASSERT(expr) ((void)0)
#include <gc/gc_inline.h>
#include <stdio.h>
#include <string.h>

static volatile int finalized;
static void fin(void *obj, void *cd) { (void)obj; (void)cd; finalized = 1; }
static void *fl[GC_TINY_FREELISTS];
static int add_byte;

static void *inline_alloc(size_t n) {
  size_t granules = add_byte ? (n + GC_GRANULE_BYTES) / GC_GRANULE_BYTES
                             : (n + GC_GRANULE_BYTES - 1) / GC_GRANULE_BYTES;
  void *r;
  GC_FAST_MALLOC_GRANS(r, granules, fl, 0, GC_I_NORMAL, GC_malloc(n),
                       *(void **)r = 0);
  return r;
}

static __attribute__((noinline)) void **make_cell(void) {
  void **cell = inline_alloc(16);       /* [tag | payload] */
  cell[0] = (void *)7;
  void *victim = GC_malloc(32);
  memset(victim, 0x5a, 32);
  GC_register_finalizer(victim, fin, 0, 0, 0);
  cell[1] = victim;                     /* base pointer in the LAST word */
  return cell;
}

static __attribute__((noinline)) void scrub(void) {
  volatile char buf[64 * 1024];
  memset((char *)buf, 0, sizeof buf);
}

int main(int argc, char **argv) {
  add_byte = argc > 1 && !strcmp(argv[1], "byte");
  GC_set_all_interior_pointers(0);
  GC_set_finalize_on_demand(1);
  GC_INIT();
  GC_add_roots(fl, fl + GC_TINY_FREELISTS);
  void **volatile cell = make_cell();
  scrub();
  GC_gcollect();
  GC_gcollect();
  GC_invoke_finalizers();
  printf("formula=%s GC_get_all_interior_pointers()=%d GC_size(cell)=%zu: "
         "payload of a live 16B cell %s\n",
         add_byte ? "n+1" : "n", GC_get_all_interior_pointers(),
         GC_size((void *)cell), finalized ? "FREED (premature)" : "kept");
  return 0;
}
