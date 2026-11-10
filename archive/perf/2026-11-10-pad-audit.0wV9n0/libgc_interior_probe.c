/* Probe: what libgc 8.2 honours with GC_all_interior_pointers on and off.
 *
 * Build against the installed static archive (the same one `medaka build`
 * links when present):
 *   cc -O0 -o probe libgc_interior_probe.c /usr/lib/x86_64-linux-gnu/libgc.a -lpthread
 * Run:  ./probe on    (default mode, GC_set_all_interior_pointers(1))
 *       ./probe off   (GC_set_all_interior_pointers(0) before GC_INIT)
 *       ./probe off-disp8  (off, plus GC_register_displacement(8))
 *
 * Each case allocates a victim with a finalizer, leaves exactly one reference
 * of the kind under test, forces two full collections and reports whether the
 * finalizer ran ("FREED") or not ("kept").  A conservative collector can keep a
 * victim through a stale stack word, so a "kept" result in a case that expects
 * FREED is inconclusive; a FREED result is not. */
#define GC_THREADS
#include <gc.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static volatile int finalized[32];
static void fin(void *obj, void *cd) { (void)obj; finalized[(long)cd] = 1; }

static char *volatile g_static_slot;   /* .bss, scanned as a root segment */
static __thread char *volatile t_tls_slot;

/* Allocate a victim of `n` bytes, register its finalizer, return base + off.
 * noinline so the base word dies with this frame. */
static __attribute__((noinline)) char *victim(size_t n, long id, size_t off) {
  char *p = GC_malloc(n);
  memset(p, 0x5a, n);
  GC_register_finalizer(p, fin, (void *)id, 0, 0);
  return p + off;
}

/* Scrub stack below the caller so stale base words do not keep victims. */
static __attribute__((noinline)) void scrub(void) {
  volatile char buf[64 * 1024];
  memset((char *)buf, 0, sizeof buf);
}

static __attribute__((noinline)) void collect(void) {
  scrub();
  GC_gcollect();
  GC_gcollect();
  GC_invoke_finalizers();
}

static const char *verdict(long id) { return finalized[id] ? "FREED" : "kept"; }

/* 1: interior pointer (base+8) held only on the stack. */
static __attribute__((noinline)) void case_stack_interior(void) {
  char *volatile p = victim(32, 1, 8);
  collect();
  printf("1 stack interior +8 (32B obj):            %s\n", verdict(1));
  if (p[0] != 0x5a) printf("  CONTENT CHANGED\n");
}

/* 2: interior pointer (base+8) held only in a heap cell. */
static __attribute__((noinline)) void case_heap_interior(void) {
  char **volatile holder = GC_malloc(32);
  holder[0] = victim(32, 2, 8);
  collect();
  printf("2 heap interior +8 (32B obj):             %s\n", verdict(2));
}

/* 3: interior pointer (base+24) in a heap cell: the String-bytes offset. */
static __attribute__((noinline)) void case_heap_interior24(void) {
  char **volatile holder = GC_malloc(32);
  holder[0] = victim(48, 3, 24);
  collect();
  printf("3 heap interior +24 (48B obj):            %s\n", verdict(3));
}

/* 4: interior pointer in a static (.bss) slot. */
static __attribute__((noinline)) void case_static_interior(void) {
  g_static_slot = victim(32, 4, 8);
  collect();
  printf("4 static interior +8:                     %s\n", verdict(4));
  g_static_slot = 0;
}

/* 5: interior pointer in a GC_malloc_uncollectable block. */
static __attribute__((noinline)) void case_uncollectable_interior(void) {
  char **volatile holder = GC_malloc_uncollectable(32);
  holder[0] = victim(32, 5, 8);
  collect();
  printf("5 uncollectable-block interior +8:        %s\n", verdict(5));
  GC_free(holder);
}

/* 6: one-past-the-end pointer of a 16-byte object, held only on the stack. */
static __attribute__((noinline)) void case_stack_one_past_end16(void) {
  char *volatile p = victim(16, 6, 16);
  collect();
  printf("6 stack one-past-end (16B obj):           %s\n", verdict(6));
  (void)p;
}

/* 7: one-past-the-end pointer of a 48-byte object, held only on the stack. */
static __attribute__((noinline)) void case_stack_one_past_end48(void) {
  char *volatile p = victim(48, 7, 48);
  collect();
  printf("7 stack one-past-end (48B obj):           %s\n", verdict(7));
  (void)p;
}

/* 8: interior pointer into the SECOND heap block of a large object (stack). */
static __attribute__((noinline)) void case_stack_large_interior(void) {
  char *volatile p = victim(20000, 8, 9000);
  collect();
  printf("8 stack interior +9000 (20000B obj):      %s\n", verdict(8));
  if (p[0] != 0x5a) printf("  CONTENT CHANGED\n");
}

/* 9: interior pointer passed in a register to a callee that collects. */
static __attribute__((noinline)) int use_in_callee(char *q) {
  collect();
  return q[0];
}
static __attribute__((noinline)) void case_register_interior(void) {
  int r = use_in_callee(victim(32, 9, 8));
  printf("9 register/arg interior +8:               %s (read %d)\n", verdict(9), r);
}

/* 10: base pointer held in a heap cell (control: must be kept in every mode). */
static __attribute__((noinline)) void case_heap_base(void) {
  char **volatile holder = GC_malloc(32);
  holder[0] = victim(32, 10, 0);
  collect();
  printf("10 heap base (control):                   %s\n", verdict(10));
}

/* 11: interior pointer in a GC_pthread_create'd thread's stack. */
static void *thread_body(void *arg) {
  (void)arg;
  char *volatile p = victim(32, 11, 8);
  collect();
  printf("11 worker-thread stack interior +8:       %s\n", verdict(11));
  (void)p;
  return 0;
}
static void case_thread_interior(void) {
  pthread_t t;
  GC_pthread_create(&t, 0, thread_body, 0);
  GC_pthread_join(t, 0);
}

/* 12: interior pointer in a __thread slot (main thread). */
static __attribute__((noinline)) void case_tls_interior(void) {
  t_tls_slot = victim(32, 12, 8);
  collect();
  printf("12 main-thread __thread interior +8:      %s\n", verdict(12));
  t_tls_slot = 0;
}

/* 13: control for case 1: the same shape with the stack slot cleared before
 * the collection.  FREED here shows that case 1's "kept" comes from the
 * interior pointer, not from a stale copy of the base. */
static __attribute__((noinline)) void case_stack_cleared_control(void) {
  char *volatile p = victim(32, 13, 8);
  p = 0;
  collect();
  printf("13 control: stack slot cleared:           %s\n", verdict(13));
  (void)p;
}

/* 14: control for case 9: the callee collects while holding nothing. */
static __attribute__((noinline)) int collect_only(void) {
  collect();
  return 0;
}
static __attribute__((noinline)) void case_register_control(void) {
  (void)victim(32, 14, 8);
  collect_only();
  printf("14 control: no reference held:            %s\n", verdict(14));
}

int main(int argc, char **argv) {
  const char *mode = argc > 1 ? argv[1] : "on";
  if (!strcmp(mode, "off") || !strcmp(mode, "off-disp8"))
    GC_set_all_interior_pointers(0);
  else
    GC_set_all_interior_pointers(1);
  GC_set_finalize_on_demand(1);
  GC_INIT();
  if (!strcmp(mode, "off-disp8")) GC_register_displacement(8);
  printf("mode=%s libgc=%d.%d.%d GC_get_all_interior_pointers()=%d\n", mode,
         GC_VERSION_MAJOR, GC_VERSION_MINOR, GC_VERSION_MICRO,
         GC_get_all_interior_pointers());
  printf("GC_size(GC_malloc(n)): 8->%zu 16->%zu 24->%zu 32->%zu 48->%zu 64->%zu\n",
         GC_size(GC_malloc(8)), GC_size(GC_malloc(16)), GC_size(GC_malloc(24)),
         GC_size(GC_malloc(32)), GC_size(GC_malloc(48)), GC_size(GC_malloc(64)));
  case_stack_interior();
  case_heap_interior();
  case_heap_interior24();
  case_static_interior();
  case_uncollectable_interior();
  case_stack_one_past_end16();
  case_stack_one_past_end48();
  case_stack_large_interior();
  case_register_interior();
  case_heap_base();
  case_thread_interior();
  case_tls_interior();
  case_stack_cleared_control();
  case_register_control();
  return 0;
}
