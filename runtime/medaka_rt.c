/* Medaka native runtime — Stage 2.4 DE-RISKING SPIKE (slices 1–3).
 *
 * This is NOT the real runtime.  It is the minimal C stub the spike's emitted
 * LLVM IR links against to prove the emit -> clang -> link -> run -> diff
 * toolchain end-to-end (see archive/design/STAGE2-DESIGN.md §2.4 and the "Value
 * representation & calling convention" section of compiler/RUNTIME-DESIGN.md).
 *
 * Scope discipline (matches the emitter): integers, floats, booleans, let, if,
 * functions, (slice 3) algebraic data types + pattern matching, and (native
 * extern catalog slice 1) heap Strings + the minimal string/IO leaf externs
 * (`mdk_str_lit`, `mdk_print_str`, `mdk_int_to_string`).  ADT and String cells
 * box through the same mdk_alloc below.  No closures / records / dispatch beyond
 * what the emitter already drives.
 *
 * VALUE REPRESENTATION (PROVISIONAL — see RUNTIME-DESIGN.md, revisable):
 *   A Medaka value is a uniform 64-bit word (`i64` in the IR).
 *     - Integers are IMMEDIATE: word = (n << 1) | 1   (low bit 1 => tagged int).
 *       63-bit signed range; untag = word >> 1 (arithmetic).
 *     - Booleans reuse the immediate-int encoding (0 / 1) — slice 1 is statically
 *       typed, so the emitter picks the print routine by static type and never
 *       needs to tell a Bool from an Int at runtime.  A polymorphic rep will need
 *       to (a documented limitation surfaced by this spike).
 *     - Floats are BOXED: word is a pointer (low bit 0, malloc is >=8-aligned) to
 *       a 16-byte heap cell { i64 header = TAG_FLOAT, double payload }.  This is
 *       what surfaces "floats don't fit in a tagged-int word" -> the alloc below.
 *     - ADT values are BOXED (slice 3): word is a pointer to a cell
 *       { i64 tag (constructor name hashed), field0, field1, ... } — one 8-byte
 *       word each.  Same boxed-pointer discipline as Float, extended to n fields;
 *       allocated through the same mdk_alloc.
 *
 * The tag arithmetic lives in the EMITTED IR (so the cost is visible); these
 * helpers take/return *native* C scalars (the emitter untags/unboxes first).
 *
 * GC: the spike now runs on the Boehm conservative collector (bdw-gc).  mdk_alloc
 *   routes to GC_malloc; immediates are odd words (low bit 1), so Boehm never
 *   mistakes an Int/Char/Bool/Unit/nullary-ctor for a pointer, and every boxed
 *   value is an 8-byte-aligned real pointer Boehm tracks natively
 *   (RUNTIME-DESIGN.md §8.0 fact 3, §8.1).  Precise GC remains future work.
 */
/* _GNU_SOURCE: on glibc/Linux, pthread_getattr_np (used by the P0-2 fault
 * backstop to find the worker stack bounds) is only declared under it.  No-op on
 * Darwin, which uses pthread_get_stackaddr_np instead. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "medaka_runtime.h"

/* ---- The functions generated code calls most ------------------------------------
 *
 * They stand first and use nothing of this file but the declarations beside them,
 * so that a build can compile them as a module of their own.
 *
 * The compiler's build links this file as ThinLTO bitcode with cross-module
 * importing turned off and MDK_LTO_IMPORT_HOT defined, which makes these the only
 * functions inlined into generated code (test/build_native_medaka.sh,
 * "CROSS-PARTITION IMPORTING"). The linker compiles a module again whenever a
 * module it inlines from changes, whichever function changed there. So that build
 * compiles this file twice: with MDK_HOT_ONLY, which keeps these functions alone,
 * and with MDK_HOT_ELSEWHERE, which keeps everything else and only declares them.
 * An edit below this block then leaves the first module as it was, and no
 * generated code is compiled again for it. With neither defined the file is one
 * module, which is how every other build links it. */
#include <string.h>

typedef long long mdk_i64;

#ifdef MDK_LTO_IMPORT_HOT
#define MDK_HOT __attribute__((always_inline))
#else
#define MDK_HOT
#endif

/* What these functions call below the block. `mdk_apply_loop` is this file's own
 * until the block is a module apart, which has to name it. */
#if defined(MDK_HOT_ONLY) || defined(MDK_HOT_ELSEWHERE)
#define MDK_HOT_CALLEE __attribute__((visibility("hidden")))
#else
#define MDK_HOT_CALLEE static
#endif
void *mdk_alloc_atomic(long long n);
MDK_HOT_CALLEE mdk_i64 mdk_apply_loop(mdk_i64 cw, mdk_i64 argc, const mdk_i64 *argv,
                                      struct mdk_apply_transfer *transfer);
/* The write barrier's state and its paths out of line: see mdk_gc_generational. */
extern int mdk_gc_generational;
/* Nonzero while a store needs its slow path: generational mode, or a region open. */
extern int mdk_wb_active;
MDK_HOT_CALLEE void mdk_gc_wb_slow(void *cell);
MDK_HOT_CALLEE void mdk_gc_wb_val_slow(void *base, long long value);

/* The Ordering words `mdk_lt`, `mdk_eq` and `mdk_gt` return, written out because a
 * call to them from a module apart would not be folded. */
#define MDK_ORD_LT ((MDK_TAG_LT << 1) | 1)
#define MDK_ORD_EQ ((MDK_TAG_EQ << 1) | 1)
#define MDK_ORD_GT ((MDK_TAG_GT << 1) | 1)

#ifdef MDK_HOT_ELSEWHERE
mdk_i64 __mdk_apply(mdk_i64 cw, mdk_i64 argc,
                    const mdk_i64 * __attribute__((noescape)) argv);
long long mdk_string_eq(long long a, long long b);
long long mdk_string_append_n(long long n, const long long *argv);
long long mdk_cons(long long head, long long tail);
long long mdk_list_append(long long xs, long long ys);
long long mdk_string_compare(long long a, long long b);
long long mdk_string_compare_raw(long long a, long long b);
extern const long long MDK_ABI_SYMBOL;
#else
/* Referenced by every native program to reject incompatible runtime objects. It is
 * here because the linker copies a constant's value into each module that reads it,
 * which makes that module depend on the one holding the constant. */
const long long MDK_ABI_SYMBOL = MDK_ABI_VERSION;
/* Here for the same reason: the barrier's test, inlined into generated code, reads it,
 * and the linker copies the definition of a variable as it does a constant's. */
int mdk_gc_generational = 0;
int mdk_wb_active = 0;

/* Argument vectors are borrowed: PAPs copy their elements, never the vector. */
MDK_HOT mdk_i64 __mdk_apply(mdk_i64 cw, mdk_i64 argc,
                    const mdk_i64 * __attribute__((noescape)) argv) {
  return mdk_apply_loop(cw, argc, argv, NULL);
}

/* String equality on two boxed String cells.  Returns a TAGGED Medaka Bool word
 * (3 = True, 1 = False, matching the emitter's `if b then "3" else "1"` rep), so
 * the literal-switch emitter can `icmp eq i64 r, 3` to branch.  Two strings are
 * equal iff equal byte_len and byte-identical payload (codepoint count is a cache
 * of byte content, so byte_len + memcmp is sufficient and exact). */
MDK_HOT long long mdk_string_eq(long long a, long long b) {
  const char *ca = (const char *)a;
  const char *cb = (const char *)b;
  long long la = ((const long long *)ca)[1];
  long long lb = ((const long long *)cb)[1];
  if (la != lb) return 1;
  if (memcmp(ca + 24, cb + 24, (size_t)la) != 0) return 1;
  return 3;
}

/* Append n String cells in one allocation: the emitter's left-nested `++` chain
   `a ++ b ++ c ...` with three or more String operands (llvm_emit.mdk emitBin).
   argv[i] is the i-th operand's cell word, in left-to-right order.  Same invariant
   as mdk_string_append above: the codepoint count is additive over the operands,
   so the result's count is the sum of each operand's stored count.  One atomic
   allocation and one blit per operand, instead of n-1 allocations and a re-copy
   of the growing prefix. */
MDK_HOT long long mdk_string_append_n(long long n, const long long *argv) {
  long long total = 0;
  long long cps = 0;
  for (long long i = 0; i < n; i++) {
    const long long *s = (const long long *)argv[i];
    total += s[1];
    cps += s[2];
  }
  char *cell = (char *)mdk_alloc_atomic(24 + total + 1);
  ((long long *)cell)[0] = MDK_STR_TAG;
  ((long long *)cell)[1] = total;
  ((long long *)cell)[2] = cps;
  char *dst = cell + 24;
  for (long long i = 0; i < n; i++) {
    const long long *s = (const long long *)argv[i];
    memcpy(dst, (const char *)s + 24, (size_t)s[1]);
    dst += s[1];
  }
  cell[24 + total] = '\0';
  return (long long)cell;
}

MDK_HOT long long mdk_cons(long long head, long long tail) {
  long long *c = (long long *)mdk_alloc(24); c[0] = MDK_TAG_CONS; c[1] = head; c[2] = tail;
  return (long long)c;
}

/* Append two persistent lists (++ on List, E2a).
   Walks xs collecting heads into a stack array, then conses them onto ys
   back-to-front so the result is xs ++ ys.  ys is shared (not copied). */
MDK_HOT long long mdk_list_append(long long xs, long long ys) {
  long long n = 0;
  for (long long w = xs; (w & 1) == 0; w = ((const long long *)w)[2]) n++;
  if (n == 0) return ys;
  long long *heads = (long long *)mdk_alloc_private(8 * n);
  long long i = 0;
  for (long long w = xs; (w & 1) == 0; w = ((const long long *)w)[2])
    heads[i++] = ((const long long *)w)[1];
  long long acc = ys;
  for (long long j = n - 1; j >= 0; j--) acc = mdk_cons(heads[j], acc);
  return acc;
}

static inline unsigned long long mdk_first_bytes(const char *s, int n) {
  unsigned long long word = 0;
  if (n == 8) { memcpy(&word, s, 8); return __builtin_bswap64(word); }
  unsigned int half;
  memcpy(&half, s, 4);
  return __builtin_bswap32(half);
}

/* The three-way compare behind `Ord String`'s `compare`.  A map keyed by strings
 * compares short keys that mostly differ in their first bytes, so those are
 * compared as one big-endian word, which orders as the bytes do, and memcmp is
 * called for the rest of long ones.  Keys of 4 to 16 bytes take their last bytes
 * as a second word: where it overlaps the first, both keys hold equal bytes.
 * This is not done in mdk_string_compare_raw:
 * a caller that asks `<` and then `>` of the same pair inlines that function
 * twice, and LLVM merges the two memcmp calls only while neither copy returns
 * early. */
MDK_HOT long long mdk_string_compare(long long a, long long b) {
  const char *ac = (const char *)a, *bc = (const char *)b;
  long long al = ((const long long *)ac)[1], bl = ((const long long *)bc)[1];
  long long m = al < bl ? al : bl;
  ac += 24; bc += 24;
  if (m >= 4) {
    int n = m >= 8 ? 8 : 4;
    unsigned long long x = mdk_first_bytes(ac, n), y = mdk_first_bytes(bc, n);
    if (x == y) {
      if (m > 16) {
        int c = memcmp(ac + 8, bc + 8, (size_t)m - 8);
        if (c) return c < 0 ? MDK_ORD_LT : MDK_ORD_GT;
      } else {
        x = mdk_first_bytes(ac + m - n, n);
        y = mdk_first_bytes(bc + m - n, n);
      }
    }
    if (x != y) return x < y ? MDK_ORD_LT : MDK_ORD_GT;
  } else
    for (long long i = 0; i < m; i++) {
      unsigned char x = (unsigned char)ac[i], y = (unsigned char)bc[i];
      if (x != y) return x < y ? MDK_ORD_LT : MDK_ORD_GT;
    }
  return al < bl ? MDK_ORD_LT : al > bl ? MDK_ORD_GT : MDK_ORD_EQ;
}

/* Raw three-way string compare: -1 / 0 / 1 as a PLAIN i64 (NOT a tagged Ordering
 * cell).  Backs the emitter's string ordering operators (`<`/`>`/`<=`/`>=`): the
 * emitted IR does `icmp <pred> i64 (mdk_string_compare_raw a b), 0`, mirroring the
 * `cmp <pred> 0` idiom a C `strcmp` caller uses.  (mdk_string_compare returns an
 * Ordering ADT for the `Ord String.compare` method; this is the operator path.) */
MDK_HOT long long mdk_string_compare_raw(long long a, long long b) {
  const char *ac = (const char *)a, *bc = (const char *)b;
  long long al = ((const long long *)ac)[1], bl = ((const long long *)bc)[1];
  long long m = al < bl ? al : bl;
  int c = memcmp(ac + 24, bc + 24, (size_t)m);
  if (c == 0) c = (al < bl) ? -1 : (al > bl) ? 1 : 0;
  return c < 0 ? -1 : c > 0 ? 1 : 0;
}
/* The collector's write barrier (mdk_gc_generational has the contract).  The
 * tests stand here, inlined into generated code, so that a store costs a load
 * and a branch while the mode is off.
 *
 * `cell` may be any address inside the cell, or an address outside the heap. */
MDK_HOT void mdk_gc_wb(void *cell) {
  if (__builtin_expect(mdk_wb_active, 0)) mdk_gc_wb_slow(cell);
}

/* The barrier of generated code, called after a store of `value` into the cell
 * that starts at `base` (or a static cell, outside the heap).  A word that is
 * no cell (an immediate, or an `Option` word) is no pointer and needs no
 * barrier; that test comes first because it reads no memory, and it folds away
 * where the link can see the word.
 *
 * Generated code calls this and writes no test of its own: a branch on a
 * stored word in a function's IR is a branch its source did not write, and
 * pds/test/constant_time_signing.sh counts those in the signing closure. */
MDK_HOT void mdk_gc_wb_val(void *base, long long value) {
  if (MDK_IS_CELL_WORD(value) && __builtin_expect(mdk_wb_active, 0))
    mdk_gc_wb_val_slow(base, value);
}
#endif /* MDK_HOT_ELSEWHERE */

#ifndef MDK_HOT_ONLY
#include <dirent.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <limits.h>
#include <math.h>
#include <string.h>
#include <stdnoreturn.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/statvfs.h>
#include <time.h>
#include <unistd.h>
#include <sys/wait.h>
#include <signal.h>
#include <sys/ucontext.h>
#include <spawn.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <netdb.h>
#include <arpa/inet.h>
#include <poll.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <sys/random.h>
#ifdef __linux__
#include <sys/syscall.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#if __has_include(<linux/openat2.h>)
#include <linux/openat2.h>
#define MDK_HAVE_OPENAT2 1
#endif
#endif
#include <sys/ioctl.h>
#include <sched.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif
#include <pthread.h>
#if defined(__x86_64__) && (defined(__clang__) || defined(__GNUC__))
#include <cpuid.h>
#include <immintrin.h>
#define MDK_X86_SHA 1
#endif
/* GC_THREADS MUST be defined before <gc.h> so Boehm exposes GC_pthread_create /
 * GC_pthread_join.  The compiler runs its whole pipeline on a large-stack worker
 * thread (see `int main` at the bottom of this file); a thread created with raw
 * pthread_create would NOT have its stack registered as a GC root, so Boehm would
 * collect still-live objects and corrupt the heap.  GC_pthread_create registers
 * the worker's stack, keeping conservative scanning correct on it. */
#include "medaka_process.h"
/* A process API reference extracts its archive member; this weak hook alone must not. */
#ifdef __APPLE__
extern void mdk_process_submission_init(void) __attribute__((weak_import));
#else
extern void mdk_process_submission_init(void) __attribute__((weak));
#endif
#define GC_THREADS
#include <gc.h>
/* gc_inline.h asserts each allocation's size with GC_size, a call per cell, unless
 * GC_ASSERT is already defined.  mdk_alloc's fast path must not pay it. */
#define GC_ASSERT(expr) ((void)0)
#include <gc/gc_inline.h>
#include <gc/gc_mark.h>

/* Static cells are described by the compiler, never by probing a foreign
   address. A registered table stays where its program put it until a lookup:
   most programs ask for no cell. The first lookup after a registration
   publishes one table of every cell seen so far. Published tables are immutable
   and stay live until exit, as another thread may be reading one. */
struct mdk_static_segment {
  struct mdk_static_segment *next;
  const struct mdk_static_cell *cells;
  size_t count;
  /* `cells` is a closed hash table by address of `count` places, a power of two
     at most half full, where an empty place has a NULL address; and `next` is
     NULL. */
  int indexed;
};
static _Atomic(struct mdk_static_segment *) mdk_static_segments;

void mdk_register_static_cells(const void *rows, long long count) {
  if (count == 0) return;
  if (count < 0 || !rows || (uint64_t)count > SIZE_MAX / sizeof(struct mdk_static_cell)) abort();
  struct mdk_static_segment *segment = malloc(sizeof(*segment));
  if (!segment) abort();
  *segment = (struct mdk_static_segment){.cells = rows, .count = (size_t)count};
  segment->next = atomic_load_explicit(&mdk_static_segments, memory_order_relaxed);
  while (!atomic_compare_exchange_weak_explicit(&mdk_static_segments, &segment->next,
          segment, memory_order_release, memory_order_relaxed)) {}
}

static inline size_t mdk_static_place(const void *address, size_t places) {
  return (size_t)(((uint64_t)(uintptr_t)address * UINT64_C(0x9E3779B97F4A7C15)) >> 32) & (places - 1);
}

/* A cell two tables describe must have one size. */
static void mdk_index_static_cell(struct mdk_static_cell *table, size_t places,
                                  const struct mdk_static_cell *cell) {
  uintptr_t address = (uintptr_t)cell->address;
  if (!address || address % _Alignof(long long) || cell->words <= 0 ||
      (uint64_t)cell->words > (uint64_t)LLONG_MAX / sizeof(long long) ||
      (uint64_t)cell->words > (UINTPTR_MAX - address) / sizeof(long long)) abort();
  size_t at = mdk_static_place(cell->address, places);
  while (table[at].address && table[at].address != cell->address) at = (at + 1) & (places - 1);
  if (table[at].address && table[at].words != cell->words) abort();
  table[at] = *cell;
}

static __attribute__((noinline)) const struct mdk_static_segment *mdk_indexed_static_cells(void) {
  struct mdk_static_segment *head =
      atomic_load_explicit(&mdk_static_segments, memory_order_acquire);
  while (!head->indexed) {
    size_t total = 0, places = 8;
    for (const struct mdk_static_segment *s = head; s; s = s->next)
      if (__builtin_add_overflow(total, s->count, &total)) abort();
    if (total > SIZE_MAX / 8 / sizeof(struct mdk_static_cell)) abort();
    while (places < 2 * total) places *= 2;
    struct mdk_static_cell *table = calloc(places, sizeof(*table));
    struct mdk_static_segment *indexed = malloc(sizeof(*indexed));
    if (!table || !indexed) abort();
    for (const struct mdk_static_segment *s = head; s; s = s->next)
      for (size_t i = 0; i < s->count; ++i)
        if (!s->indexed || s->cells[i].address) mdk_index_static_cell(table, places, s->cells + i);
    *indexed = (struct mdk_static_segment){.cells = table, .count = places, .indexed = 1};
    if (atomic_compare_exchange_strong_explicit(&mdk_static_segments, &head, indexed,
            memory_order_acq_rel, memory_order_acquire)) return indexed;
    /* Another thread registered a table or published its own index first. */
    free(table);
    free(indexed);
  }
  return head;
}

/* The bytes of a registered static cell, or 0 for any other address. */
long long mdk_static_cell_bytes(const void *address) {
  const struct mdk_static_segment *head =
      atomic_load_explicit(&mdk_static_segments, memory_order_acquire);
  if (!head || !address) return 0;
  if (!head->indexed) head = mdk_indexed_static_cells();
  for (size_t at = mdk_static_place(address, head->count); head->cells[at].address;
       at = (at + 1) & (head->count - 1))
    if (head->cells[at].address == address)
      return head->cells[at].words * (long long)sizeof(long long);
  return 0;
}

/* Initial heap to pre-expand, in bytes, for the compiler's own binaries only:
 * test/build_native_medaka.sh links a definition into ./medaka (the stage-B
 * provenance object) and into ./medaka_emitter (stage A). Every other link (user
 * programs, the seed) keeps the weak 0, so none of them pre-expand the heap. An
 * explicit GC_INITIAL_HEAP_SIZE in the environment wins. */
__attribute__((weak)) const long long mdk_gc_initial_heap_bytes = 0;

/* The floor `mdk_gc_init` puts under the allocation between two collections,
 * which is about what it can add to a program's peak memory. */
#define MDK_GC_MIN_ALLOC ((size_t)32 << 20)

/* Collector settings for one binary, run at the end of mdk_gc_init, after GC_INIT
 * and before the first allocation. runtime/medaka_gc_headroom.c overrides it for
 * ./medaka and ./medaka_emitter; every other link keeps this no-op. The override, not this file, calls
 * any libgc function the vendored patches add, so this file links against any
 * libgc whatever headers it was compiled with. */
__attribute__((weak)) void mdk_gc_configure(void) {}

/* Called with the command line before readLineOpt reads, when a line may be long
 * in coming. runtime/medaka_cli_gc.c overrides it for ./medaka, whose servers give
 * memory back here; every other link keeps this no-op. */
__attribute__((weak)) void mdk_awaiting_line(int argc, char **argv) { (void)argc; (void)argv; }

/* Called first thing in main, before any Medaka code, with the command line.
 * runtime/medaka_cli_gc.c overrides it for ./medaka, which answers to more than
 * one program name; every other link keeps this no-op. */
__attribute__((weak)) void mdk_program_named(int argc, char **argv) { (void)argc; (void)argv; }

/* Initialize Boehm once before main().  This runtime owns `int main` (bottom of
 * this file); the emitted IR's entry is `mdk_program_main`, which we run on a
 * GC_pthread_create'd large-stack worker thread.  A constructor runs first, near
 * the bottom of the process stack, which is where GC_INIT wants to capture the
 * (main-thread) stack base; the worker thread's own stack is registered
 * separately by GC_pthread_create.  GC_malloc would otherwise lazily init on its
 * first call. */

static void *mdk_gc_oom(size_t bytes);
static void mdk_gc_warn(char *msg, GC_word arg);
static GC_warn_proc mdk_gc_prev_warn = 0;

/* Forced-collection knob for gates and measurement: MDK_GC_STRESS=N (N >= 1)
 * makes every Nth trip through an out-of-line allocator path run a full
 * collection first.  Read once in mdk_gc_init; 0 means off.  The counter is
 * process-wide and atomic so that allocating threads (the main worker and
 * process workers) share one cadence without a data race.  A trip is
 * mdk_alloc_refill, mdk_alloc_atomic_refill, or the GC_malloc fallback of a libgc
 * other than 8.2; neither free-list hit path ever counts, so the knob adds
 * nothing there.  A refill fires only when one size class of one thread's list
 * ran dry, so every other class's list, and every other thread's, still holds
 * cells at that moment: the collection runs with per-thread free lists
 * populated, which is the state that inline free lists must keep reachable.
 * With an inline path off (mdk_inline_alloc_ok, mdk_atomic_inline_ok == 0) every
 * allocation on that path is a trip. */
static long mdk_gc_stress_every = 0;
static long mdk_gc_stress_count = 0;

/* The two entry points of the vendored libgc's many-under-manual-vdb.patch:
 * generational mode needs both and stays off without them.
 *
 * Compiled against any other libgc's headers (the patch's gc.h defines the
 * macro tested here) they are null constants, the mode can never be asked for,
 * and the compiler drops its code from this file, the check of the marks
 * included: a program linked against an installed libgc does not carry it.
 *
 * Compiled against the vendored headers this file may still be linked against
 * the installed libgc (an object written by --emit-rt-obj is), so the
 * reference is a weak one, which an ELF link leaves null when the library has
 * no such symbol.  A Mach-O link has no such reference to a static library, so
 * the mode is not offered there. */
#if defined(GC_MDK_MANY_UNDER_MANUAL_VDB) && defined(__ELF__)
extern void GC_mdk_set_many_under_manual_vdb(int) __attribute__((weak));
extern void GC_mdk_collect_by_rule(void) __attribute__((weak));
static void (*const mdk_gen_set_many)(int) = GC_mdk_set_many_under_manual_vdb;
static void (*const mdk_gen_collect)(void) = GC_mdk_collect_by_rule;
#else
static void (*const mdk_gen_set_many)(int) = NULL;
static void (*const mdk_gen_collect)(void) = NULL;
#endif

/* In generational mode the forced collection is the one an allocation would
 * start: partial unless a full one is due.  GC_gcollect is always full, and a
 * full collection never shows a missed write barrier. */
static __attribute__((noinline)) void mdk_gc_stress_collect(void) {
  if (mdk_gc_generational && mdk_gen_collect != NULL) {
    mdk_gen_collect();
    return;
  }
  GC_gcollect();
}

static inline void mdk_gc_stress_tick(void) {
  if (__builtin_expect(mdk_gc_stress_every > 0, 0) &&
      __atomic_add_fetch(&mdk_gc_stress_count, 1, __ATOMIC_RELAXED) %
              mdk_gc_stress_every == 0)
    mdk_gc_stress_collect();
}

/* Nonzero when mdk_alloc may use inline free lists: only with interior
 * pointers off, because the cell sizes below carry no padding byte. */
static int mdk_inline_alloc_ok = 0;

/* Nonzero when mdk_alloc_atomic may use inline pointer-free free lists: the
 * conditions of mdk_inline_alloc_ok, plus incremental collection off. */
static int mdk_atomic_inline_ok = 0;

/* Nonzero when mdk_alloc_fields may use its uncleared kind: the conditions of
 * mdk_atomic_inline_ok.  mdk_fields_kind is that kind. */
static int mdk_fields_inline_ok = 0;
static unsigned mdk_fields_kind;

#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2
static GC_start_callback_proc mdk_prev_start_callback;
static void GC_CALLBACK mdk_drop_fields_lists(void);
static GC_push_other_roots_proc mdk_prev_push_other_roots;
static void GC_CALLBACK mdk_push_atomic_lists(void);
static GC_on_collection_event_proc mdk_prev_collection_event;
static void GC_CALLBACK mdk_generational_event(GC_EventType event);
#endif

/* Nonzero when the collector runs in libgc's generational mode with manual
 * dirty bits.  A partial collection then traces from the roots and from the
 * marked cells of pages recorded dirty since the last collection, and leaves
 * every other marked cell untraced; marks are kept until the next full
 * collection.  The contract that makes this sound:
 *   - a cell is unmarked when it is handed out, so its first collection traces
 *     it: every list of this file is emptied at GC_EVENT_MARK_START
 *     (mdk_generational_event).  libgc's own thread-local lists are not: it marks
 *     their cells, so no pointer-bearing cell below MDK_ALLOC_INLINE_LIMIT may
 *     come from GC_malloc in the mode (none does: mdk_alloc, mdk_alloc_fields);
 *   - a pointer stored into a cell the storing function did not hold on its
 *     stack at every collection since the cell's allocation is followed by
 *     mdk_gc_wb on the cell, before the next allocation.  Emitted code has two
 *     such stores, setRef and arraySetUnsafe; runtime helpers call it at their
 *     own stores, held or not;
 *   - a store into a cell held all the while needs none, and emitted code
 *     writes none where it fills a cell it allocated (constructors, array
 *     builders, tail-construction holes, the closures of a recursive group).
 *     This is libgc's rule, not ours: in a threaded build it records dirty
 *     every cell a stack or a register points into when a collection runs
 *     (GC_mark_and_push_stack), which holds with interior pointers off, the
 *     only setting this file turns the mode on with.  The fixtures of
 *     test/gc_generational_test.mdk that build lists and arrays fail under the
 *     check of the marks if a libgc stops doing so;
 *   - runtime/vm/ stores without the barrier, so loading a bytecode object
 *     turns the mode off (mdk_gc_generational_off).
 * The environment, read once in mdk_gc_init:
 *   MEDAKA_GC_GENERATIONAL=1   the mode from the program's first call;
 *   MEDAKA_GC_GENERATIONAL=N   (N > 1) the mode once N MiB of heap are in use
 *                              after a collection;
 *   MEDAKA_GC_GEN_MIN_ALLOC_MB the least allocation between two collections;
 *   MEDAKA_GC_GEN_VERIFY=1     the check of the barrier (mdk_gen_verify_marks);
 *   MEDAKA_GC_GEN_NOBARRIER=1  every barrier a no-op: the fault the check must
 *                              find, for its own test;
 *   MEDAKA_GC_GEN_STATS=1      counters on stderr at exit.
 * MDK_GC_STRESS=N then forces the collection an allocation would start, a
 * partial one unless a full one is due.  The mode needs the vendored libgc
 * (mdk_gen_set_many) and stays off, whatever the environment, without it.
 *
 * `mdk_gc_generational`, the mode's switch, is defined among the functions
 * inlined into generated code, at the top of this file. */
static int mdk_gen_verify;

/* What MEDAKA_GC_GEN_STATS=1 prints at exit: barrier calls past the inline test,
 * and those that recorded a marked cell. */
static unsigned long long mdk_wb_calls, mdk_wb_old;
/* Collections since the mode came on, and how many of them were full ones. */
static unsigned long mdk_gen_collections, mdk_gen_full;
/* What the check of the marks read: its runs, the cells, and the pointers among
 * their words. */
static unsigned long long mdk_verify_runs, mdk_verify_cells, mdk_verify_pointers;
/* Pointers from a dead cell left marked to a cell freed since: see the check. */
static unsigned long long mdk_verify_stale;
/* Set by the collection start callback, which runs for full collections only,
 * and cleared when marking ends. */
static int mdk_gen_marking_full;
/* Zero under MEDAKA_GC_GEN_NOBARRIER=1: every barrier is a no-op. */
static int mdk_wb_on = 1;

/* ---- regions: an arena for the cells one call builds -----------------------------
 *
 * `regionEnter site` opens a region and `regionLeave token w` closes it and
 * returns `w` (stdlib/runtime.mdk; `withRegion` of compiler/support/region.mdk
 * pairs them).  They are for the compiler's own passes: a pass that allocates
 * much and returns little runs in a region, and what it leaves behind is never
 * marked or swept.  A build can also put the two calls around chosen functions
 * of any program, for tests and measurements (compiler/ir/core_region_sites.mdk).
 * docs/design/RUNTIME-REGIONS-DESIGN.md has the design and what it measured.
 *
 * Between the two calls, on the thread that opened the region:
 *   - mdk_alloc_fields and mdk_array_alloc (every cell emitted code builds) take
 *     the cell from the region's arena, a bump allocator, behind one word that
 *     holds the cell's size;
 *   - mdk_alloc (a value cell the C runtime builds) stays on the collected heap,
 *     and the cell is listed, because C code fills it with words that may be
 *     the arena's cells and no barrier sees those stores;
 *   - mdk_alloc_atomic and mdk_alloc_private stay on the collected heap and are
 *     not listed: the first holds no word to follow, the second no value past
 *     the call that filled it.
 * `regionLeave` copies out of the arena what is still reached from outside it:
 * from the word it is given, from every listed cell, from every older cell a
 * store wrote one of the region's cells into (the barrier lists those), and
 * from the statics of this file that hold a value (mdk_rgn_fwd_statics).
 * Copies go to the allocator in force outside the region: the enclosing
 * region's arena, or the collected heap.  The arena is then empty, and the next
 * region of that depth starts at its base.
 *
 * A cell is copied at most once (its size word becomes a forward), so sharing
 * and the identity of a `Ref` or an array are kept.  No code of the program
 * runs between the first copy and the end of `regionLeave`, so no stale address
 * is used.
 *
 * The exit moves cells, so unlike the collector it may not guess: every word it
 * reads must be a value, and a value that is an address inside the arena must
 * be a cell's.  What makes that so:
 *   - it reads value cells only: arena cells, listed cells, and cells the
 *     barrier listed.  Word 0 of a value cell is its header (a constructor
 *     tag, an arity, a length, a dictionary's hash), which it never reads:
 *     every layout of medaka_abi.h has its first value at word 1.  Each later
 *     word is a tagged immediate, an `Option` word, a cell's address, or a
 *     word that is no address in the arena (a closure's entry, the count of a
 *     partial application);
 *   - raw words live in pointer-free cells (a Float, a U64, a String, a
 *     ByteBlock), which it does not read, and the runtime's own structs and
 *     scratch buffers come from mdk_alloc_private, which it neither lists nor
 *     reads.  mdk_gc_wb_private is the barrier after a store into one of those;
 *   - a value that points into the arena at no cell of it ends the program: an
 *     earlier exit missed a cell, so the runtime is wrong.
 *
 * What a region asks of the code that runs in it:
 *   - one thread.  Regions belong to the thread that opened the first one (the
 *     program's thread); `regionEnter` on another opens nothing.  The
 *     runtime's other threads (the process launcher, the name lookup) are
 *     handed native copies and never a cell;
 *   - no value kept where the exit does not look: a static of C code, or a
 *     private cell, that holds a cell built in a region past the call that
 *     stored it.  This file has one static that holds a program's cells,
 *     the grants of the forms cache, and mdk_rgn_fwd_statics follows it
 *     whichever allocator built them.  Foreign code linked into a program is
 *     not looked at, which is one reason the two externs are not public;
 *   - barriers.  runtime/vm/ stores without them, so loading a bytecode object
 *     ends the mode, and is fatal inside a region.  A recover scope
 *     (mdk_recover_enter) is entered by the VM alone, after the mode has
 *     ended, so no jump leaves a region.
 *
 * Each nesting depth has its own stretch of one reservation, so the depth of an
 * address is a shift.  The collector scans every open arena as a root.
 *
 * The environment, read at the first `regionEnter`:
 *   MEDAKA_REGIONS=1         regions are opened; without it the two calls only
 *                            count, and check that they are paired;
 *   MEDAKA_REGIONS_VERIFY=1  an arena's addresses are never used again and its
 *                            pages are made unreadable at `regionLeave`, so a
 *                            use of a cell that was not copied out is a fault.
 *                            A depth with under 1 GiB of addresses left opens
 *                            no more regions; one opened with more, which then
 *                            outgrows what is left, ends the program;
 *   MEDAKA_REGIONS_SITES=1,4 only the regions of those sites are opened; a site
 *                            is a number or a name (mdk_rgn_site_row);
 *   MEDAKA_REGIONS_EVERY=N   of the calls that would open a region, every Nth
 *                            does, so that a program which enters a site many
 *                            times can be run under the check;
 *   MEDAKA_REGIONS_CENSUS=1  without MEDAKA_REGIONS=1: no region is opened, and
 *                            each site's calls and the bytes the collector
 *                            handed out inside them are counted, to say where
 *                            a region has something to free.  `outermost` is
 *                            the bytes of those of its calls that are inside
 *                            no call of another site MEDAKA_REGIONS_SITES
 *                            lists, whatever they call: what the site's
 *                            regions would hold were all the listed opened.
 *                            `deepest` is the most of a site's calls open at
 *                            one time, over 1 for a site entered again inside
 *                            itself.  A call the program ends inside is
 *                            counted with what it had allocated.  A
 *                            `regions-program` line gives what the program
 *                            allocated and the most its heap held mapped as
 *                            a collection started or the program ended,
 *                            which a site's bytes are set against
 *                            (compiler/tools/regions_cmd.mdk);
 *   MEDAKA_REGIONS_BREAK=N   the fault the check must find, for its own test:
 *                            the exit leaves out the cells the barrier listed
 *                            (1), the word `regionLeave` is given (2), the
 *                            cells the C runtime built (3);
 *   MEDAKA_REGIONS_STATS=1   counters on stderr at exit, a line for each site,
 *                            whose `alone` is the bytes its calls put in arenas
 *                            with the regions inside them counted: what its own
 *                            arenas would hand out were no other site open,
 *                            and whose `skipped` is its calls that opened no
 *                            region, which `alone` then lacks.  A region is
 *                            counted when it closes: one the program ends
 *                            inside is in no line, where the census counts
 *                            its call.
 *                            The census prints the lines whether or not it is set,
 *                            and a `regions-listed` line for each listed site
 *                            that no call named (a call on another thread
 *                            than the regions', or after the mode has ended,
 *                            is not seen);
 *   MEDAKA_REGIONS_STATS_FILE=<path>  the counters are added to the end of that
 *                            file instead, for a program whose stderr is read
 *                            by another.  The file is opened when one of the
 *                            two modes is asked for: before a program holds
 *                            itself to its effect row, which could open
 *                            nothing later, and at the first `regionEnter`
 *                            of a program that does not.  A file that cannot
 *                            be opened is said on stderr;
 *   MEDAKA_REGIONS_PROCESS=<pid>  the variables above are read by the process
 *                            of that number alone, so a program it starts,
 *                            which has its environment, opens and counts
 *                            nothing and adds nothing to its file.
 * The mode needs libgc 8.2 and stays off, whatever the environment, without it. */
#define MDK_RGN_MAX_DEPTH 16
#define MDK_RGN_STACK_SHIFT 36
#define MDK_RGN_STACK_BYTES (1ull << MDK_RGN_STACK_SHIFT)
#define MDK_RGN_AREA_BYTES (MDK_RGN_STACK_BYTES * MDK_RGN_MAX_DEPTH)
/* A cell of this many bytes or more is never an arena's (mdk_rgn_overflow). */
#define MDK_RGN_BIG (1ull << 30)
/* The low bits of the word before an arena cell; its size in bytes is above. */
#define MDK_RGN_LIVE 0xA5C1ull
#define MDK_RGN_MOVED 0xF0C1ull
#define MDK_RGN_HDR(n) (((unsigned long long)(n) << 16) | MDK_RGN_LIVE)

struct mdk_rgn {
  char *bump;  /* the next free byte */
  char *limit; /* the end of this depth's stretch */
  char *mark;  /* where this region's cells start */
  /* Cells outside the region a store wrote one of its cells into. */
  void **rem;
  size_t rem_n, rem_cap;
  /* Cells outside the region the C runtime stored words into. */
  void **note;
  size_t note_n, note_cap;
  /* (cell, bytes) of the value cells the C runtime allocated in it. */
  unsigned long long *heap;
  size_t heap_n, heap_cap;
  /* Of its bytes, the copies the regions inside it left as they closed; and
   * what those regions' calls put in arenas, the copies apart.  Zero between
   * a close and the next open. */
  unsigned long long in_bytes, sub_bytes;
};

/* The innermost open region of this thread, or NULL. */
static __thread struct mdk_rgn *mdk_rgn_cur;
/* Set by mdk_gc_barriers_emitted: this program's stores are followed by the barrier. */
static int mdk_barriers_present;
static int mdk_rgn_verify;
static void mdk_rgn_note(void *cell);
static void mdk_rgn_store(void *base, long long value);
static void mdk_rgn_check_closed(long long value);
static void mdk_rgn_bytecode_loaded(void);
static void mdk_wb_sync(void);

/* `cell` may be any address inside the cell, or an address outside the heap (a
 * tail-construction hole starts on the stack).  Only a cell a collection has
 * marked can hold a pointer the next partial collection would miss: an unmarked
 * cell is traced when it is reached. */
static void mdk_gc_wb_gen(void *cell) {
  if (!mdk_wb_on) return;
  mdk_wb_calls++;
  void *base = GC_base(cell);
  if (base == NULL || !GC_is_marked(base)) return;
  mdk_wb_old++;
  GC_end_stubborn_change(cell);
}

__attribute__((noinline)) MDK_HOT_CALLEE void mdk_gc_wb_slow(void *cell) {
  if (mdk_rgn_cur != NULL) mdk_rgn_note(cell);
  if (mdk_gc_generational) mdk_gc_wb_gen(cell);
}

void mdk_gc_wb_private(void *cell) {
  if (__builtin_expect(mdk_gc_generational, 0)) mdk_gc_wb_gen(cell);
}

/* The number of collections started, counted in generational mode only. */
static long long mdk_gc_epoch;

/* The last cell found unmarked and the last cell recorded dirty, both since the
 * collection numbered mdk_wb_seen_epoch: a cell's mark changes only in a
 * collection, and a recorded page stays recorded until the next one, so a
 * repeated store into either (a sort in an array, a counter in a Ref) is
 * answered by two compares. */
static void *mdk_wb_seen_young, *mdk_wb_seen_old;
static long long mdk_wb_seen_epoch = -1;

static void mdk_gc_wb_base_slow(void *base);

__attribute__((noinline)) MDK_HOT_CALLEE void mdk_gc_wb_val_slow(void *base, long long value) {
  if (mdk_rgn_cur != NULL) mdk_rgn_store(base, value);
  else if (__builtin_expect(mdk_rgn_verify, 0)) mdk_rgn_check_closed(value);
  if (mdk_gc_generational) mdk_gc_wb_base_slow(base);
}

static __attribute__((noinline)) void mdk_gc_wb_base_slow(void *base) {
  if (!mdk_wb_on) return;
  if (mdk_wb_seen_epoch != mdk_gc_epoch) {
    mdk_wb_seen_epoch = mdk_gc_epoch;
    mdk_wb_seen_young = mdk_wb_seen_old = NULL;
  } else if (base == mdk_wb_seen_young || base == mdk_wb_seen_old) {
    return;
  }
  mdk_wb_calls++;
  if (!(GC_is_heap_ptr(base) && GC_is_marked(base))) {
    mdk_wb_seen_young = base;
    return;
  }
  mdk_wb_old++;
  mdk_wb_seen_old = base;
  GC_end_stubborn_change(base);
}

static void mdk_gc_gen_stats(void) {
  fprintf(stderr,
          "gen-stats: barrier calls %llu, on old cells %llu, collections %lu, in the mode %lu "
          "(%lu full); checks %llu, cells read %llu, pointers %llu, of dead cells %llu\n",
          mdk_wb_calls, mdk_wb_old, (unsigned long)GC_get_gc_no(), mdk_gen_collections,
          mdk_gen_full, mdk_verify_runs, mdk_verify_cells, mdk_verify_pointers, mdk_verify_stale);
}

#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2
/* The heap size at which the mode turns on (0: not armed), and the flag a
 * finished collection raises for the next refill to look at it. */
static size_t mdk_gen_at_bytes;
static int mdk_gen_check;

/* Turn generational mode on.  With cells already allocated, libgc runs a full
 * collection here, and mdk_generational_event empties every list first, so no
 * cell is marked while free from this point on.  That collection marks a cell
 * under construction, whose later stores call no barrier where its function
 * holds it: the vendored libgc keeps the record that collection made of every
 * cell a stack holds, so the first partial collection traces the cell again. */
static void mdk_go_generational(void) {
  mdk_gen_at_bytes = 0;
  /* Unlimited: a partial collection runs to completion with the world
   * stopped, never interleaved with the mutator. */
  GC_set_time_limit(GC_TIME_UNLIMITED);
  mdk_gen_set_many(1);
  mdk_prev_collection_event = GC_get_on_collection_event();
  GC_set_on_collection_event(mdk_generational_event);
  /* The least allocation between two collections, in MiB: libgc's own rule
   * collects after about the live size, which for a small heap is every few
   * megabytes. */
  const char *min_alloc = getenv("MEDAKA_GC_GEN_MIN_ALLOC_MB");
  if (min_alloc != NULL) {
    long mb = strtol(min_alloc, NULL, 10);
    if (mb > 0) GC_set_min_bytes_allocd((size_t)mb << 20);
  }
  GC_enable_incremental();
  mdk_gc_generational = GC_is_incremental_mode() != 0;
  mdk_wb_sync();
}

/* What MEDAKA_GC_GENERATIONAL asked for, kept until the program says its code
 * calls the barrier: 0 nothing, 1 the mode from the start, N > 1 the mode once
 * N MiB of heap blocks are in use after a collection. */
static long mdk_gen_wanted_at;

/* Called from a refill, never from inside a collection: GC_get_heap_size and
 * GC_enable_incremental take the allocation lock. */
static __attribute__((noinline)) void mdk_gen_look(void) {
  mdk_gen_check = 0;
  if (mdk_gen_at_bytes != 0 && GC_get_heap_size() - GC_get_free_bytes() >= mdk_gen_at_bytes)
    mdk_go_generational();
}
#endif

/* The first call of a program whose every store into a cell is followed by the
 * barrier where the contract above asks for one; the emitter writes it at the
 * head of @mdk_program_main.  The mode is armed only here, so a program emitted
 * without barriers (the seed, an emitter built by an older compiler) runs with
 * the mode off whatever the environment says.  Regions need the same barriers
 * and open only after this call (mdk_rgn_init).
 *
 * Never inlined: the link would otherwise put this body at the head of the
 * program's entry function, where its size counts against everything else the
 * optimizer would inline there (a sieve loop ran 55% more instructions). */
__attribute__((noinline, cold)) void mdk_gc_barriers_emitted(void) {
  mdk_barriers_present = 1;
#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2
  long at = mdk_gen_wanted_at;
  mdk_gen_wanted_at = 0;
  if (at == 1) mdk_go_generational();
  else if (at > 1) mdk_gen_at_bytes = (size_t)at << 20;
#endif
}

/* For code that stores into cells without the barrier (runtime/vm): from this
 * call on every collection is a full one, which traces every cell and needs no
 * barrier.  libgc cannot leave incremental mode, so the mode's lists and events
 * stay as they are. */
void mdk_gc_generational_off(void) {
#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2
  mdk_gen_wanted_at = 0;
  mdk_gen_at_bytes = 0;
  if (mdk_gc_generational) {
    GC_set_full_freq(0);
    mdk_gc_generational = 0;
    mdk_gen_verify = 0;
  }
#endif
  mdk_rgn_bytecode_loaded();
  mdk_wb_sync();
}

__attribute__((constructor)) static void mdk_gc_init(void) {
  /* Stop libgc padding every small cell by one byte for one-past-the-end
   * pointers.  The setter must run before GC_INIT: a later call leaves the
   * collector tracing cells as if the byte were still there.  The environment
   * variable GC_ALL_INTERIOR_POINTERS=1 re-enables interior pointers inside
   * GC_INIT, so the value is read back and the inline allocator stays off
   * when it is 1.  Safe because nothing stores an interior pointer anywhere the
   * collector scans (heap, static data, uncollectable blocks) except on a
   * stack or in a register (those stay recognised), and because no runtime C
   * may read a cell through a pointer that walked to its end across an
   * allocation: with no padding byte such a pointer keeps the NEXT cell
   * alive instead of its own. */
  if (!GC_is_init_called()) GC_set_all_interior_pointers(0);
  /* MEDAKA_GC_GENERATIONAL=1 turns the mode on from the start; a larger value N
   * turns it on at the first collection that leaves N MiB or more of the heap's
   * blocks in use, so a program with a small heap never pays for it. */
  const char *generational = getenv("MEDAKA_GC_GENERATIONAL");
  long generational_at = generational != NULL ? strtol(generational, NULL, 10) : 0;
  int want_generational = generational_at >= 1;
#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2
  want_generational = want_generational && mdk_gen_set_many != NULL && mdk_gen_collect != NULL;
#else
  want_generational = 0;
#endif
  /* Read by GC_enable_incremental below; set before GC_INIT so an environment
   * GC_ENABLE_INCREMENTAL takes the manual bits too. */
  if (want_generational) GC_set_manual_vdb_allowed(1);
  GC_INIT();
  mdk_inline_alloc_ok = GC_get_all_interior_pointers() == 0;
  /* Incremental mode (GC_ENABLE_INCREMENTAL=1 sets it inside GC_INIT) lets a
   * mutator run between marking a cell and the callback's scan of its link
   * word; the callback's roots are only complete with the world stopped. */
  mdk_atomic_inline_ok = mdk_inline_alloc_ok && !GC_is_incremental_mode();
#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2
  if (mdk_atomic_inline_ok) {
    mdk_fields_kind = GC_new_kind(GC_new_free_list(), GC_DS_LENGTH, 1, 0);
    mdk_fields_inline_ok = 1;
    mdk_prev_start_callback = GC_get_start_callback();
    GC_set_start_callback(mdk_drop_fields_lists);
  }
  mdk_prev_push_other_roots = GC_get_push_other_roots();
  GC_set_push_other_roots(mdk_push_atomic_lists);
  if (want_generational && mdk_fields_inline_ok) {
    const char *verify = getenv("MEDAKA_GC_GEN_VERIFY");
    mdk_gen_verify = verify != NULL && verify[0] == '1';
    const char *nobarrier = getenv("MEDAKA_GC_GEN_NOBARRIER");
    if (nobarrier != NULL && nobarrier[0] == '1') mdk_wb_on = 0;
    const char *stats = getenv("MEDAKA_GC_GEN_STATS");
    if (stats != NULL && stats[0] == '1') atexit(mdk_gc_gen_stats);
    mdk_gen_wanted_at = generational_at;
  }
#endif
  mdk_gc_prev_warn = GC_get_warn_proc();
  GC_set_warn_proc(mdk_gc_warn);
  GC_set_oom_fn(mdk_gc_oom);
  const char *stress = getenv("MDK_GC_STRESS");
  if (stress != NULL) {
    long every = strtol(stress, NULL, 10);
    mdk_gc_stress_every = every > 0 ? every : 0;
  }
  if (mdk_gc_initial_heap_bytes > 0 && !getenv("GC_INITIAL_HEAP_SIZE"))
    GC_expand_hp((size_t)mdk_gc_initial_heap_bytes);
  /* Perf tuning (compiler/PERF-RESULTS.md): Medaka workloads are
   * allocation-heavy and mostly short-lived (the emitter alone allocates
   * ~4200 cells/run plus every cons/closure/ADT).  The default free-space
   * divisor (3) collects aggressively to keep RSS low; we trade some memory
   * for fewer collection pauses by letting the heap grow further between GCs.
   * libgc's rule alone also collects a program with a few live megabytes
   * every few megabytes it allocates, hence the floor.
   * Env var GC_FREE_SPACE_DIVISOR, when set, replaces both. */
  if (!getenv("GC_FREE_SPACE_DIVISOR")) {
    GC_set_free_space_divisor(1);
#if GC_VERSION_MAJOR > 8 || (GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR >= 2)
    if (GC_get_min_bytes_allocd() < MDK_GC_MIN_ALLOC) GC_set_min_bytes_allocd(MDK_GC_MIN_ALLOC);
#endif
  }
  mdk_gc_configure();
  /* Opened here, so a program that performs nothing still writes the log's
   * first line and a missing log means the run never started. */
  (void)mdk_performed_on();
}

/* Allocate `n` bytes in the GC heap, with GC_malloc's semantics (conservative,
 * collected); every extern that RETURNS a Medaka value goes through this single
 * entry point, so the malloc->GC swap was one function (RUNTIME-DESIGN.md §2a).
 * The result is >=8-byte-aligned, zeroed memory — satisfying the boxed-pointer
 * alignment contract the value rep relies on.  The emitted IR declares this with
 * allockind("alloc,zeroed") and noalias, so LLVM may delete an unused cell and
 * forward its stores: the function must stay free of observable side effects
 * beyond the allocation, and must return zeroed memory.
 *
 * On libgc 8.2, small cells come from this thread's own free lists through
 * Boehm's inline allocator (gc_inline.h) rather than GC_malloc, which per call
 * saves its registers, looks up libgc's thread-local lists and goes through
 * GC_malloc_kind (#503).  The contract holds the same way GC_malloc's own
 * thread-local path keeps it, which uses the same macro:
 *   - size: with interior pointers off (mdk_gc_init) a request takes `n`
 *     rounded up to 16-byte granules, at least one; GC_malloc gives it the
 *     same.  Were interior pointers on, libgc would append a byte and not
 *     trace a cell's last word, so mdk_gc_init leaves the inline path off
 *     (mdk_inline_alloc_ok) whenever GC_get_all_interior_pointers() reads 1,
 *     as GC_ALL_INTERIOR_POINTERS=1 makes it.  Any `n` that is not below
 *     MDK_ALLOC_INLINE_LIMIT as an unsigned size, a negative one included,
 *     goes to GC_malloc unchanged.  Size 0 reads the never-filled list 0 and
 *     misses into mdk_alloc_refill, which uses one granule.
 *   - zeroed: a NORMAL-kind free list holds cleared objects whose first word
 *     links to the next; the hit path clears that word.
 *   - retention: the list heads live in an uncollectable block, which the
 *     collector scans, so each list's first object is reachable from it and
 *     every later one from the link word of the one before.  A thread-local
 *     head alone would not do, since Boehm does not scan thread-local storage
 *     on every platform; the thread-local variable only finds the block.  The
 *     block is never freed, so each thread that allocates keeps one, and the
 *     cells on its lists, for the life of the process.
 * Only the NORMAL kind takes this path: a PTRFREE kind never traces a cell's
 * link word, so mdk_alloc_atomic keeps its lists reachable another way (below).
 * The hit path copies libgc 8.2's free-list encoding, so other versions use
 * GC_malloc. */
#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2

/* The smallest request that does not fit an inline free list: n rounded up to
 * granules must stay below GC_TINY_FREELISTS. */
#define MDK_ALLOC_INLINE_LIMIT ((GC_TINY_FREELISTS - 1) * GC_GRANULE_BYTES + 1)

/* A request of `size` bytes in 16-byte granules, rounded up. */
static inline size_t mdk_granules(size_t size) {
  return (size + GC_GRANULE_BYTES - 1) / GC_GRANULE_BYTES;
}

/* The granule count a refill allocates: size 0 takes one granule. */
static inline size_t mdk_refill_granules(size_t size) {
  size_t granules = mdk_granules(size);
  return granules == 0 ? 1 : granules;
}

static __thread void **mdk_alloc_freelists;

/* The chain of per-thread list blocks; slot GC_TINY_FREELISTS of a block holds
 * the next block, as on mdk_atomic_blocks. */
static void **mdk_normal_blocks;

static void **mdk_alloc_freelists_init(void) {
  void **fl = GC_malloc_uncollectable((GC_TINY_FREELISTS + 1) * sizeof(void *));
  if (fl == NULL) return NULL;
  void **old = __atomic_load_n(&mdk_normal_blocks, __ATOMIC_RELAXED);
  do fl[GC_TINY_FREELISTS] = old;
  while (!__atomic_compare_exchange_n(&mdk_normal_blocks, &old, fl, 1, __ATOMIC_RELEASE,
                                      __ATOMIC_RELAXED));
  mdk_alloc_freelists = fl;
  return fl;
}

/* The whole of gc_inline.h's allocation: refill an empty list, or fall back to
 * GC_malloc.  Kept out of line so mdk_alloc's hit path saves no registers. */
static __attribute__((noinline)) void *mdk_alloc_refill(long long n) {
  size_t size = (size_t)n;
  if (__builtin_expect(mdk_gen_check, 0)) mdk_gen_look();
  mdk_gc_stress_tick();
  if (size >= MDK_ALLOC_INLINE_LIMIT) return GC_malloc(size);
  if (!mdk_inline_alloc_ok) return GC_malloc(size);
  size_t granules = mdk_refill_granules(size);
  void **fl = mdk_alloc_freelists;
  void *r;
  if (fl == NULL) {
    fl = mdk_alloc_freelists_init();
    if (fl == NULL) return GC_malloc(size);
  }
  GC_FAST_MALLOC_GRANS(r, granules, fl, 0, GC_I_NORMAL, GC_malloc(size),
                       *(void **)r = 0);
  return r;
}

/* The hit branch of GC_FAST_MALLOC_GRANS for the NORMAL kind: a list entry
 * above GC_TINY_FREELISTS + 1 is an object, not a count or NULL.  It follows
 * the macro step for step except that it omits the macro's
 * GC_end_stubborn_change(slot).  That call records the store into the list
 * block for a collector with manual dirty bits and does nothing otherwise.
 * Generational mode, which has such bits, empties every list when marking
 * starts (mdk_generational_event), so no collection has to find a listed cell
 * through its block; leaving the call out keeps the hit path free of calls.
 * noinline: inlined, this body makes small runtime helpers that box a result
 * (mdk_num_sub) too large for ThinLTO to inline into emitted code, and keeping
 * those helpers inlinable is worth more than a call here. */
static __attribute__((noinline)) void *mdk_rgn_heap_alloc(long long n);

static inline __attribute__((always_inline)) void *mdk_alloc_heap(long long n) {
  size_t size = (size_t)n;
  void **fl = mdk_alloc_freelists;
  if (__builtin_expect(fl != NULL && size < MDK_ALLOC_INLINE_LIMIT, 1)) {
    void **slot = fl + mdk_granules(size);
    void *r = *slot;
    if (__builtin_expect((GC_word)r > GC_TINY_FREELISTS + 1, 1)) {
      void *next = *(void **)r;
      *slot = next;
      *(void **)r = 0;
      GC_PREFETCH_FOR_WRITE(next);
      GC_reachable_here(next);
      return r;
    }
  }
  return mdk_alloc_refill(n);
}

__attribute__((noinline)) void *mdk_alloc(long long n) {
  if (__builtin_expect(mdk_rgn_cur != NULL, 0)) return mdk_rgn_heap_alloc(n);
  return mdk_alloc_heap(n);
}

void *mdk_alloc_private(long long n) { return mdk_alloc_heap(n); }

#else
static void *mdk_alloc_heap(long long n) {
  mdk_gc_stress_tick();
  return GC_malloc((size_t)n);
}
void *mdk_alloc(long long n) { return mdk_alloc_heap(n); }
void *mdk_alloc_private(long long n) { return mdk_alloc_heap(n); }
#endif

/* Allocate `n` bytes of POINTER-FREE memory (raw bytes / string cells / boxed
 * floats).  The block is never scanned for pointers during mark, so the GC does
 * not waste mark time walking string contents (the emitter produces an enormous
 * volume of transient string garbage).  Callers MUST fully initialise the block
 * before any read: the memory is NOT zeroed, and a recycled cell still holds
 * its free-list link in word 0.  The block MUST contain no pointers the
 * collector needs to follow.  String cells qualify: their header is three
 * integer words (tag, byte_len, cp_count) followed by raw UTF-8 bytes, all
 * written by mdk_str_lit; no field is a heap pointer.  The emitted IR declares
 * this with allockind("alloc,uninitialized") and noalias: LLVM assumes the
 * contents are unspecified and that the call has no side effect beyond the
 * allocation.
 *
 * On libgc 8.2, requests below MDK_ALLOC_INLINE_LIMIT come from this thread's
 * own GC_I_PTRFREE free lists, as mdk_alloc's do, under the same size and
 * interior-pointer conditions (mdk_atomic_inline_ok adds: incremental mode off).
 * The hit path is mdk_alloc's without the word-0 clear: the pop makes one store
 * (the slot takes the next link), and the popped cell keeps its link until the
 * caller overwrites it, so a thread stopped after that store still has every
 * list cell reachable.
 *   - retention: a PTRFREE object's link word is not traced, so the heads alone
 *     would keep only each list's first cell.  Each thread's heads live in a
 *     GC_malloc_uncollectable block (the collector scans the whole block, and
 *     its head slots keep each list's first cell alive),
 *     the blocks are chained on mdk_atomic_blocks, and mdk_push_atomic_lists,
 *     installed as the push-other-roots callback with the previous callback
 *     chained first (it pushes the thread stacks), walks every list and pushes
 *     each listed cell's link word with GC_push_all_eager, which is what keeps
 *     cells 2..n alive.  A block is chained BEFORE it is stored in the
 *     thread-local, so no list can be filled while the callback cannot see it.
 *   - lifetime: blocks are never unlinked or freed, so each thread that
 *     allocates keeps one, and its listed cells, for the life of the process.
 *     A thread that allocated and then exited would need its block unlinked at
 *     thread exit; today only the main worker allocates (the process submission
 *     worker calls no allocator, and the original main thread only creates and
 *     joins the worker), so no block outlives its thread.
 *   - libgc other than 8.2: GC_malloc_atomic, no callback. */
#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2

static __thread void **mdk_atomic_freelists;

/* Head of the chain of per-thread list blocks; slot GC_TINY_FREELISTS of a block
 * holds the next block. */
static void **mdk_atomic_blocks;

static void mdk_rgn_push_roots(void);

static void GC_CALLBACK mdk_push_atomic_lists(void) {
  if (mdk_prev_push_other_roots) mdk_prev_push_other_roots();
  for (void **b = __atomic_load_n(&mdk_atomic_blocks, __ATOMIC_ACQUIRE); b != NULL;
       b = (void **)b[GC_TINY_FREELISTS])
    for (int g = 0; g < GC_TINY_FREELISTS; g++)
      for (void *p = b[g]; (GC_word)p > GC_TINY_FREELISTS + 1; p = *(void **)p)
        GC_push_all_eager(p, (char *)p + sizeof(void *));
  mdk_rgn_push_roots();
}

static __attribute__((noinline)) void *mdk_alloc_atomic_refill(long long n) {
  size_t size = (size_t)n;
  if (__builtin_expect(mdk_gen_check, 0)) mdk_gen_look();
  mdk_gc_stress_tick();
  if (size >= MDK_ALLOC_INLINE_LIMIT || !mdk_atomic_inline_ok) return GC_malloc_atomic(size);
  size_t granules = mdk_refill_granules(size);
  void **fl = mdk_atomic_freelists;
  void *r;
  if (fl == NULL) {
    fl = GC_malloc_uncollectable((GC_TINY_FREELISTS + 1) * sizeof(void *));
    if (fl == NULL) return GC_malloc_atomic(size);
    void **old = __atomic_load_n(&mdk_atomic_blocks, __ATOMIC_RELAXED);
    do fl[GC_TINY_FREELISTS] = old;
    while (!__atomic_compare_exchange_n(&mdk_atomic_blocks, &old, fl, 1, __ATOMIC_RELEASE,
                                        __ATOMIC_RELAXED));
    mdk_atomic_freelists = fl;
  }
  GC_FAST_MALLOC_GRANS(r, granules, fl, 0, GC_I_PTRFREE, GC_malloc_atomic(size), (void)0);
  return r;
}

__attribute__((noinline)) void *mdk_alloc_atomic(long long n) {
  size_t size = (size_t)n;
  void **fl = mdk_atomic_freelists;
  if (__builtin_expect(fl != NULL && size < MDK_ALLOC_INLINE_LIMIT, 1)) {
    void **slot = fl + mdk_granules(size);
    void *r = *slot;
    if (__builtin_expect((GC_word)r > GC_TINY_FREELISTS + 1, 1)) {
      void *next = *(void **)r;
      *slot = next;
      GC_PREFETCH_FOR_WRITE(next);
      return r;
    }
  }
  return mdk_alloc_atomic_refill(n);
}

#else
void *mdk_alloc_atomic(long long n) {
  mdk_gc_stress_tick();
  return GC_malloc_atomic((size_t)n);
}
#endif

/* Allocate `n` bytes for a cell whose caller stores every word of it before its
 * next allocation: the constructor, closure, dictionary and array cells emitted
 * code builds (a TRMC cell stores 0 in the hole it fills later).  The contents
 * are unspecified, so the emitted IR declares it allockind("alloc,uninitialized")
 * and LLVM keeps every store, a store of zero included.
 *
 * On libgc 8.2, requests below MDK_ALLOC_INLINE_LIMIT come from this thread's
 * free lists of mdk_fields_kind, a pointer-bearing kind created with clearing
 * off: a fresh block is linked into a list without being zeroed, and a swept
 * cell keeps its old words.  That saves the zeroing of every block, which is
 * most of a refill.  Stale words must never be traced, or they would keep dead
 * cells alive:
 *   - padding: a cell is a whole number of 16-byte granules, so a request of 8
 *     mod 16 bytes leaves the cell's last word to no field.  The allocator
 *     clears the last word of every cell; when a field owns it, the caller's
 *     store follows.
 *   - free lists: a listed cell's words are all stale.  The list heads live in
 *     calloc'd blocks the collector never scans, and mdk_drop_fields_lists, the
 *     collection start callback, empties every block's lists, so their cells
 *     are swept like any other unreachable cell.  (Marking listed cells without
 *     tracing them cost more: the collector rescans marked cells' contents when
 *     its mark stack overflows.)  The callback runs at the start of every full
 *     collection, and with incremental mode off every collection is full.  A
 *     list must not be emptied while a thread is between reading its head and
 *     storing the next link, so only a thread that allocates may start a
 *     collection; today only the main worker allocates (see mdk_alloc_atomic).
 *   - incremental mode, interior pointers: as for mdk_alloc_atomic, every
 *     request then goes to mdk_alloc.
 * The blocks are chained on mdk_fields_blocks and never freed, as
 * mdk_alloc_atomic's are. */
#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2
static __thread void **mdk_fields_freelists;

/* The chain of per-thread list blocks; slot GC_TINY_FREELISTS of a block holds
 * the next block, as on mdk_atomic_blocks. */
static void **mdk_fields_blocks;

static void mdk_drop_lists(void **blocks) {
  for (void **b = blocks; b != NULL; b = (void **)b[GC_TINY_FREELISTS])
    memset(b, 0, GC_TINY_FREELISTS * sizeof(void *));
}

static void GC_CALLBACK mdk_drop_fields_lists(void) {
  if (mdk_prev_start_callback) mdk_prev_start_callback();
  if (mdk_gen_at_bytes != 0) mdk_gen_check = 1;
  if (mdk_gc_generational) {
    mdk_gen_full++;
    mdk_gen_marking_full = 1;
  }
  mdk_drop_lists(__atomic_load_n(&mdk_fields_blocks, __ATOMIC_ACQUIRE));
}

/* MEDAKA_GC_GEN_VERIFY=1: the check of the write barrier.  A partial collection
 * traces the roots and the marked cells of the pages recorded dirty, so a marked
 * cell it did not trace must hold nothing new: a pointer stored into it since
 * the last collection, with no barrier after it, is the one fault the mode has.
 * The check finds exactly that.  When a collection has settled its marks
 * (GC_EVENT_RECLAIM_END) it keeps a sum of the words of every marked
 * pointer-bearing cell.  When the next collection has marked (GC_EVENT_MARK_END,
 * the world stopped) it reads every marked pointer-bearing cell and takes a word
 * for a pointer by the collector's own rule (interior pointers are off: the
 * start of a cell, or a registered displacement into it).  A marked cell that
 * points at an unmarked one is then one of three things:
 *   - its words are the ones summed: a dead cell the last collections left
 *     marked, whose target has since been freed.  Marks are kept between full
 *     collections, a stack word can keep a dead cell marked, and libgc unmarks
 *     the cells of its own free lists after marking, so such cells exist in a
 *     sound run.  Nothing reads them; they are counted and passed over.
 *   - its words differ from the sum: a store since the last collection that the
 *     collector was not told of.  This is the missed barrier.
 *   - it has no sum, or the collection was a full one: the collector marked the
 *     cell in this collection and did not trace it, which is a fault of the
 *     collector and not of a barrier.
 * The last two are reported and the program aborts.  The check never changes a
 * mark, so a run that passes ran the same collections as one without it; it
 * costs a second table of 32 bytes a marked cell. */

/* Nonzero once the bytecode VM has registered its dictionary pointers, which
 * point 16 bytes into their cell (GC_register_displacement, runtime/vm). */
int mdk_gc_displacement_16;

struct mdk_gen_sum {
  const void *cell;
  unsigned long long sum;
};

/* The sums the last collection left: open addressing, a power of two of slots,
 * at most half full.  malloc'd, so the collector neither scans nor moves it. */
static struct mdk_gen_sum *mdk_gen_sums;
static size_t mdk_gen_sum_slots;
static inline size_t mdk_gen_sum_slot(const void *cell) {
  return (size_t)(((unsigned long long)(GC_word)cell * 0x9E3779B97F4A7C15ULL) >> 20) &
         (mdk_gen_sum_slots - 1);
}

static unsigned long long mdk_gen_sum_of(const GC_word *words, size_t n) {
  unsigned long long h = 0x243F6A8885A308D3ULL;
  for (size_t i = 0; i < n; i++) {
    h = (h ^ words[i]) * 0x9E3779B97F4A7C15ULL;
    h ^= h >> 29;
  }
  return h;
}

static void GC_CALLBACK mdk_gen_count_cell(void *obj, size_t bytes, void *data) {
  (void)bytes;
  if (GC_get_kind_and_size(obj, NULL) != GC_I_PTRFREE) ++*(size_t *)data;
}

static void GC_CALLBACK mdk_gen_sum_cell(void *obj, size_t bytes, void *data) {
  (void)data;
  if (GC_get_kind_and_size(obj, NULL) == GC_I_PTRFREE) return;
  size_t at = mdk_gen_sum_slot(obj);
  while (mdk_gen_sums[at].cell != NULL) at = (at + 1) & (mdk_gen_sum_slots - 1);
  mdk_gen_sums[at].cell = obj;
  mdk_gen_sums[at].sum = mdk_gen_sum_of(obj, bytes / sizeof(GC_word));
}

/* Sum the marked cells as this collection leaves them. */
static void mdk_gen_verify_keep(void) {
  size_t cells = 0;
  GC_enumerate_reachable_objects_inner(mdk_gen_count_cell, &cells);
  size_t slots = 1024;
  while (slots < 2 * cells) slots *= 2;
  free(mdk_gen_sums);
  mdk_gen_sums = calloc(slots, sizeof *mdk_gen_sums);
  if (mdk_gen_sums == NULL) {
    fprintf(stderr, "medaka: gc check: no memory for the sums of %zu cells\n", cells);
    abort();
  }
  mdk_gen_sum_slots = slots;
  GC_enumerate_reachable_objects_inner(mdk_gen_sum_cell, NULL);
}

/* 0: `obj` has no sum; 1: its words are the ones summed; 2: they differ. */
static int mdk_gen_sum_state(const void *obj, size_t bytes) {
  if (mdk_gen_sums == NULL) return 0;
  for (size_t at = mdk_gen_sum_slot(obj); mdk_gen_sums[at].cell != NULL;
       at = (at + 1) & (mdk_gen_sum_slots - 1))
    if (mdk_gen_sums[at].cell == obj)
      return mdk_gen_sums[at].sum == mdk_gen_sum_of(obj, bytes / sizeof(GC_word)) ? 1 : 2;
  return 0;
}

struct mdk_gen_verify_run {
  unsigned long long cells, breaks, stale;
};

static void GC_CALLBACK mdk_gen_verify_cell(void *obj, size_t bytes, void *data) {
  struct mdk_gen_verify_run *run = data;
  int kind = GC_get_kind_and_size(obj, NULL);
  if (kind == GC_I_PTRFREE) return;
  run->cells++;
  const GC_word *words = obj;
  int state = -1;
  for (size_t i = 0; i < bytes / sizeof(GC_word); i++) {
    GC_word w = words[i];
    if ((w & (GC_GRANULE_BYTES - 1)) != 0 || !GC_is_heap_ptr((void *)w)) continue;
    void *base = GC_base((void *)w);
    if (base == NULL) continue;
    size_t at = (size_t)((char *)w - (char *)base);
    if (at != 0 && !(at == 16 && mdk_gc_displacement_16)) continue;
    mdk_verify_pointers++;
    if (GC_is_marked(base)) continue;
    if (state < 0) state = mdk_gen_marking_full ? 0 : mdk_gen_sum_state(obj, bytes);
    if (state == 1) {
      run->stale++;
      continue;
    }
    if (run->breaks++ < 16) {
      size_t target_bytes = 0;
      int target_kind = GC_get_kind_and_size(base, &target_bytes);
      fprintf(stderr,
              "medaka: gc check: marked cell %p (kind %d, %zu bytes, first word %#llx) "
              "holds at word %zu the unmarked cell %p (kind %d, %zu bytes, first word %#llx): "
              "%s\n",
              obj, kind, bytes, (unsigned long long)words[0], i, base, target_kind,
              target_bytes, (unsigned long long)*(const GC_word *)base,
              state == 2 ? "stored into since the last collection, with no barrier"
                         : mdk_gen_marking_full ? "left untraced by a full collection"
                                                : "marked by this collection and left untraced");
    }
  }
}

static void mdk_gen_verify_marks(void) {
  struct mdk_gen_verify_run run = {0, 0, 0};
  GC_enumerate_reachable_objects_inner(mdk_gen_verify_cell, &run);
  mdk_verify_runs++;
  mdk_verify_cells += run.cells;
  mdk_verify_stale += run.stale;
  if (run.breaks == 0) return;
  fprintf(stderr,
          "medaka: gc check: collection %lu (%s) left %llu pointer(s) from a marked cell to an "
          "unmarked one (%llu cells read, %llu pointers of dead cells passed over)\n",
          (unsigned long)GC_get_gc_no(), mdk_gen_marking_full ? "full" : "partial", run.breaks,
          run.cells, run.stale);
  abort();
}

/* Generational mode: a listed cell that a collection marked would later be
 * handed out already marked, and a partial collection would never trace it.
 * Every list of every kind is emptied when marking starts, with the world
 * stopped, so its cells are swept; the start callback above runs only for full
 * collections. */
static void GC_CALLBACK mdk_generational_event(GC_EventType event) {
  if (mdk_prev_collection_event) mdk_prev_collection_event(event);
  if (event == GC_EVENT_MARK_END) {
    if (mdk_gen_verify) mdk_gen_verify_marks();
    mdk_gen_marking_full = 0;
  }
  if (event == GC_EVENT_RECLAIM_END && mdk_gen_verify) mdk_gen_verify_keep();
  if (event != GC_EVENT_MARK_START) return;
  mdk_gc_epoch++;
  mdk_gen_collections++;
  mdk_drop_lists(__atomic_load_n(&mdk_normal_blocks, __ATOMIC_ACQUIRE));
  mdk_drop_lists(__atomic_load_n(&mdk_atomic_blocks, __ATOMIC_ACQUIRE));
  mdk_drop_lists(__atomic_load_n(&mdk_fields_blocks, __ATOMIC_ACQUIRE));
}

static __attribute__((noinline)) void *mdk_alloc_fields_refill(long long n) {
  size_t size = (size_t)n;
  if (__builtin_expect(mdk_gen_check, 0)) mdk_gen_look();
  if (size >= MDK_ALLOC_INLINE_LIMIT || !mdk_fields_inline_ok) return mdk_alloc(n);
  mdk_gc_stress_tick();
  size_t granules = mdk_refill_granules(size);
  void **fl = mdk_fields_freelists;
  void *r;
  if (fl == NULL) {
    fl = calloc(GC_TINY_FREELISTS + 1, sizeof(void *));
    if (fl == NULL) return mdk_alloc(n);
    void **old = __atomic_load_n(&mdk_fields_blocks, __ATOMIC_RELAXED);
    do fl[GC_TINY_FREELISTS] = old;
    while (!__atomic_compare_exchange_n(&mdk_fields_blocks, &old, fl, 1, __ATOMIC_RELEASE,
                                        __ATOMIC_RELAXED));
    mdk_fields_freelists = fl;
  }
  GC_FAST_MALLOC_GRANS(r, granules, fl, 0, mdk_fields_kind, GC_malloc(size),
                       ((void **)r)[2 * granules - 1] = 0);
  return r;
}

static __attribute__((noinline)) void *mdk_rgn_overflow(long long n);

__attribute__((noinline)) void *mdk_alloc_fields(long long n) {
  size_t size = (size_t)n;
  void **fl = mdk_fields_freelists;
  if (__builtin_expect(fl != NULL && size < MDK_ALLOC_INLINE_LIMIT, 1)) {
    size_t granules = mdk_granules(size);
    void **slot = fl + granules;
    void *r = *slot;
    if (__builtin_expect((GC_word)r > GC_TINY_FREELISTS + 1, 1)) {
      void *next = *(void **)r;
      *slot = next;
      ((void **)r)[2 * granules - 1] = 0;
      GC_PREFETCH_FOR_WRITE(next);
      return r;
    }
  }
  /* A thread with a region open has no table (mdk_rgn_fields_aside), so the hit
   * above, which a thread with none takes, has no test of a region in it. */
  struct mdk_rgn *g = mdk_rgn_cur;
  if (g != NULL) {
    size_t sz = size < 8 ? 8 : (size + 7) & ~(size_t)7;
    char *p = g->bump, *np = p + 8 + sz;
    if (__builtin_expect(size >= MDK_RGN_BIG || np > g->limit, 0)) return mdk_rgn_overflow(n);
    g->bump = np;
    *(unsigned long long *)p = MDK_RGN_HDR(sz);
    return p + 8;
  }
  return mdk_alloc_fields_refill(n);
}

/* This thread's table, kept here while the thread has a region open. */
static __thread void **mdk_fields_aside;

/* Called as this thread's first region opens. */
static inline void mdk_rgn_fields_aside(void) {
  mdk_fields_aside = mdk_fields_freelists;
  mdk_fields_freelists = NULL;
}

/* Called as this thread's last region closes, before the exit copies a cell. */
static inline void mdk_rgn_fields_back(void) {
  mdk_fields_freelists = mdk_fields_aside;
  mdk_fields_aside = NULL;
}

#else
void *mdk_alloc_fields(long long n) { return mdk_alloc(n); }
static inline void mdk_rgn_fields_aside(void) {}
static inline void mdk_rgn_fields_back(void) {}
#endif

/* ---- regions: the allocator's other half -----------------------------------------
 * The contract stands above mdk_gc_wb_gen. */
#include <sys/mman.h>

static struct mdk_rgn mdk_rgns[MDK_RGN_MAX_DEPTH + 1];
/* Open regions on the owning thread; the innermost is mdk_rgns[mdk_rgn_depth]. */
static int mdk_rgn_depth;
/* The `regionEnter` calls of this thread not yet left, innermost last, counted
 * whether or not the mode is on: a set bit is one that opened a region.  A
 * call past the last bit that opened one is found by mdk_rgn_nest_at. */
#define MDK_RGN_NEST_MAX 4096
static __thread unsigned long long mdk_rgn_opened[MDK_RGN_NEST_MAX / 64];
static __thread int mdk_rgn_nest;
/* The place, among the owning thread's `regionEnter` calls, of the one that
 * opened each open region. */
static int mdk_rgn_nest_at[MDK_RGN_MAX_DEPTH + 1];
/* A site is what `regionEnter` is given: an Int (support/region.mdk), or a
 * String, the name the compiler's region-sites pass gives the function it wraps
 * (compiler/ir/core_region_sites.mdk).  Two strings of one text are one site. */
struct mdk_rgn_site_row {
  char *name; /* NULL for a numbered site */
  size_t name_len;
  long long number;
  /* MEDAKA_REGIONS_SITES lists it, or is not set. */
  int on;
  /* Its calls not yet left, under the census, and its regions not yet closed,
   * with regions on: an inner one is not counted again. */
  int active;
  /* The most of its calls the census saw open at one time: over 1 for a site
   * entered again inside a call of itself. */
  int deepest;
  /* A `regionEnter` named it. */
  int entered;
  unsigned long long regions, arena_bytes, max_arena, copied_bytes, close_ns;
  /* What the calls of its regions that are inside no other of its own put in
   * arenas, the regions inside them counted with their own: its arena bytes
   * were it the only site open. */
  unsigned long long alone_bytes;
  /* Its calls that opened no region though the site is `on`: 16 regions were
   * open, or MEDAKA_REGIONS_EVERY or the check passed the call over. */
  unsigned long long skipped;
  unsigned long long calls, census_bytes, census_max, census_top;
};
static struct mdk_rgn_site_row *mdk_rgn_rows;
static int mdk_rgn_rows_n, mdk_rgn_rows_cap;
/* Open addressing over a row's key: its place in mdk_rgn_rows plus one, 0 for none. */
static int *mdk_rgn_index;
static int mdk_rgn_index_cap;
/* The row of a site word seen before.  No site word is 0. */
#define MDK_RGN_SITE_CACHE 2048
static struct {
  long long word;
  int row;
} mdk_rgn_site_cache[MDK_RGN_SITE_CACHE];
/* The row each open region was entered from. */
static int mdk_rgn_site[MDK_RGN_MAX_DEPTH + 1];
/* MEDAKA_REGIONS_SITES is set: a site it does not list opens no region. */
static int mdk_rgn_sites_listed;
/* MEDAKA_REGIONS_EVERY, and the calls counted towards it. */
static unsigned long long mdk_rgn_every = 1, mdk_rgn_every_n;
/* The census: the row, plus one, and the collector's byte count at each of
 * the owning thread's calls not yet left, and 0 for a call that is not
 * counted.  The two grow with the calls: a census that stopped counting at
 * some depth would say a function called below it was never entered again. */
static int *mdk_rgn_census_row;
static unsigned long long *mdk_rgn_census_at;
static int mdk_rgn_census_cap;
/* One past the innermost counted call. */
static int mdk_rgn_census_nest;
/* The most bytes the collector's heap held mapped as a collection started. */
static unsigned long long mdk_rgn_heap_most;
static GC_on_collection_event_proc mdk_rgn_prev_event;
/* The listed sites with a call of the census not yet left. */
static int mdk_rgn_census_open;
static char *mdk_rgn_area;
static size_t mdk_rgn_page;
/* Under MEDAKA_REGIONS_VERIFY=1: where the next region of each depth starts. */
static char *mdk_rgn_next[MDK_RGN_MAX_DEPTH + 1];
/* 0 unread, 1 on, 2 off. */
static int mdk_rgn_state;
static int mdk_rgn_break;
static pthread_t mdk_rgn_owner;
static int mdk_rgn_owned;
/* Counts the regions opened and closed: what mdk_rgn_seen was listed under. */
static unsigned long long mdk_rgn_epoch;

static struct {
  unsigned long long regions, skipped, arena_bytes, max_arena, copied_cells, copied_bytes,
      copied_to_heap, rem_cells, noted_cells, heap_cells, heap_bytes, fixed_words, wb_note,
      wb_store, close_ns;
  /* What the exits' copies added to the counts `allocBytes` reads
   * (mdk_rgn_fwd). */
  unsigned long long copies_counted;
} mdk_rgn_stat;

/* Under the check the barrier stays on with no region open, so that a store of
 * a closed region's cell is seen (mdk_rgn_check_closed). */
static void mdk_wb_sync(void) {
  mdk_wb_active = mdk_gc_generational || mdk_rgn_depth != 0 || mdk_rgn_verify;
}

static void mdk_flush_run_stdout_on_abort(void);

static noreturn __attribute__((noinline)) void mdk_rgn_die(const char *what) {
  /* abort() leaves what stdio has buffered unwritten. */
  mdk_flush_run_stdout_on_abort();
  mdk_stdout_sync();
  fprintf(stderr, "medaka: region: %s\n", what);
  abort();
}

/* The nesting depth whose stretch holds `p`, or 0 outside the reservation. */
static inline int mdk_rgn_depth_of(const void *p) {
  unsigned long long off =
      (unsigned long long)(uintptr_t)p - (unsigned long long)(uintptr_t)mdk_rgn_area;
  if (mdk_rgn_area == NULL || off >= MDK_RGN_AREA_BYTES) return 0;
  return (int)(off >> MDK_RGN_STACK_SHIFT) + 1;
}

static void mdk_rgn_check_closed(long long value) {
  if (mdk_rgn_depth_of((const void *)(uintptr_t)value) != 0)
    mdk_rgn_die("a region's cell is stored after its region closed, or by another thread");
}

/* A small cache of what was listed since the last region opened or closed. */
static struct {
  const void *cell;
  unsigned long long key;
} mdk_rgn_seen[1024];

static int mdk_rgn_seen_before(const void *cell, int list) {
  unsigned long long key = (mdk_rgn_epoch << 8) | (unsigned)list;
  size_t slot = (((uintptr_t)cell >> 4) ^ (unsigned)list) & 1023;
  if (mdk_rgn_seen[slot].cell == cell && mdk_rgn_seen[slot].key == key) return 1;
  mdk_rgn_seen[slot].cell = cell;
  mdk_rgn_seen[slot].key = key;
  return 0;
}

static void mdk_rgn_push(void ***list, size_t *n, size_t *cap, void *cell) {
  if (*n == *cap) {
    size_t grown_cap = *cap ? *cap * 2 : 256;
    void **grown = realloc(*list, grown_cap * sizeof *grown);
    if (grown == NULL) mdk_rgn_die("out of memory");
    *list = grown;
    *cap = grown_cap;
  }
  (*list)[(*n)++] = cell;
}

/* A (cell, bytes) pair onto a list of pairs. */
static void mdk_rgn_push_pair(unsigned long long **list, size_t *n, size_t *cap, const void *cell,
                              size_t bytes) {
  if (*n + 2 > *cap) {
    size_t grown_cap = *cap ? *cap * 2 : 512;
    unsigned long long *grown = realloc(*list, grown_cap * sizeof *grown);
    if (grown == NULL) mdk_rgn_die("out of memory");
    *list = grown;
    *cap = grown_cap;
  }
  (*list)[(*n)++] = (unsigned long long)(uintptr_t)cell;
  (*list)[(*n)++] = (unsigned long long)bytes;
}

/* A store of `value` into the cell at `base`: when the value is a region's and
 * the cell is older than that region, the cell is listed there. */
static void mdk_rgn_store(void *base, long long value) {
  int dv = mdk_rgn_depth_of((const void *)(uintptr_t)value);
  if (dv == 0) return;
  /* Under the check a closed region's addresses are not used again, so a value
   * of a depth with no region open, or below the open region of its depth, is
   * a cell an exit missed. */
  if (__builtin_expect(mdk_rgn_verify, 0) &&
      (dv > mdk_rgn_depth || (const char *)(uintptr_t)value < mdk_rgns[dv].mark))
    mdk_rgn_die("a region's cell is stored after its region closed");
  if (dv > mdk_rgn_depth) return;
  if (mdk_rgn_depth_of(base) >= dv) return;
  mdk_rgn_stat.wb_store++;
  if (mdk_rgn_seen_before(base, dv)) return;
  struct mdk_rgn *g = &mdk_rgns[dv];
  mdk_rgn_push(&g->rem, &g->rem_n, &g->rem_cap, base);
}

/* A store of words this file did not see into `cell`: listed in the innermost
 * region when the cell is older than it. */
static void mdk_rgn_note(void *cell) {
  int d = mdk_rgn_depth;
  if (d == 0 || mdk_rgn_depth_of(cell) >= d) return;
  mdk_rgn_stat.wb_note++;
  if (mdk_rgn_seen_before(cell, 64 + d)) return;
  struct mdk_rgn *g = &mdk_rgns[d];
  mdk_rgn_push(&g->note, &g->note_n, &g->note_cap, cell);
}

static __attribute__((noinline)) void *mdk_rgn_heap_alloc(long long n) {
  void *r = mdk_alloc_heap(n);
  struct mdk_rgn *g = mdk_rgn_cur;
  mdk_rgn_push_pair(&g->heap, &g->heap_n, &g->heap_cap, r, (size_t)n);
  return r;
}

/* The arena has no room for a cell of `n` bytes, or the cell is too large to be
 * one of its cells.  It comes from the collected heap instead, listed as a
 * cell the C runtime built is, so the exit fixes what it holds; a request the
 * heap cannot meet fails there as it does with no region open.  Under the check
 * a nesting depth can also use its stretch up with small cells, since addresses
 * are not used again: that ends the program, because the cells that followed
 * would not be checked. */
static __attribute__((noinline)) void *mdk_rgn_overflow(long long n) {
  if (mdk_rgn_verify && (unsigned long long)n < MDK_RGN_BIG)
    mdk_rgn_die("MEDAKA_REGIONS_VERIFY=1: a nesting depth has used its addresses up");
  return mdk_rgn_heap_alloc(n);
}

/* The copies whose values are still to be forwarded: (cell, bytes) pairs. */
static unsigned long long *mdk_rgn_work;
static size_t mdk_rgn_work_n, mdk_rgn_work_cap;

/* What the collector's count of bytes rises by for the heap cell of `n` bytes
 * at `cell`.  A small cell is counted as its granules, when its list is filled
 * and not when it is handed out, so the rise is not read off the count. */
static inline size_t mdk_rgn_heap_counted(const void *cell, size_t n) {
#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2
  if (n < MDK_ALLOC_INLINE_LIMIT && mdk_inline_alloc_ok)
    return mdk_refill_granules(n) * GC_GRANULE_BYTES;
#endif
  return GC_size(cell);
}

/* The value to hold in place of `w` once region `g` is gone: `w` itself unless it
 * is one of g's cells, which is copied to the allocator in force (once). */
static inline long long mdk_rgn_fwd(struct mdk_rgn *g, long long w) {
  if ((w & 7) != 0) return w;
  uintptr_t p = (uintptr_t)w;
  if (p < (uintptr_t)g->mark || p >= (uintptr_t)g->bump) return w;
  unsigned long long *cell = (unsigned long long *)p;
  unsigned long long h = p == (uintptr_t)g->mark ? 0 : cell[-1];
  if ((h & 0xFFFFull) == MDK_RGN_MOVED) return (long long)cell[0];
  if ((h & 0xFFFFull) != MDK_RGN_LIVE)
    mdk_rgn_die("a value points into a region at no cell of it");
  size_t n = (size_t)(h >> 16);
  const struct mdk_rgn *to = mdk_rgn_cur;
  const char *bump0 = to != NULL ? to->bump : NULL;
  void *copy = mdk_alloc_fields((long long)n);
  memcpy(copy, cell, n);
  cell[-1] = MDK_RGN_MOVED;
  cell[0] = (unsigned long long)(uintptr_t)copy;
  mdk_rgn_push_pair(&mdk_rgn_work, &mdk_rgn_work_n, &mdk_rgn_work_cap, copy, n);
  mdk_rgn_stat.copied_cells++;
  mdk_rgn_stat.copied_bytes += n;
  /* The copy is a cell of the parent's arena, header and all, or a heap cell:
   * no region stays open, or the parent's arena had no room. */
  mdk_rgn_stat.copies_counted += to != NULL && to->bump != bump0
                                     ? (unsigned long long)(to->bump - bump0)
                                     : mdk_rgn_heap_counted(copy, n);
  return (long long)(uintptr_t)copy;
}

/* Forward the values of a value cell of `n` bytes: every word but its header.
 * Nonzero when one changed. */
static inline int mdk_rgn_fwd_cell(struct mdk_rgn *g, long long *cell, size_t n) {
  int touched = 0;
  for (size_t i = 1; i < n / 8; i++) {
    long long v = cell[i], f = mdk_rgn_fwd(g, v);
    if (f != v) {
      cell[i] = f;
      touched = 1;
      mdk_rgn_stat.fixed_words++;
    }
  }
  return touched;
}

/* A listed cell at the close of region `g` of depth `d`.  `always` lists it on
 * in the parent whether or not a word changed (a cell whose stores were not
 * seen may hold the parent's cells too). */
static void mdk_rgn_fix(struct mdk_rgn *g, int d, struct mdk_rgn *parent, void *c, int always) {
  int dc = mdk_rgn_depth_of(c);
  size_t n;
  if (dc >= d) return;
  if (dc > 0) {
    const struct mdk_rgn *o = &mdk_rgns[dc];
    if ((char *)c < o->mark + 8 || (char *)c >= o->bump ||
        (((unsigned long long *)c)[-1] & 0xFFFFull) != MDK_RGN_LIVE)
      mdk_rgn_die("a store into no cell of an open region");
    n = (size_t)(((unsigned long long *)c)[-1] >> 16);
  } else {
    void *base = GC_base(c);
    if (base == NULL) {
      /* A cell of the binary's own data. */
      n = (size_t)mdk_static_cell_bytes(c);
      if (n == 0) mdk_rgn_die("a store into a cell that is no value cell");
    } else {
      if (GC_get_kind_and_size(base, &n) == GC_I_PTRFREE) return;
      c = base;
    }
  }
  int touched = mdk_rgn_fwd_cell(g, c, n);
  if (touched && dc == 0 && mdk_gc_generational) mdk_gc_wb_gen(c);
  if (parent != NULL && dc < d - 1 && (touched || always)) {
    if (always) mdk_rgn_push(&parent->note, &parent->note_n, &parent->note_cap, c);
    else mdk_rgn_push(&parent->rem, &parent->rem_n, &parent->rem_cap, c);
  }
}

static int mdk_rgn_by_address(const void *a, const void *b) {
  uintptr_t x = (uintptr_t) * (void *const *)a, y = (uintptr_t) * (void *const *)b;
  return x < y ? -1 : x > y;
}

/* Fix every cell of a list once. */
static void mdk_rgn_fix_list(struct mdk_rgn *g, int d, struct mdk_rgn *parent, void **list,
                             size_t n, int always) {
  if (n > 1) qsort(list, n, sizeof *list, mdk_rgn_by_address);
  for (size_t i = 0; i < n; i++)
    if (i == 0 || list[i] != list[i - 1]) mdk_rgn_fix(g, d, parent, list[i], always);
}

static unsigned long long mdk_rgn_now(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (unsigned long long)ts.tv_sec * 1000000000ull + (unsigned long long)ts.tv_nsec;
}

static void mdk_rgn_fwd_statics(struct mdk_rgn *g);

/* Close the innermost region, forwarding `*result`. */
static void mdk_rgn_close(long long *result) {
  unsigned long long t0 = mdk_rgn_now();
  int d = mdk_rgn_depth;
  struct mdk_rgn *g = &mdk_rgns[d];
  struct mdk_rgn *parent = d > 1 ? &mdk_rgns[d - 1] : NULL;
  /* From here an allocation is the parent's: the copies go there.  The arena
   * stays a root until mdk_rgn_depth falls, below. */
  mdk_rgn_cur = parent;
  if (parent == NULL) mdk_rgn_fields_back();
  mdk_rgn_epoch++;
  size_t used = (size_t)(g->bump - g->mark);
  char *parent_bump = parent != NULL ? parent->bump : NULL;
  int site = mdk_rgn_site[d];
  unsigned long long copied0 = mdk_rgn_stat.copied_bytes;
  if (mdk_rgn_break != 2) *result = mdk_rgn_fwd(g, *result);
  mdk_rgn_fwd_statics(g);
  mdk_rgn_stat.rem_cells += g->rem_n;
  if (mdk_rgn_break != 1) mdk_rgn_fix_list(g, d, parent, g->rem, g->rem_n, 0);
  mdk_rgn_stat.noted_cells += g->note_n;
  mdk_rgn_fix_list(g, d, parent, g->note, g->note_n, 1);
  mdk_rgn_stat.heap_cells += g->heap_n / 2;
  for (size_t i = 0; i < g->heap_n; i += 2) {
    long long *cell = (long long *)(uintptr_t)g->heap[i];
    size_t n = (size_t)g->heap[i + 1];
    mdk_rgn_stat.heap_bytes += n;
    if (mdk_rgn_break != 3 && mdk_rgn_fwd_cell(g, cell, n) && mdk_gc_generational)
      mdk_gc_wb_gen(cell);
    /* It may hold the parent's cells too, the copies among them. */
    if (parent != NULL)
      mdk_rgn_push_pair(&parent->heap, &parent->heap_n, &parent->heap_cap, cell, n);
  }
  while (mdk_rgn_work_n != 0) {
    size_t n = (size_t)mdk_rgn_work[--mdk_rgn_work_n];
    long long *copy = (long long *)(uintptr_t)mdk_rgn_work[--mdk_rgn_work_n];
    mdk_rgn_fwd_cell(g, copy, n);
    /* A copy is a heap cell when no region stays open, and when the parent's
     * arena had no room for it. */
    if (mdk_gc_generational && (parent == NULL || mdk_rgn_depth_of(copy) == 0))
      mdk_gc_wb_gen(copy);
  }
  mdk_rgn_depth = d - 1;
  if (used != 0) {
    char *end = (char *)(((uintptr_t)g->bump + mdk_rgn_page - 1) & ~(uintptr_t)(mdk_rgn_page - 1));
    if (mdk_rgn_verify) {
      madvise(g->mark, (size_t)(end - g->mark), MADV_DONTNEED);
      mprotect(g->mark, (size_t)(end - g->mark), PROT_NONE);
      mdk_rgn_next[d] = end;
    } else if (used > ((size_t)64 << 20)) {
      /* Give a large arena's pages back, all but a start the next region of
       * this depth is likely to fill. */
      char *keep = g->mark + ((size_t)16 << 20);
      madvise(keep, (size_t)(end - keep), MADV_DONTNEED);
    }
  }
  g->rem_n = g->note_n = g->heap_n = 0;
  unsigned long long alone = (unsigned long long)used - g->in_bytes + g->sub_bytes;
  g->in_bytes = g->sub_bytes = 0;
  if (parent != NULL) {
    parent->in_bytes += (unsigned long long)(parent->bump - parent_bump);
    parent->sub_bytes += alone;
  }
  mdk_wb_sync();
  unsigned long long copied = mdk_rgn_stat.copied_bytes - copied0, ns = mdk_rgn_now() - t0;
  mdk_rgn_stat.arena_bytes += used;
  if (used > mdk_rgn_stat.max_arena) mdk_rgn_stat.max_arena = used;
  if (parent == NULL) mdk_rgn_stat.copied_to_heap += copied;
  mdk_rgn_stat.close_ns += ns;
  struct mdk_rgn_site_row *row = &mdk_rgn_rows[site];
  row->regions++;
  row->arena_bytes += used;
  if (used > row->max_arena) row->max_arena = used;
  row->copied_bytes += copied;
  if (--row->active == 0) row->alone_bytes += alone;
  row->close_ns += ns;
}

static unsigned long long mdk_rgn_key_hash(const char *name, size_t len, long long number) {
  unsigned long long h = 0xcbf29ce484222325ull;
  if (name == NULL) return ((unsigned long long)number + 1) * 0x9e3779b97f4a7c15ull;
  for (size_t i = 0; i < len; i++) h = (h ^ (unsigned char)name[i]) * 0x100000001b3ull;
  return h;
}

static void mdk_rgn_index_put(int row) {
  struct mdk_rgn_site_row *r = &mdk_rgn_rows[row];
  size_t mask = (size_t)mdk_rgn_index_cap - 1;
  size_t at = (size_t)(mdk_rgn_key_hash(r->name, r->name_len, r->number) >> 20) & mask;
  while (mdk_rgn_index[at] != 0) at = (at + 1) & mask;
  mdk_rgn_index[at] = row + 1;
}

/* The row of the site named `name`, or numbered `number` when `name` is NULL;
 * made on its first use.  The tables are the C heap's: a row holds no cell. */
static int mdk_rgn_row_of(const char *name, size_t len, long long number) {
  if (mdk_rgn_index_cap != 0) {
    size_t mask = (size_t)mdk_rgn_index_cap - 1;
    size_t at = (size_t)(mdk_rgn_key_hash(name, len, number) >> 20) & mask;
    for (; mdk_rgn_index[at] != 0; at = (at + 1) & mask) {
      struct mdk_rgn_site_row *r = &mdk_rgn_rows[mdk_rgn_index[at] - 1];
      if (name == NULL ? r->name == NULL && r->number == number
                       : r->name != NULL && r->name_len == len && memcmp(r->name, name, len) == 0)
        return mdk_rgn_index[at] - 1;
    }
  }
  if (mdk_rgn_rows_n == mdk_rgn_rows_cap) {
    int cap = mdk_rgn_rows_cap == 0 ? 64 : mdk_rgn_rows_cap * 2;
    struct mdk_rgn_site_row *rows = realloc(mdk_rgn_rows, (size_t)cap * sizeof(*rows));
    if (rows == NULL) mdk_rgn_die("no memory for the table of sites");
    mdk_rgn_rows = rows;
    mdk_rgn_rows_cap = cap;
  }
  if ((mdk_rgn_rows_n + 1) * 2 > mdk_rgn_index_cap) {
    int cap = mdk_rgn_index_cap == 0 ? 256 : mdk_rgn_index_cap * 2;
    int *index = calloc((size_t)cap, sizeof(*index));
    if (index == NULL) mdk_rgn_die("no memory for the table of sites");
    free(mdk_rgn_index);
    mdk_rgn_index = index;
    mdk_rgn_index_cap = cap;
    for (int i = 0; i < mdk_rgn_rows_n; i++) mdk_rgn_index_put(i);
  }
  struct mdk_rgn_site_row *r = &mdk_rgn_rows[mdk_rgn_rows_n];
  memset(r, 0, sizeof(*r));
  if (name != NULL) {
    r->name = malloc(len + 1);
    if (r->name == NULL) mdk_rgn_die("no memory for the table of sites");
    memcpy(r->name, name, len);
    r->name[len] = 0;
    r->name_len = len;
  }
  r->number = number;
  r->on = !mdk_rgn_sites_listed;
  mdk_rgn_index_put(mdk_rgn_rows_n);
  return mdk_rgn_rows_n++;
}

/* The row of the site `regionEnter` was given as `word`. */
static inline int mdk_rgn_site_of(long long word) {
  size_t slot = (size_t)(((unsigned long long)word * 0x9e3779b97f4a7c15ull) >> 40) %
                MDK_RGN_SITE_CACHE;
  int is_name = MDK_IS_CELL_WORD(word) && word != 0 && ((const long long *)word)[0] == MDK_STR_TAG;
  const char *name = is_name ? (const char *)word + 24 : NULL;
  size_t len = is_name ? (size_t)((const long long *)word)[1] : 0;
  if (mdk_rgn_site_cache[slot].word == word) {
    int row = mdk_rgn_site_cache[slot].row;
    const struct mdk_rgn_site_row *r = &mdk_rgn_rows[row];
    /* A string's address can come to hold another text. */
    if (!is_name || (r->name_len == len && memcmp(r->name, name, len) == 0)) return row;
  }
  int row = mdk_rgn_row_of(name, len, is_name ? 0 : word >> 1);
  mdk_rgn_rows[row].entered = 1;
  mdk_rgn_site_cache[slot].word = word;
  mdk_rgn_site_cache[slot].row = row;
  return row;
}

static void mdk_rgn_report_total(FILE *out);

/* MEDAKA_REGIONS_STATS_FILE; -1 for none. */
static int mdk_rgn_stats_fd = -1;

static int mdk_rgn_env_is_1(const char *name) {
  const char *v = getenv(name);
  return v != NULL && v[0] == '1' && v[1] == 0;
}

/* MEDAKA_REGIONS_PROCESS names a process, and this is another: one the named
 * process started, which has its environment.  A value that is no number
 * names none. */
static int mdk_rgn_for_this_process(void) {
  const char *only = getenv("MEDAKA_REGIONS_PROCESS");
  return only == NULL || only[0] == 0 || atoll(only) == (long long)getpid();
}

/* Opens MEDAKA_REGIONS_STATS_FILE, once, when one of the two modes is asked
 * for.  mdk_program_confine calls it before the kernel holds the program to
 * its effect row, after which it could open nothing; a program that does not
 * hold itself comes here at its first `regionEnter`.  main() does not call
 * it, so a program with no region in it and no profile links none of this
 * (test/diff_compiler_emitted_code_floor.sh counts that program's bytes). */
static void mdk_rgn_stats_open(void) {
  static int tried;
  if (tried) return;
  tried = 1;
  if (!mdk_rgn_for_this_process()) return;
  const char *path = getenv("MEDAKA_REGIONS_STATS_FILE");
  if (path == NULL || path[0] == 0) return;
  if (!mdk_rgn_env_is_1("MEDAKA_REGIONS") && !mdk_rgn_env_is_1("MEDAKA_REGIONS_CENSUS")) return;
  mdk_rgn_stats_fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
  if (mdk_rgn_stats_fd < 0)
    fprintf(stderr, "medaka: MEDAKA_REGIONS_STATS_FILE: cannot open %s: %s\n", path,
            strerror(errno));
}

/* What `allocBytes` reports: the collector's count and the bytes the arenas
 * have handed out, less what each copy an exit made added to either
 * (mdk_rgn_fwd), so a cell is counted where it was built and not again where
 * it was copied to.  An arena counts a cell as its bytes and a header of 8; the
 * collector counts the size it rounds the cell to.  The two agree for a cell
 * of 24 bytes; an arena counts more for one of 16, and less for one of some
 * hundreds of bytes, which the collector rounds up by as much as a third.  So
 * the figure with regions open follows the plain one without equalling it.
 * It never falls.  The open arenas are read by the thread that owns them
 * alone. */
static double mdk_rgn_alloc_bytes(void) {
  static double most;
  unsigned long long arenas = mdk_rgn_stat.arena_bytes;
  if (mdk_rgn_owned && pthread_equal(pthread_self(), mdk_rgn_owner))
    for (int d = 1; d <= mdk_rgn_depth; d++)
      arenas += (unsigned long long)(mdk_rgns[d].bump - mdk_rgns[d].mark);
  double bytes =
      (double)GC_get_total_bytes() + (double)arenas - (double)mdk_rgn_stat.copies_counted;
  if (bytes > most) most = bytes;
  return most;
}

/* Numbered sites by number, then named ones by name. */
static int mdk_rgn_row_order(const void *a, const void *b) {
  const struct mdk_rgn_site_row *x = a, *y = b;
  if (x->name == NULL || y->name == NULL) {
    if (x->name != NULL) return 1;
    if (y->name != NULL) return -1;
    return x->number < y->number ? -1 : x->number > y->number;
  }
  return strcmp(x->name, y->name);
}

static void mdk_rgn_row_label(const struct mdk_rgn_site_row *r, char *out, size_t cap) {
  if (r->name != NULL) snprintf(out, cap, "%s", r->name);
  else snprintf(out, cap, "%lld", r->number);
}

/* The bytes of the collector's heap that are mapped.  Read without the
 * collector's lock, which a collection's callback is called under. */
static unsigned long long mdk_rgn_heap_mapped(void) {
  struct GC_prof_stats_s s;
  memset(&s, 0, sizeof(s));
  GC_get_prof_stats_unsafe(&s, sizeof(s));
  return (unsigned long long)s.heapsize_full - (unsigned long long)s.unmapped_bytes;
}

/* The collector gives pages back as a collection ends, so what the heap holds
 * when a program ends is not what it grew to: it is read as each collection
 * starts, which is where it is largest. */
static void GC_CALLBACK mdk_rgn_census_event(GC_EventType event) {
  if (mdk_rgn_prev_event) mdk_rgn_prev_event(event);
  if (event != GC_EVENT_MARK_START) return;
  unsigned long long now = mdk_rgn_heap_mapped();
  if (now > mdk_rgn_heap_most) mdk_rgn_heap_most = now;
}

/* The census's line for the program: the bytes it allocated, and the most
 * its collector's heap held mapped.  The process's own peak is no measure of
 * the program: the kernel's count of it outlives `execve`, so a small program
 * reports the size of what started it. */
static void mdk_rgn_report_program(FILE *out) {
  unsigned long long heap = mdk_rgn_heap_mapped();
  if (mdk_rgn_heap_most > heap) heap = mdk_rgn_heap_most;
  fprintf(out, "regions-program: allocated %llu, heap %llu\n",
          (unsigned long long)mdk_rgn_alloc_bytes(), heap);
}

/* The counted call at `nest` has ended, by returning or with the program. */
static void mdk_rgn_census_left(int nest) {
  struct mdk_rgn_site_row *r = &mdk_rgn_rows[mdk_rgn_census_row[nest] - 1];
  mdk_rgn_census_row[nest] = 0;
  if (--r->active != 0) return;
  unsigned long long bytes = (unsigned long long)GC_get_total_bytes() - mdk_rgn_census_at[nest];
  r->calls++;
  r->census_bytes += bytes;
  if (bytes > r->census_max) r->census_max = bytes;
  if (r->on && --mdk_rgn_census_open == 0) r->census_top += bytes;
}

static void mdk_rgn_report(void) {
  char label[512];
  FILE *out = stderr;
  if (mdk_rgn_stats_fd >= 0) {
    FILE *file = fdopen(mdk_rgn_stats_fd, "a");
    if (file != NULL) {
      /* One write for a report of ordinary size, so that two programs' lines
       * do not mix. */
      setvbuf(file, NULL, _IOFBF, (size_t)1 << 20);
      out = file;
    }
  }
  /* A call the program ended inside is counted with what it had allocated:
   * left out, the function of a loop that ends in `exit` would show the calls
   * that returned and not the one that held the most. */
  if (mdk_rgn_state == 3) {
    for (int n = mdk_rgn_census_nest - 1; n >= 0; n--)
      if (mdk_rgn_census_row[n] != 0) mdk_rgn_census_left(n);
    mdk_rgn_census_nest = 0;
  }
  /* The program has ended: the rows' places no longer matter. */
  if (mdk_rgn_rows_n > 1)
    qsort(mdk_rgn_rows, (size_t)mdk_rgn_rows_n, sizeof(*mdk_rgn_rows), mdk_rgn_row_order);
  for (int s = 0; s < mdk_rgn_rows_n; s++) {
    const struct mdk_rgn_site_row *r = &mdk_rgn_rows[s];
    mdk_rgn_row_label(r, label, sizeof(label));
    if (r->regions != 0 || r->skipped != 0)
      fprintf(out,
              "regions-site %s: regions %llu, arena bytes %llu (largest %llu), copied out %llu, "
              "close %.3f s, alone %llu, skipped %llu\n",
              label, r->regions, r->arena_bytes, r->max_arena, r->copied_bytes,
              (double)r->close_ns / 1e9, r->alone_bytes, r->skipped);
    if (r->calls != 0)
      fprintf(out,
              "regions-census %s: calls %llu, bytes %llu (largest %llu), outermost %llu, "
              "deepest %d\n",
              label, r->calls, r->census_bytes, r->census_max, r->census_top, r->deepest);
    /* A name the program has no site of, a misspelt one for example. */
    if (mdk_rgn_sites_listed && r->on && !r->entered)
      fprintf(out, "regions-listed %s: no call named this site\n", label);
  }
  if (mdk_rgn_census_row == NULL)
    mdk_rgn_report_total(out);
  else
    mdk_rgn_report_program(out);
  if (out != stderr) fclose(out);
}

static void mdk_rgn_report_total(FILE *out) {
  fprintf(out,
          "regions: opened %llu (skipped %llu), arena bytes %llu (largest %llu), "
          "copied out %llu cells %llu bytes (%llu to the heap), listed: stores %llu notes %llu "
          "runtime cells %llu (%llu bytes), words fixed %llu, barrier: stores %llu notes %llu, "
          "close %.3f s\n",
          mdk_rgn_stat.regions, mdk_rgn_stat.skipped, mdk_rgn_stat.arena_bytes, mdk_rgn_stat.max_arena, mdk_rgn_stat.copied_cells,
          mdk_rgn_stat.copied_bytes, mdk_rgn_stat.copied_to_heap, mdk_rgn_stat.rem_cells,
          mdk_rgn_stat.noted_cells, mdk_rgn_stat.heap_cells, mdk_rgn_stat.heap_bytes,
          mdk_rgn_stat.fixed_words, mdk_rgn_stat.wb_store, mdk_rgn_stat.wb_note,
          (double)mdk_rgn_stat.close_ns / 1e9);
}

/* MEDAKA_REGIONS_SITES: the sites it lists, by number or by name. */
static void mdk_rgn_read_sites(void) {
  const char *sites = getenv("MEDAKA_REGIONS_SITES");
  if (sites == NULL) return;
  for (const char *p = sites; *p != 0;) {
    size_t len = strcspn(p, ",");
    char *end;
    long long number = strtoll(p, &end, 10);
    if (len != 0) {
      int row = end == p + len ? mdk_rgn_row_of(NULL, 0, number) : mdk_rgn_row_of(p, len, 0);
      mdk_rgn_rows[row].on = 1;
    }
    p += len;
    if (*p == ',') p++;
  }
  mdk_rgn_sites_listed = 1;
}

static __attribute__((noinline, cold)) void mdk_rgn_init(void) {
  mdk_rgn_state = 2;
  if (!mdk_rgn_for_this_process()) return;
  mdk_rgn_stats_open();
  if (!mdk_rgn_env_is_1("MEDAKA_REGIONS") && mdk_rgn_env_is_1("MEDAKA_REGIONS_CENSUS")) {
    mdk_rgn_census_row = calloc(MDK_RGN_NEST_MAX, sizeof(*mdk_rgn_census_row));
    mdk_rgn_census_at = calloc(MDK_RGN_NEST_MAX, sizeof(*mdk_rgn_census_at));
    if (mdk_rgn_census_row == NULL || mdk_rgn_census_at == NULL) return;
    mdk_rgn_census_cap = MDK_RGN_NEST_MAX;
    mdk_rgn_prev_event = GC_get_on_collection_event();
    GC_set_on_collection_event(mdk_rgn_census_event);
    mdk_rgn_read_sites();
    atexit(mdk_rgn_report);
    mdk_rgn_state = 3;
    return;
  }
#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2
  if (!mdk_barriers_present || !mdk_rgn_env_is_1("MEDAKA_REGIONS")) return;
  long page = sysconf(_SC_PAGESIZE);
  if (page <= 0 || (page & (page - 1)) != 0) return;
  void *area = mmap(NULL, MDK_RGN_AREA_BYTES, PROT_READ | PROT_WRITE,
                    MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
  if (area == MAP_FAILED) return;
  mdk_rgn_area = area;
  mdk_rgn_page = (size_t)page;
  for (int d = 1; d <= MDK_RGN_MAX_DEPTH; d++)
    mdk_rgn_next[d] = mdk_rgn_area + (size_t)(d - 1) * MDK_RGN_STACK_BYTES;
  mdk_rgn_verify = mdk_rgn_env_is_1("MEDAKA_REGIONS_VERIFY");
  mdk_rgn_read_sites();
  const char *every = getenv("MEDAKA_REGIONS_EVERY");
  if (every != NULL && atoll(every) > 1) mdk_rgn_every = (unsigned long long)atoll(every);
  const char *broken = getenv("MEDAKA_REGIONS_BREAK");
  if (broken != NULL) mdk_rgn_break = atoi(broken);
  if (mdk_rgn_env_is_1("MEDAKA_REGIONS_STATS") || mdk_rgn_stats_fd >= 0) atexit(mdk_rgn_report);
  mdk_rgn_state = 1;
#endif
}

/* Every open arena is a root, and so are the lists of cells to fix: a listed
 * cell must not be freed and its address given to another before the close. */
static void mdk_rgn_push_roots(void) {
  for (int d = 1; d <= mdk_rgn_depth; d++) {
    struct mdk_rgn *g = &mdk_rgns[d];
    if (g->bump != g->mark) GC_push_all(g->mark, g->bump);
    if (g->rem_n != 0) GC_push_all(g->rem, g->rem + g->rem_n);
    if (g->note_n != 0) GC_push_all(g->note, g->note + g->note_n);
    if (g->heap_n != 0) GC_push_all(g->heap, g->heap + g->heap_n);
  }
}

static __attribute__((noinline, cold)) void mdk_rgn_census_grow(int nest) {
  int cap = mdk_rgn_census_cap;
  while (cap <= nest) cap *= 2;
  int *row = realloc(mdk_rgn_census_row, (size_t)cap * sizeof(*row));
  if (row == NULL) mdk_rgn_die("the census has no memory for a call this deep");
  mdk_rgn_census_row = row;
  unsigned long long *at = realloc(mdk_rgn_census_at, (size_t)cap * sizeof(*at));
  if (at == NULL) mdk_rgn_die("the census has no memory for a call this deep");
  mdk_rgn_census_at = at;
  memset(row + mdk_rgn_census_cap, 0, (size_t)(cap - mdk_rgn_census_cap) * sizeof(*row));
  mdk_rgn_census_cap = cap;
}

/* A counted call of the census: what `regionEnter` does in place of opening a
 * region. */
static __attribute__((noinline)) void mdk_rgn_census_enter(int nest, long long site_word) {
  if (!mdk_rgn_owned) {
    mdk_rgn_owner = pthread_self();
    mdk_rgn_owned = 1;
  } else if (!pthread_equal(pthread_self(), mdk_rgn_owner)) {
    return;
  }
  int row = mdk_rgn_site_of(site_word);
  if (nest >= mdk_rgn_census_cap) mdk_rgn_census_grow(nest);
  mdk_rgn_census_row[nest] = row + 1;
  mdk_rgn_census_at[nest] = (unsigned long long)GC_get_total_bytes();
  mdk_rgn_census_nest = nest + 1;
  int open = ++mdk_rgn_rows[row].active;
  if (open == 1 && mdk_rgn_rows[row].on) mdk_rgn_census_open++;
  if (open > mdk_rgn_rows[row].deepest) mdk_rgn_rows[row].deepest = open;
}

/* The `regionEnter` at `nest` of this thread is left: a call the census
 * counted when the thread is the owning one and the call was entered under
 * the census. */
static __attribute__((noinline)) void mdk_rgn_census_leave(int nest) {
  if (!mdk_rgn_owned || !pthread_equal(pthread_self(), mdk_rgn_owner)) return;
  if (nest >= mdk_rgn_census_cap || mdk_rgn_census_row[nest] == 0) return;
  mdk_rgn_census_nest = nest;
  mdk_rgn_census_left(nest);
}

/* Code that stores without the barrier is about to run (runtime/vm): no region
 * opens from here on. */
static void mdk_rgn_bytecode_loaded(void) {
  if (mdk_rgn_depth != 0) mdk_rgn_die("a bytecode object is loaded inside a region");
  mdk_rgn_state = 2;
}

/* `regionEnter site`.  The Int it returns is what `regionLeave` must be given:
 * the place of this call among the thread's calls not yet left.  It is the
 * same whether or not the call opens a region, so a program learns nothing of
 * the mode from it and a mispaired `regionLeave` is found with the mode off. */
long long mdk_region_enter(long long site_word) {
  int nest = mdk_rgn_nest++;
  long long token = ((long long)nest << 1) | 1;
  if (__builtin_expect(mdk_rgn_state != 1, 1)) {
    if (mdk_rgn_state == 0) mdk_rgn_init();
    if (mdk_rgn_state == 3) mdk_rgn_census_enter(nest, site_word);
    if (mdk_rgn_state != 1) return token;
  }
  /* The tables of sites are the owning thread's, as the regions are. */
  if (mdk_rgn_owned && !pthread_equal(pthread_self(), mdk_rgn_owner)) {
    mdk_rgn_stat.skipped++;
    return token;
  }
  if (!mdk_rgn_owned) {
    mdk_rgn_owner = pthread_self();
    mdk_rgn_owned = 1;
  }
  /* Before the limits: a call they skip has still named its site. */
  int site = mdk_rgn_site_of(site_word);
  if (mdk_rgn_depth == MDK_RGN_MAX_DEPTH || !mdk_rgn_rows[site].on ||
      (mdk_rgn_every != 1 && ++mdk_rgn_every_n % mdk_rgn_every != 0) ||
      /* Under the check a depth's addresses are not used again: with under
       * MDK_RGN_BIG of them left, the call opens nothing.  A region opened
       * with more left that outgrows it still ends the program
       * (mdk_rgn_overflow). */
      (mdk_rgn_verify &&
       mdk_rgn_next[mdk_rgn_depth + 1] + MDK_RGN_BIG >
           mdk_rgn_area + (size_t)(mdk_rgn_depth + 1) * MDK_RGN_STACK_BYTES)) {
    mdk_rgn_stat.skipped++;
    if (mdk_rgn_rows[site].on) mdk_rgn_rows[site].skipped++;
    return token;
  }
  if (nest < MDK_RGN_NEST_MAX) mdk_rgn_opened[nest / 64] |= 1ull << (nest % 64);
  int d = mdk_rgn_depth + 1;
  mdk_rgn_nest_at[d] = nest;
  struct mdk_rgn *g = &mdk_rgns[d];
  char *base = mdk_rgn_area + (size_t)(d - 1) * MDK_RGN_STACK_BYTES;
  g->mark = mdk_rgn_verify ? mdk_rgn_next[d] : base;
  g->bump = g->mark;
  g->limit = base + MDK_RGN_STACK_BYTES;
  mdk_rgn_site[d] = site;
  mdk_rgn_rows[site].active++;
  mdk_rgn_depth = d;
  if (mdk_rgn_cur == NULL) mdk_rgn_fields_aside();
  mdk_rgn_cur = g;
  mdk_rgn_epoch++;
  mdk_wb_active = 1;
  mdk_rgn_stat.regions++;
  return token;
}

/* Whether the `regionEnter` at `nest`, past the bits, opened the innermost
 * open region.  Another thread's count of its own calls can equal the owning
 * thread's. */
static __attribute__((noinline)) int mdk_rgn_pop_deep(int nest) {
  return mdk_rgn_depth != 0 && mdk_rgn_nest_at[mdk_rgn_depth] == nest && mdk_rgn_owned &&
         pthread_equal(pthread_self(), mdk_rgn_owner);
}

/* Leave the innermost `regionEnter` of this thread; nonzero when it had opened
 * a region, which the caller closes. */
static inline int mdk_rgn_pop(void) {
  int nest = --mdk_rgn_nest;
  if (__builtin_expect(nest >= MDK_RGN_NEST_MAX, 0)) return mdk_rgn_pop_deep(nest);
  unsigned long long bit = 1ull << (nest % 64);
  int opened = (mdk_rgn_opened[nest / 64] & bit) != 0;
  mdk_rgn_opened[nest / 64] &= ~bit;
  return opened;
}

/* `regionLeave token w`: `w`, or its copy outside the region the matching
 * `regionEnter` opened. */
long long mdk_region_leave(long long token, long long w) {
  if ((long long)mdk_rgn_nest != (token >> 1) + 1)
    mdk_rgn_die("`regionLeave` is not given what the last `regionEnter` returned");
  if (__builtin_expect(mdk_rgn_state == 3, 0)) {
    mdk_rgn_census_leave(--mdk_rgn_nest);
    return w;
  }
  if (mdk_rgn_pop() && mdk_rgn_state == 1) mdk_rgn_close(&w);
  return w;
}


/* ---- generic arity-aware closure application (partial application / PAPs) ----
 *
 * A CLOSURE cell is `[ i64 arity | i64 code_ptr | i64 vector_ptr | captures... ]`: field 0 is the
 * closure's callable arity (the number of value args its lifted `@mdk_lamN` define
 * takes AFTER the leading `%clos` word). Field 1 is the native entry and field 2
 * is the C entry `(cw, argv)`, generated for that arity. The emitter
 * calls a closure INLINE (`code_ptr(cw, args...)`) only when it can prove the
 * supplied count equals the runtime arity and the native entry is nonzero;
 * otherwise it routes through the generic application loop.
 *
 * A PARTIAL APPLICATION (PAP) is `[ i64 -1 | i64 orig_cw | i64 n_supplied |
 * supplied_args... ]`: the -1 header sentinel (never equals a real supplied count
 * >= 1) sends each PAP to the application loop, which flattens it by
 * re-dispatching the original closure against (already-supplied ++ new) args.  So a
 * PAP is never called via the inline fast path and needs no per-arity trampoline. */


/* Argument vectors are borrowed: PAPs copy their elements, never the vector.
 * Keep this contract explicit so tail callers can prove their stack slots do
 * not escape across the vector-entry call. */
mdk_i64 __mdk_apply(mdk_i64 cw, mdk_i64 argc,
                    const mdk_i64 * __attribute__((noescape)) argv);

/* build a PAP capturing `cw` plus the `argc` args already supplied. */
static mdk_i64 mdk_make_pap(mdk_i64 cw, mdk_i64 argc,
                             const mdk_i64 * __attribute__((noescape)) argv) {
  mdk_i64 *cell = (mdk_i64 *)mdk_alloc((long long)(8 * (3 + argc)));
  cell[0] = MDK_PAP_HEADER;         /* PAP sentinel header */
  cell[MDK_PAP_CLOSURE_SLOT] = cw;         /* the original closure */
  cell[MDK_PAP_COUNT_SLOT] = argc;       /* number of args captured so far */
  for (mdk_i64 i = 0; i < argc; i++) cell[MDK_PAP_ARGS_SLOT + i] = argv[i];
  return (mdk_i64)cell;
}

/* The executable supplies the last segment. A weak empty segment also
   serves C hosts and older executables. Libraries prepend their tables. */
struct mdk_vector_segment {
  const struct mdk_vector_segment *next;
  const struct mdk_tail_vector *rows;
  mdk_i64 count;
};
__attribute__((weak)) const struct mdk_vector_segment mdk_program_tail_vectors = {0};
static _Atomic(const struct mdk_vector_segment *) mdk_tail_vectors = &mdk_program_tail_vectors;

void mdk_register_tail_vectors(const struct mdk_tail_vector *rows, mdk_i64 count) {
  if (!count) return;
  if (!rows || count < 0) abort();
  struct mdk_vector_segment *s = malloc(sizeof(*s));
  if (!s) abort();
  s->rows = rows;
  s->count = count;
  s->next = atomic_load_explicit(&mdk_tail_vectors, memory_order_relaxed);
  while (!atomic_compare_exchange_weak_explicit(&mdk_tail_vectors, &s->next, s,
                  memory_order_release, memory_order_relaxed)) {}
}

static void *mdk_scan_tail_vectors(const struct mdk_vector_segment *head,
                                   mdk_i64 ordinary, mdk_i64 arity) {
  for (const struct mdk_vector_segment *s = head; s; s = s->next)
    for (mdk_i64 i = 0; i < s->count; ++i)
      if (s->rows[i].ordinary == (void *)(uintptr_t)ordinary && s->rows[i].arity == arity)
        return s->rows[i].tail;
  return NULL;
}

/* A program has a row for each function it names as a value, so a loop that
   tail-applies a partial application would scan thousands of them at each step.
   A new segment can register a previous miss; its head identifies the set
   searched. */
static void *mdk_find_tail_vector(mdk_i64 ordinary, mdk_i64 arity) {
  static _Thread_local struct tail_vector_lookup {
    const struct mdk_vector_segment *head;
    mdk_i64 ordinary, arity;
    void *tail;
  } recent[256];
  struct tail_vector_lookup *row =
      &recent[(((uint64_t)ordinary >> 4) ^ ((uint64_t)ordinary >> 12)) & 255];
  const struct mdk_vector_segment *head =
      atomic_load_explicit(&mdk_tail_vectors, memory_order_acquire);
  if (row->head == head && row->ordinary == ordinary && row->arity == arity) return row->tail;
  void *tail = mdk_scan_tail_vectors(head, ordinary, arity);
  *row = (struct tail_vector_lookup){head, ordinary, arity, tail};
  return tail;
}

/* Moves `count` words that may overlap. A caller stores its argument words
   one at a time; a library copy reads them back as one wide load, which
   cannot be forwarded from the narrow stores and waits for them to retire.
   The usual counts are therefore read word by word, all before any write. */
static inline void mdk_move_words(mdk_i64 *to, const mdk_i64 *from, mdk_i64 count) {
  const volatile mdk_i64 *words = from;
  switch (count) {
    case 0: return;
    case 1: to[0] = words[0]; return;
    case 2: { mdk_i64 a = words[0], b = words[1]; to[0] = a; to[1] = b; return; }
    case 3: {
      mdk_i64 a = words[0], b = words[1], c = words[2];
      to[0] = a; to[1] = b; to[2] = c;
      return;
    }
    case 4: {
      mdk_i64 a = words[0], b = words[1], c = words[2], d = words[3];
      to[0] = a; to[1] = b; to[2] = c; to[3] = d;
      return;
    }
    default: memmove(to, from, (size_t)count * sizeof(*to));
  }
}

static __attribute__((noinline)) mdk_i64 mdk_apply_general(mdk_i64 cw, mdk_i64 argc, const mdk_i64 *argv,
                                                           struct mdk_apply_transfer *transfer) {
  mdk_i64 stackbuf[2 * MDK_MAX_ARITY];
  mdk_i64 *owned = NULL;
  for (;;) {
    mdk_i64 *cell = (mdk_i64 *)cw;
    if (cell[0] == MDK_PAP_HEADER) {
      mdk_i64 orig = cell[MDK_PAP_CLOSURE_SLOT];
      mdk_i64 nsup = cell[MDK_PAP_COUNT_SLOT];
      mdk_i64 total = nsup + argc;
      mdk_i64 *buf = stackbuf;
      if (total > (mdk_i64)(2 * MDK_MAX_ARITY))
        buf = (mdk_i64 *)mdk_alloc_private((long long)(8 * total));
      /* Residual arguments can overlap this buffer after an earlier flatten.
         Move them before overwriting its prefix with the saved arguments. */
      mdk_move_words(buf + nsup, argv, argc);
      mdk_move_words(buf, cell + MDK_PAP_ARGS_SLOT, nsup);
      GC_reachable_here(owned);
      owned = buf == stackbuf ? NULL : buf;
      cw = orig;
      argc = total;
      argv = buf;
      continue;
    }
    mdk_i64 arity = cell[0];
    mdk_i64 (*entry)(mdk_i64, const mdk_i64 *) =
      (mdk_i64 (*)(mdk_i64, const mdk_i64 *))cell[MDK_CLOSURE_VECTOR_SLOT];
    if (argc == arity && transfer && cell[MDK_CLOSURE_CODE_SLOT]) {
      void *tail = mdk_find_tail_vector(cell[MDK_CLOSURE_VECTOR_SLOT], arity);
      if (tail) {
        /* The caller frame is retired before the adapter reads these words.
           An interior pointer into a flattened vector cannot own its buffer. */
        mdk_i64 *args = NULL;
        if (argc && owned && argv == owned) args = owned;
        else if (argc) {
          if ((uint64_t)argc > (uint64_t)LLONG_MAX / sizeof(*args)) abort();
          args = mdk_alloc_private(argc * (mdk_i64)sizeof(*args));
          memcpy(args, argv, (size_t)argc * sizeof(*args));
        }
        transfer->closure = cw;
        transfer->arguments = args;
        transfer->entry = tail;
        GC_reachable_here(owned);
        return 0;
      }
    }
    if (argc <= arity) {
      mdk_i64 result = argc == arity ? entry(cw, argv) : mdk_make_pap(cw, argc, argv);
      GC_reachable_here(owned);
      return result;
    }
    cw = entry(cw, argv);
    /* argv may be an interior pointer, which need not retain its GC buffer. */
    GC_reachable_here(owned);
    argc -= arity;
    if (arity) argv += arity;
  }
}

/* An exact call that cannot be handed back needs no buffer, so it leaves no C
   frame under the callee: a callback that recurses through library code goes
   deeper for it. */
MDK_HOT_CALLEE mdk_i64 mdk_apply_loop(mdk_i64 cw, mdk_i64 argc, const mdk_i64 *argv,
                                      struct mdk_apply_transfer *transfer) {
  const mdk_i64 *cell = (const mdk_i64 *)cw;
  if (cell[0] == argc && !(transfer && cell[MDK_CLOSURE_CODE_SLOT]))
    return ((mdk_i64 (*)(mdk_i64, const mdk_i64 *))cell[MDK_CLOSURE_VECTOR_SLOT])(cw, argv);
  return mdk_apply_general(cw, argc, argv, transfer);
}

mdk_i64 mdk_apply_tail(mdk_i64 cw, mdk_i64 argc, const mdk_i64 *argv,
                       struct mdk_apply_transfer *transfer) {
  transfer->entry = NULL;
  return mdk_apply_loop(cw, argc, argv, transfer);
}

/* Forward-declared: defined below (near mdk_putstr) alongside the rest of the
   "run drops stdout on panic" stash/flush machinery; mdk_oob is an abort path
   that needs it but is emitted earlier in this file. */
static void mdk_flush_run_stdout_on_abort(void);

/* ABORT-LINE EMITTER.  Every diagnostic abort in this file writes its line through
 * mdk_abort_coded or mdk_abort_verbatim, so a note or a template is added in one
 * place.  Both are async-signal-safe: write(2) only, no stdio, no allocation, no GC,
 * no locks, integers formatted by hand into stack buffers.  They write and return;
 * the caller flushes stdout beforehand and exits afterwards.
 *
 * mdk_abort_coded writes `[file:line:col: ]runtime error [<code>]: <pre><bytes><post>\n`.
 * `site` is the packed trap site of the `_at` entries below (0 prints no location);
 * `bytes`/`blen` is an optional counted run (not NUL-terminated) between `pre` and
 * `post`.  mdk_abort_verbatim writes an already-formatted line, plus the newline.
 *
 * `file` of a site is a row id in the table a program that has located traps
 * defines strongly as `mdk_binary_sites`; this weak null stands in for every
 * program that defines none (the cold seed bootstrap among them), the same
 * weak-default scheme as the build stamps below.  A file id with no row, or no
 * table, prints the unlocated line. */
/* A bytecode host may supply a writable definition. A separately compiled
   runtime must read the linked pointer even when its weak default is null. */
__attribute__((weak)) const struct mdk_site_file_table *mdk_binary_sites = NULL;

static _Thread_local const struct mdk_site_file_table *active_site_files;

static _Thread_local struct mdk_call_scope *active_call_scope;

void mdk_enter_call_scope(struct mdk_call_scope *scope) {
  scope->previous = active_call_scope;
  active_call_scope = scope;
}

void mdk_leave_call_scope(const struct mdk_call_scope *scope) {
  active_call_scope = scope->previous;
}

static const struct mdk_source_location *call_source(unsigned long long site,
    const struct mdk_source_location *source, struct mdk_source_location *scratch) {
  if (site || (source && source->file)) return source;
  for (const struct mdk_call_scope *scope = active_call_scope; scope; scope = scope->previous) {
    source = scope->lookup(scope, scratch);
    if (source) return source;
  }
  return NULL;
}

/* The row of `file` in a table whose rows are sorted by id, or NULL. */
static const struct mdk_site_file *site_file_row(const struct mdk_site_file_table *table,
                                                 unsigned long long file) {
  if (!table) return NULL;
  size_t lo = 0, hi = table->count;
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    const struct mdk_site_file *row = &table->rows[mid];
    if (row->id < file) lo = mid + 1;
    else if (row->id > file) hi = mid;
    else return row;
  }
  return NULL;
}

int mdk_binary_has_site_file(uint32_t id) {
  return site_file_row(mdk_binary_sites, id) != NULL;
}

const struct mdk_site_file_table *mdk_swap_site_files(const struct mdk_site_file_table *next) {
  const struct mdk_site_file_table *previous = active_site_files;
  active_site_files = next;
  return previous;
}

/* The abort report `setAbortReport` registers (mdk_set_abort_report below), held
 * in malloc memory because the abort path reads it from a signal handler after
 * the GC may have freed the Medaka strings.  An empty string clears its slot.
 *
 * With a note, an abort writes its line and then the note on a line of its own.
 * With a template (a JSON envelope), a coded abort writes the template in place
 * of its line: byte 0x01 becomes the code, byte 0x02 the message, escaped as
 * stdlib/json.mdk's `escapeChar` escapes a string.  A pre-formatted line is
 * written as it is, then the note.  Each slot is cleared before it is written,
 * so an abort during the write adds no second report. */
static char *volatile mdk_abort_note = 0;
static char *volatile mdk_abort_tmpl = 0;
static _Thread_local struct mdk_abort_scope *volatile mdk_active_abort_scope;
/* The innermost recover scope, and whether the report being written is the one
   it takes: only a coded abort is, so every other writer still reaches stderr. */
static _Thread_local struct mdk_recover_scope *volatile mdk_active_recover;
static _Thread_local volatile int mdk_recover_taking;

void mdk_abort_scope_leave(struct mdk_abort_scope *scope) {
  mdk_active_abort_scope = scope->previous;
  atomic_signal_fence(memory_order_seq_cst);
}

static char *mdk_take_abort_slot(char *volatile *slot) {
  char *p = *slot;
  *slot = 0;
  atomic_signal_fence(memory_order_seq_cst);
  return p;
}

struct mdk_abort_buf {
  char b[192];
  size_t n;
};
#define MDK_ABORT_BUF_INIT {.b = {0}, .n = 0}

/* Out of line: every report writer calls it, and a copy of the recover branch
   in each grows every linked program (test/diff_compiler_emitted_code_floor.sh). */
static __attribute__((noinline, cold)) void mdk_abort_write(const char *p, size_t n) {
  struct mdk_recover_scope *taker = mdk_recover_taking ? mdk_active_recover : NULL;
  if (taker) {
    size_t room = sizeof(taker->text) - 1 - taker->size;
    if (n > room) n = room;
    memcpy(taker->text + taker->size, p, n);
    taker->size += n;
    return;
  }
  while (n > 0) {
    ssize_t k = write(2, p, n);
    if (k < 0) {
      if (errno == EINTR) continue;
      return;
    }
    p += k;
    n -= (size_t)k;
  }
}

static void mdk_abuf_str(struct mdk_abort_buf *a, const char *s) {
  while (*s && a->n + 1 < sizeof a->b) a->b[a->n++] = *s++;
  a->b[a->n] = 0;
}

static void mdk_abuf_u64(struct mdk_abort_buf *a, unsigned long long v) {
  char tmp[24];
  size_t k = 0;
  do {
    tmp[k++] = (char)('0' + v % 10);
    v /= 10;
  } while (v != 0);
  while (k > 0 && a->n + 1 < sizeof a->b) a->b[a->n++] = tmp[--k];
  a->b[a->n] = 0;
}

static void mdk_abuf_int(struct mdk_abort_buf *a, long long v) {
  if (v < 0) {
    mdk_abuf_str(a, "-");
    mdk_abuf_u64(a, 0ULL - (unsigned long long)v);
  } else {
    mdk_abuf_u64(a, (unsigned long long)v);
  }
}

/* An operand of an Int overflow message: a negative one is parenthesized. */
static void mdk_abuf_operand(struct mdk_abort_buf *a, long long v) {
  if (v < 0) {
    mdk_abuf_str(a, "(");
    mdk_abuf_int(a, v);
    mdk_abuf_str(a, ")");
  } else {
    mdk_abuf_int(a, v);
  }
}

static void mdk_abort_put_source(const struct mdk_source_location *source) {
  if (!source || !source->file || !source->file_size) return;
  struct mdk_abort_buf a = MDK_ABORT_BUF_INIT;
  mdk_abort_write(source->file, source->file_size);
  mdk_abuf_str(&a, ":");
  mdk_abuf_u64(&a, source->line);
  mdk_abuf_str(&a, ":");
  mdk_abuf_u64(&a, source->column);
  mdk_abuf_str(&a, ": ");
  mdk_abort_write(a.b, a.n);
}

static int packed_site_in(const struct mdk_site_file_table *object, unsigned long long site,
                          struct mdk_source_location *result) {
  struct mdk_source_location source = {0};
  /* A linked call can carry a range from its bytecode object or its native package. */
  const unsigned shift = MDK_SITE_FILE_SHIFT + MDK_SITE_FILE_BITS;
  const unsigned long long kind = site >> shift;
  const uint64_t index = site & ((UINT64_C(1) << shift) - 1);
  if (kind == 2) {
    if (!object || index >= object->object_count || !object->object_sites[index].file) return 0;
    *result = object->object_sites[index];
    return 1;
  }
  if (kind > 2) return 0;
  if (kind == 1) {
    if (!object || !object->ranges || index >= object->ranges->count) return 0;
    const struct mdk_package_site *row = &object->ranges->rows[index];
    site = row->start;
    source.end_line = row->end_line;
    source.end_column = row->end_column;
  }
  unsigned long long file = site >> MDK_SITE_FILE_SHIFT;
  if (!file) return 0;
  source.line = (site >> MDK_SITE_LINE_SHIFT) & MDK_SITE_LINE_MASK;
  source.column = site & MDK_SITE_COLUMN_MASK;

  const struct mdk_site_file *row = site_file_row(object, file);
  if (!row) row = site_file_row(mdk_binary_sites, file);
  if (!row) return 0;
  source.file = (const char *)row->path;
  source.file_size = row->size;
  *result = source;
  return 1;
}

int mdk_packed_site_source(unsigned long long site, struct mdk_source_location *result) {
  return packed_site_in(active_site_files, site, result);
}

/* The linked package's packed file number belongs to the calling object.
   A callback can enter another object before a trap asks for this location. */
struct native_call_site {
  struct mdk_call_scope scope;
  const struct mdk_site_file_table *files;
  unsigned long long packed;
};

static const struct mdk_source_location *native_call_source(const struct mdk_call_scope *scope,
                                                             struct mdk_source_location *scratch) {
  const struct native_call_site *site = (const struct native_call_site *)scope;
  return packed_site_in(site->files, site->packed, scratch) ? scratch : NULL;
}

mdk_i64 mdk_apply_at(mdk_i64 cw, mdk_i64 count, const mdk_i64 *args,
                     struct mdk_apply_transfer *transfer, unsigned long long packed) {
  if (transfer) transfer->entry = NULL;
  if (!packed || !active_call_scope) return mdk_apply_loop(cw, count, args, transfer);
  struct native_call_site site = {{NULL, native_call_source}, active_site_files, packed};
  mdk_enter_call_scope(&site.scope);
  mdk_i64 result = mdk_apply_loop(cw, count, args, transfer);
  mdk_leave_call_scope(&site.scope);
  return result;
}

static void mdk_abort_put_site(unsigned long long site) {
  struct mdk_source_location source;
  if (mdk_packed_site_source(site, &source)) mdk_abort_put_source(&source);
}

static void mdk_abort_write_note(const char *note) {
  if (!note) return;
  mdk_abort_write(note, strlen(note));
  mdk_abort_write("\n", 1);
}

/* `bytes` as the inside of a JSON string literal, as stdlib/json.mdk's
 * `escapeChar` writes it: every byte from 0x20 up, those of UTF-8 sequences
 * included, is copied, except `"` and `\`. */
static void mdk_abort_write_json_escaped(const char *bytes, size_t blen) {
  static const char hex[] = "0123456789abcdef";
  size_t run = 0;
  for (size_t i = 0; i < blen; i++) {
    unsigned char c = (unsigned char)bytes[i];
    char esc[6];
    size_t n = 2;
    esc[0] = '\\';
    if (c == '"' || c == '\\') esc[1] = (char)c;
    else if (c == 8) esc[1] = 'b';
    else if (c == 9) esc[1] = 't';
    else if (c == 10) esc[1] = 'n';
    else if (c == 12) esc[1] = 'f';
    else if (c == 13) esc[1] = 'r';
    else if (c < 32) {
      esc[1] = 'u';
      esc[2] = '0';
      esc[3] = '0';
      esc[4] = hex[c / 16];
      esc[5] = hex[c % 16];
      n = 6;
    } else continue;
    mdk_abort_write(bytes + run, i - run);
    mdk_abort_write(esc, n);
    run = i + 1;
  }
  mdk_abort_write(bytes + run, blen - run);
}

static void mdk_abort_write_coordinate(unsigned char slot, const struct mdk_source_location *source) {
  uint32_t values[] = {source->line - 1, source->column, source->end_line - 1, source->end_column};
  struct mdk_abort_buf a = MDK_ABORT_BUF_INIT;
  mdk_abuf_u64(&a, values[slot - 5]);
  mdk_abort_write(a.b, a.n);
}

struct mdk_abort_message {
  const char *code, *pre, *bytes, *post;
  size_t size;
};

static void mdk_abort_write_message(const char *text, const char *end,
                                    const struct mdk_abort_message *m) {
  const char *run = text;
  for (const char *p = text; p < end; ++p) {
    if (*p != '\x01' && *p != '\x02') continue;
    mdk_abort_write(run, (size_t)(p - run));
    if (*p == '\x01') {
      mdk_abort_write(m->code, strlen(m->code));
    } else {
      mdk_abort_write_json_escaped(m->pre, strlen(m->pre));
      if (m->bytes) mdk_abort_write_json_escaped(m->bytes, m->size);
      if (m->post) mdk_abort_write_json_escaped(m->post, strlen(m->post));
    }
    run = p + 1;
  }
  mdk_abort_write(run, (size_t)(end - run));
}

static void mdk_abort_write_template(const char *tmpl, const struct mdk_abort_message *m,
                                     const char *entry, const struct mdk_source_location *source) {
  const char *run = tmpl, *p = tmpl;
  for (; *p; ++p) {
    if (!(*p == '\x03' && entry) && !(source && *p >= '\x04' && *p <= '\x08')) continue;
    mdk_abort_write_message(run, p, m);
    if (*p == '\x03') mdk_abort_write_template(entry, m, NULL, source);
    else if (*p == '\x04') mdk_abort_write_json_escaped(source->file, source->file_size);
    else mdk_abort_write_coordinate((unsigned char)*p, source);
    run = p + 1;
  }
  mdk_abort_write_message(run, p, m);
}

/* Only an installed report scope needs the VM's range and envelope renderer. */
static void mdk_abort_write_scope(const struct mdk_abort_scope *scope, unsigned long long site,
                                  const struct mdk_source_location *source,
                                  const struct mdk_abort_message *message) {
  const char *entry = scope->fallback;
  uintptr_t address = (uintptr_t)source;
  const struct mdk_source_location *range = NULL;
  struct mdk_source_location resolved;
  if (scope->located) {
    if (!source && site && mdk_packed_site_source(site, &resolved)) source = &resolved;
    if (source && source->file && source->line && source->end_line) {
      entry = scope->located;
      range = source;
    }
  } else if (source && address >= scope->source_base) {
    uintptr_t offset = address - scope->source_base;
    if (offset % sizeof(*source) == 0 && offset / sizeof(*source) < scope->source_count)
      entry = scope->entries[offset / sizeof(*source)];
  }
  mdk_abort_write_template(scope->envelope, message, entry, range);
}

void mdk_abort_scope_enter(struct mdk_abort_scope *scope) {
  scope->render = mdk_abort_write_scope;
  scope->previous = mdk_active_abort_scope;
  atomic_signal_fence(memory_order_seq_cst);
  mdk_active_abort_scope = scope;
}

/* Hands the report written so far to the innermost recover scope, if one is
   taking it, and resumes there. */
static void mdk_recover_resume(void) {
  struct mdk_recover_scope *taker = mdk_recover_taking ? mdk_active_recover : NULL;
  if (!taker) return;
  mdk_recover_taking = 0;
  while (taker->size && taker->text[taker->size - 1] == '\n') --taker->size;
  taker->text[taker->size] = 0;
  if (taker->unwind) taker->unwind(taker->unwind_to);
  longjmp(taker->resume, 1);
}

static void mdk_abort_coded_report(unsigned long long site,
                            const struct mdk_source_location *source, const char *code,
                            const char *pre, const char *bytes, size_t blen,
                            const char *post);

static __attribute__((cold)) void mdk_abort_coded_source(unsigned long long site,
                            const struct mdk_source_location *source, const char *code,
                            const char *pre, const char *bytes, size_t blen,
                            const char *post) {
  if (mdk_active_recover) mdk_recover_taking = 1;
  mdk_abort_coded_report(site, source, code, pre, bytes, blen, post);
  mdk_recover_resume();
}

static void mdk_abort_coded_report(unsigned long long site,
                            const struct mdk_source_location *source, const char *code,
                            const char *pre, const char *bytes, size_t blen,
                            const char *post) {
  char *tmpl = mdk_take_abort_slot(&mdk_abort_tmpl);
  char *note = mdk_take_abort_slot(&mdk_abort_note);
  struct mdk_abort_scope *scope = mdk_active_abort_scope;
  struct mdk_abort_message message = {code, pre, bytes, post, blen};
  if (scope) {
    mdk_active_abort_scope = NULL;
    atomic_signal_fence(memory_order_seq_cst);
    scope->render(scope, site, source, &message);
    mdk_abort_write("\n", 1);
    return;
  }
  if (tmpl) {
    mdk_abort_write_message(tmpl, tmpl + strlen(tmpl), &message);
    mdk_abort_write("\n", 1);
    return;
  }
  if (source) mdk_abort_put_source(source);
  else mdk_abort_put_site(site);
  mdk_abort_write("runtime error [", 15);
  mdk_abort_write(code, strlen(code));
  mdk_abort_write("]: ", 3);
  mdk_abort_write(pre, strlen(pre));
  if (bytes) mdk_abort_write(bytes, blen);
  if (post) mdk_abort_write(post, strlen(post));
  mdk_abort_write("\n", 1);
  mdk_abort_write_note(note);
}

static void mdk_abort_coded(unsigned long long site, const char *code,
                            const char *pre, const char *bytes, size_t blen,
                            const char *post) {
  mdk_abort_coded_source(site, NULL, code, pre, bytes, blen, post);
}

/* A pre-formatted line under `--json` is already the whole envelope, so only a
 * note follows it. */
static void mdk_abort_verbatim(const char *bytes, size_t blen) {
  mdk_take_abort_slot(&mdk_abort_tmpl);
  char *note = mdk_take_abort_slot(&mdk_abort_note);
  if (mdk_active_recover) mdk_recover_taking = 1;
  mdk_abort_write(bytes, blen);
  mdk_abort_write("\n", 1);
  mdk_abort_write_note(note);
  mdk_recover_resume();
}

/* The `_at` twins are defined below; each plain entry calls its twin with site 0. */
noreturn void mdk_div_zero_at(unsigned long long site);
noreturn void mdk_mod_zero_at(unsigned long long site);
noreturn void mdk_int_overflow_at(long long op, long long a, long long b,
                                  unsigned long long site);
noreturn void mdk_nonexhaustive_match_at(unsigned long long site);
noreturn void mdk_let_refute_at(unsigned long long site);
noreturn void mdk_variant_update_miss_at(long long w, unsigned long long site);
noreturn void mdk_oob_at_at(long long idx, unsigned long long site);
noreturn void mdk_panic_at(long long w, unsigned long long site);

noreturn void mdk_oob(void) {
  mdk_flush_run_stdout_on_abort();
  mdk_abort_coded(0, "E-INDEX-OOB", "index out of bounds", 0, 0, 0);
  exit(1);
}

/* Out-of-range access raised by a container's own Index/IndexMut impl that already
 * knows what it wants to say (`indexError : String -> a`), as opposed to mdk_oob_at
 * below, which is handed a bare index and does the wording here.  A container keyed
 * by something other than an Int -- a map, a set -- has no number to interpolate, so
 * the message has to travel.
 *
 * `w` is a tagged pointer to a Medaka string cell, the same rep mdk_panic reads: byte
 * length in word 1, bytes at +24.  Unlike mdk_panic there is no 0x01-sentinel branch,
 * because no caller here hands over a pre-formatted diagnostic -- every one passes
 * plain prose, so the coded banner is unconditional. */
noreturn void mdk_oob_msg_at(long long w, unsigned long long site) {
  mdk_flush_run_stdout_on_abort();
  const char *cell = (const char *)w;
  long long byte_len = ((const long long *)cell)[1];
  struct mdk_source_location inherited;
  mdk_abort_coded_source(site, call_source(site, NULL, &inherited), "E-INDEX-OOB", "", cell + 24, (size_t)byte_len, 0);
  exit(1);
}

noreturn void mdk_oob_msg(long long w) { mdk_oob_msg_at(w, 0); }

/* Out-of-range `arr[i]` / `arr[i] := v` raised by a container's OWN Index/IndexMut
 * impl, carrying the offending index (#1787).  `idx` is a RAW (already >>1-untagged)
 * i64, matching mdk_slice_oob's convention.
 *
 * Why this exists rather than letting the impl interpolate its own message and pass
 * it to mdk_oob: mdk_oob takes no argument, so the message the impl built was
 * evaluated and DISCARDED on native -- `run` printed "index 7 out of bounds" while a
 * built binary printed "index out of bounds" for the same program.  The dead
 * interpolation was not free: it cost ~10 points of LLVM inline cost, which put
 * `index`/`setIndex` at 235 against a threshold of 225 and stopped them being inlined
 * into hot loops, making `arr[i] := v` ~15% slower than the `Array.set` function it
 * desugars to.  Formatting here fixes both: the engines agree, and the impl's cold
 * branch is one call. */
noreturn void mdk_oob_at(long long idx) { mdk_oob_at_at(idx, 0); }

/* Out-of-range `arr.[lo..hi]` / `arr.[lo..=hi]` (#550).  The emitted slice used to
 * allocate `end - lo` slots and copy `a[lo + i]` with NO bounds check, so an
 * over-range slice READ OFF THE END OF THE HEAP and surfaced whatever it found —
 * including live pointers — as ordinary Ints, at exit 0.  `run` raised E-SLICE-OOB
 * all along (sliceArray, compiler/eval/eval.mdk); only the native path was unchecked.
 *
 * `lo`/`hi_incl` are RAW (already >>1-untagged) i64s, and `hi_incl` is the INCLUSIVE
 * upper bound (end - 1).  The text has the exclusive bound, as `..` reads in a
 * program and as the interpreter prints it: one past the last Int for `..=` it.  Unlike mdk_oob (whose message carries no
 * number, so it needs no args) exact parity with `run` is cheap here: this is an abort
 * path, so the two extra argument words cost nothing on the hot path. */
noreturn void mdk_slice_oob_at(long long lo, long long hi_incl, unsigned long long site) {
  mdk_flush_run_stdout_on_abort();
  struct mdk_abort_buf a = MDK_ABORT_BUF_INIT;
  mdk_abuf_str(&a, "slice [");
  mdk_abuf_int(&a, lo);
  mdk_abuf_str(&a, "..");
  mdk_abuf_int(&a, hi_incl + 1);
  mdk_abuf_str(&a, "] out of bounds");
  struct mdk_source_location inherited;
  mdk_abort_coded_source(site, call_source(site, NULL, &inherited), "E-SLICE-OOB", a.b, 0, 0, 0);
  exit(1);
}

noreturn void mdk_slice_oob(long long lo, long long hi_incl) { mdk_slice_oob_at(lo, hi_incl, 0); }

/* Around every libc call on stdout; defined with the rest of the output code. */
static inline void mdk_stdout_enter(void);
static inline void mdk_stdout_leave(void);

/* Print an Int.  Matches the tree-walker oracle: Eval.pp_value (VInt n) =
 * string_of_int n, then eval_probe adds a trailing newline. */
void mdk_print_int(long long v) {
  mdk_stdout_enter();
  printf("%lld\n", v);
  mdk_stdout_leave();
}

/* Print a Bool for the VALUE-MAIN auto-print (emitPrint LTBool -> the sole caller;
 * llvm_emit.mdk's `if mainIsUnit e mty then () else emitPrint e mv mty`).
 *
 * Renders the CONSTRUCTOR names `True`/`False` — Medaka's own `impl Display Bool`
 * (stdlib/core.mdk: `display True = "True"`).  That is the contract a SHIPPING
 * binary produces: `medaka build` runs the composite-main auto-print wrap
 * (compiler/driver/main_autoprint.mdk), which rewrites `main = <e>` into
 * `main = println <e>`, so a Bool value-main renders through `display`.  The WasmGC
 * backend's peer ($mdk_print_bool in compiler/backend/wasm_preamble.mdk) already
 * writes "True"/"False", with a comment saying it MUST agree with native's
 * println/display — this function was the last holdout.
 *
 * It previously printed OCaml's `string_of_bool` ("true"/"false") to match the
 * OCaml oracle's Eval.pp_value.  That oracle was REMOVED 2026-06-26, so the
 * lowercase rendering survived only in the PRELUDE-FREE emit probes
 * (test/bin/llvm_emit_main), where no `println` is in scope and the wrap cannot
 * fire.  That is why test/diff_compiler_llvm.sh was grading a rendering no
 * `medaka build` binary can ever emit. */
void mdk_print_bool(long long v) {
  mdk_stdout_enter();
  printf(v ? "True\n" : "False\n");
  mdk_stdout_leave();
}

/* Render the canonical Medaka float lexeme into `out` (needs >= 32 bytes).
 *
 * DECIDED 2026-06-15 / REVISED 2026-07-15 (issue #57): SHORTEST-ROUND-TRIP.  The
 * lexeme is the fewest significant digits that `strtod` reads back to the
 * bit-identical double — so `debug (0.1 + 0.2)` renders "0.30000000000000004",
 * not the old "%.12g" truncation "0.3".  Digits come from `%.*e` at the smallest
 * precision whose round-trip is bit-exact (compared as uint64 bit patterns, not
 * `double ==`, so a NaN can never spuriously match).  A power of two needs one more
 * try at each precision, `mdk_float_power_of_two_up`.
 *
 * The EXPONENT THRESHOLD is unchanged from the historical "%.12g" rule
 * (scientific iff decimal exponent < -4 or >= 12), so whole/round values still
 * print "N.0" (100.0, not "1e+02") and only values that genuinely need >12 sig
 * digits move.  Scientific form is lowercase 'e' + sign + 2-digit-padded exponent
 * (e.g. "1e-07", "1e+20"), which the post-#51 lexer reads back.  The ".0" append
 * rule tags a bare-integer lexeme (no '.'/'e').  inf/nan pass through untouched
 * ("inf"/"-inf"/"nan"), never the loop.  This helper is the SINGLE source of truth
 * shared by mdk_print_float (bare-Float auto-print) and mdk_float_to_string (the
 * floatToString extern) — they MUST stay byte-identical, and both mirror the JS
 * host copies in test/wasm/run.js and playground/worker.js. */
/* The double below a power of two is half as far away as the one above it, so the
 * decimal nearest to it at some precision can lie below it and read back as another
 * double while the next decimal up reads back as `d`: 2^544 is
 * 5.758609657015292e+163, and `%.15e` writes ...291e+163.  Moves the digits of
 * `sci`, which is `d` as `%.*e` writes it with `p` digits, one unit away from zero. */
static void mdk_float_power_of_two_up(char *sci, size_t cap, int p) {
  const char *s = sci;
  int neg = *s == '-';
  long long digits = 0, limit = 1;
  for (s += neg; *s != 'e'; s++) if (*s != '.') digits = digits * 10 + (*s - '0');
  int exp = atoi(s + 1);
  for (int i = 0; i < p; i++) limit *= 10;
  if (++digits == limit) { digits = limit / 10; exp++; }
  char text[24];
  snprintf(text, sizeof text, "%lld", digits);
  snprintf(sci, cap, "%s%c%s%se%+03d", neg ? "-" : "", text[0], p > 1 ? "." : "",
           text + 1, exp);
}

static int mdk_same_double(const char *text, double d) {
  double back = strtod(text, NULL);
  return memcmp(&back, &d, 8) == 0;
}

static void mdk_float_lexeme(double d, char *out) {
  if (isnan(d)) { strcpy(out, "nan"); return; }
  if (isinf(d)) { strcpy(out, d < 0 ? "-inf" : "inf"); return; }
  if (d == 0.0) { strcpy(out, (1.0 / d < 0) ? "-0.0" : "0.0"); return; }

  /* shortest significant-digit count: %.*e with precision p-1 == p sig digits. */
  char sci[64];
  int p, binexp;
  int power_of_two = fabs(frexp(d, &binexp)) == 0.5;
  for (p = 1; p <= 17; p++) {
    snprintf(sci, sizeof sci, "%.*e", p - 1, d);
    if (mdk_same_double(sci, d)) break;
    if (power_of_two) {
      mdk_float_power_of_two_up(sci, sizeof sci, p);
      if (mdk_same_double(sci, d)) break;
    }
  }
  if (p > 17) snprintf(sci, sizeof sci, "%.*e", 16, d);

  /* parse sci = [-]d[.ddd]e(+|-)XX into sign, digit string, decimal exponent. */
  const char *s = sci;
  int neg = 0;
  if (*s == '-') { neg = 1; s++; }
  char digits[40];
  int nd = 0;
  digits[nd++] = *s++;                 /* leading significant digit */
  if (*s == '.') { s++; while (*s != 'e' && *s != 'E') digits[nd++] = *s++; }
  int exp = atoi(s + 1);               /* s points at 'e' */
  digits[nd] = '\0';
  while (nd > 1 && digits[nd - 1] == '0') digits[--nd] = '\0';  /* trim (defensive) */

  char body[80];
  if (exp < -4 || exp >= 12) {
    char mant[48];
    if (nd == 1) { mant[0] = digits[0]; mant[1] = '\0'; }
    else { mant[0] = digits[0]; mant[1] = '.'; strcpy(mant + 2, digits + 1); }
    snprintf(body, sizeof body, "%se%c%02d", mant, exp < 0 ? '-' : '+',
             exp < 0 ? -exp : exp);
  } else {
    int pp = exp + 1;                  /* digits before the decimal point */
    if (pp <= 0) {
      char z[24];
      int i;
      for (i = 0; i < -pp; i++) z[i] = '0';
      z[i] = '\0';
      snprintf(body, sizeof body, "0.%s%s", z, digits);
    } else if (pp >= nd) {
      char z[24];
      int i;
      for (i = 0; i < pp - nd; i++) z[i] = '0';
      z[i] = '\0';
      snprintf(body, sizeof body, "%s%s", digits, z);
    } else {
      char head[40];
      memcpy(head, digits, (size_t)pp);
      head[pp] = '\0';
      snprintf(body, sizeof body, "%s.%s", head, digits + pp);
    }
  }

  char full[96];
  if (neg) snprintf(full, sizeof full, "-%s", body);
  else     snprintf(full, sizeof full, "%s", body);
  if (!strpbrk(full, ".eEni")) strcat(full, ".0");  /* bare-int lexeme -> N.0 */
  strcpy(out, full);
}

/* Print a bare Float (the auto-print sink) via the shared canonical lexeme. */
void mdk_print_float(double d) {
  char buf[96];
  mdk_float_lexeme(d, buf);
  mdk_stdout_enter();
  printf("%s\n", buf);
  mdk_stdout_leave();
}

/* ── Strings (native extern catalog, slice 1) ────────────────────────────────
 * STRING REPRESENTATION — LOCKED 2026-06-07 (RUNTIME-DESIGN.md §4 / §7 decision
 * 2): UTF-8 bytes + a CACHED codepoint count, boxed as one GC cell:
 *
 *   offset  0:  i64 header     layout id (MDK_STR_TAG; not yet tag-tested — no
 *                              String match heads in this slice)
 *   offset  8:  i64 byte_len   number of UTF-8 bytes (raw / untagged)
 *   offset 16:  i64 cp_count   cached codepoint count  ->  stringLength is O(1)
 *   offset 24:  byte_len bytes of UTF-8, then a NUL (for cheap C interop)
 *
 * Caching cp_count is the choice §4 calls for (Medaka is codepoint-aware): it
 * makes `stringLength` INTRINSIC (a header read) rather than an O(n) scan — see
 * the §5 (rep)-row reconciliation in RUNTIME-DESIGN.md.  The cell rides the same
 * one-word-header boxed-pointer discipline (§8.1 / §8.4) as every other heap
 * value, so it is GC-managed for free under Boehm: the value word is an aligned
 * pointer (low bit 0) Boehm tracks, and the inline bytes are scanned harmlessly.
 *
 * Per §2a, every extern that RETURNS a Medaka String allocates it here, through
 * mdk_alloc, with this exact layout — it never hands back a
 * native-owned buffer.  mdk_int_to_string is the first such extern. */


/* BYTEBLOCK REPRESENTATION — the packed byte buffer behind the `ByteBlock`
 * builtin (stdlib/runtime.mdk, "Byte blocks"), boxed as one GC cell:
 *
 *   offset  0:  i64 header     MDK_BYTEBLOCK_TAG
 *   offset  8:  i64 count      number of bytes (raw / untagged)
 *   offset 16:  count bytes, padded up to a whole word
 *
 * The header sits at offset 0, unlike the array cell, whose word 0 is its raw
 * element count -- so a length-1 array is indistinguishable from a String cell
 * and a byte block must not be given that shape.  The value is a composite in
 * the reserved type-id range (slot 4; see MDK_TAG in runtime/medaka_abi.h and
 * `reservedTag` in compiler/backend/llvm_emit.mdk), which no user constructor
 * tag and no other cell header can reach.  The generated ABI header defines the tag and pins the formula.
 *
 * The payload holds no pointers and the two header words are integers, so the
 * cell is allocated pointer-free through mdk_alloc_atomic, exactly as a String
 * cell is; mdk_alloc_atomic does not zero, so mdk_byteblock_alloc memsets. */


/* U64 REPRESENTATION — the boxed 64-bit unsigned integer behind the `U64`
 * builtin (docs/design/INTEGER-TYPES-DESIGN.md section 6.2), Float's cell shape:
 *
 *   offset  0:  i64 header     MDK_U64_TAG
 *   offset  8:  u64 payload    the value, all 64 bits
 *
 * The header is reserved type-id 5 (`u64CellTag` in
 * compiler/backend/llvm_emit.mdk), pinned to MDK_TAG(5, 0) in the ABI header.  The cell holds no pointers, so it is allocated through
 * mdk_alloc_atomic; a literal is a private constant cell the emitter lays out
 * the same way, so nothing may write through a U64 word.  The type-lost
 * discriminators below (mdk_value_eq, mdk_value_cmp_raw, mdk_value_lt/le/gt/ge,
 * mdk_num_*, mdk_print_num) order and compute on the unsigned payload. */


static int mdk_is_u64(long long w) {
  return MDK_IS_CELL_WORD(w) && ((const long long *)w)[0] == MDK_U64_TAG;
}

static unsigned long long mdk_u64_payload(long long w) {
  return ((const unsigned long long *)w)[1];
}

static long long mdk_box_u64(unsigned long long x) {
  long long *c = (long long *)mdk_alloc_atomic(16);
  c[0] = MDK_U64_TAG;
  ((unsigned long long *)c)[1] = x;
  return (long long)c;
}

/* The auto-print sink for a `U64` result: the decimal value, as the
 * interpreter's `ppValue (VU64 …)` renders it. */
void mdk_print_u64(long long w) {
  mdk_stdout_enter();
  printf("%llu\n", mdk_u64_payload(w));
  mdk_stdout_leave();
}

/* I64 REPRESENTATION — the boxed 64-bit signed integer behind the `I64` builtin:
 * U64's cell shape and payload, the 64 bits read in two's complement, under a
 * header of its own (reserved type-id 6, `i64CellTag` in
 * compiler/backend/llvm_emit.mdk, pinned to MDK_TAG(6, 0) in the ABI header).  The distinct
 * header is what lets the type-lost discriminators order, divide and print an
 * I64 signed where a U64 is unsigned. */


static int mdk_is_i64(long long w) {
  return MDK_IS_CELL_WORD(w) && ((const long long *)w)[0] == MDK_I64_TAG;
}

static long long mdk_i64_payload(long long w) {
  return ((const long long *)w)[1];
}

static long long mdk_box_i64(long long x) {
  long long *c = (long long *)mdk_alloc_atomic(16);
  c[0] = MDK_I64_TAG;
  c[1] = x;
  return (long long)c;
}

/* `/` and `%` at I64: truncating, as C's, with `minBound / -1` wrapping to
 * minBound and `minBound % -1` giving 0 (C's own quotient there is undefined). */
static long long mdk_i64_div(long long a, long long b) {
  return b == -1 ? (long long)(0ULL - (unsigned long long)a) : a / b;
}

static long long mdk_i64_mod(long long a, long long b) {
  return b == -1 ? 0 : a % b;
}

/* The auto-print sink for an `I64` result: the signed decimal value. */
void mdk_print_i64(long long w) {
  mdk_stdout_enter();
  printf("%lld\n", mdk_i64_payload(w));
  mdk_stdout_leave();
}

/* Byte-block content discriminators, used by mdk_value_eq / mdk_value_cmp_raw /
 * mdk_append below; defined with the rest of the byte-block family, beside the
 * array leaf helpers it mirrors. */
static int mdk_is_byteblock(long long w);
static long long mdk_byteblock_cmp_bytes(long long a, long long b);
noreturn static void mdk_byteblock_append_unsupported(void);

/* mdk_append's fail-closed arm: a left operand that is neither String, byte block,
 * Nil nor Cons must not be walked as a Cons chain.  Both read the reserved ADT tags
 * MDK_TAG_CONS/MDK_TAG_NIL, defined in the ABI header. */
static int mdk_is_list_word(long long w);
noreturn static void mdk_append_unsupported(void);

/* Count UTF-8 codepoints in the first `n` bytes of `p`: every byte that is not a
 * 0b10xxxxxx continuation byte starts a new codepoint.  Exact only on
 * well-formed UTF-8, which every String cell holds: bytes from outside the
 * program reach a cell only through mdk_str_lossy or a validating producer. */
static long long mdk_utf8_cp_count(const char *p, long long n) {
  long long c = 0, i = 0;
  /* Eight bytes at a time.  A continuation byte has bit 7 set and bit 6 clear, so
   * `w & ~(w << 1)` keeps bit 7 of exactly those lanes; the multiply sums the
   * one-bit lane flags into the top byte (a partial sum never exceeds 8). */
  for (; i + 8 <= n; i += 8) {
    uint64_t w;
    memcpy(&w, p + i, 8);
    uint64_t cont = (w & ~(w << 1)) & 0x8080808080808080ULL;
    c += 8 - (long long)(((cont >> 7) * 0x0101010101010101ULL) >> 56);
  }
  for (; i < n; i++)
    if (((unsigned char)p[i] & 0xC0) != 0x80) c++;
  return c;
}

/* The byte length (1..4) of the well-formed UTF-8 sequence starting at p[i],
 * or the negated length of its maximal ill-formed subpart: the bytes accepted
 * before the sequence failed, or 1 when it failed on its lead.  `C0`/`C1` and
 * `F5` upwards are not leads; an `E0`/`F0` lead bounds its second byte below
 * (overlong), `ED` above (surrogate) and `F4` above (past U+10FFFF).  The same
 * rule, subpart for subpart, as `utf8StepAt` in stdlib/bytes.mdk and
 * `$mdk_utf8_step` in compiler/backend/wasm_preamble.mdk. */
static int mdk_utf8_step(const unsigned char *p, size_t i, size_t n) {
  unsigned char b0 = p[i];
  if (b0 <= 0x7F) return 1;
  if (b0 >= 0xC2 && b0 <= 0xDF)
    return (i + 1 < n && (p[i + 1] & 0xC0) == 0x80) ? 2 : -1;
  if (b0 >= 0xE0 && b0 <= 0xF4) {
    int wide = b0 >= 0xF0;
    unsigned char lo = (b0 == 0xE0) ? 0xA0 : (b0 == 0xF0) ? 0x90 : 0x80;
    unsigned char hi = (b0 == 0xED) ? 0x9F : (b0 == 0xF4) ? 0x8F : 0xBF;
    if (i + 1 >= n || p[i + 1] < lo || p[i + 1] > hi) return -1;
    if (i + 2 >= n || (p[i + 2] & 0xC0) != 0x80) return -2;
    if (!wide) return 3;
    if (i + 3 >= n || (p[i + 3] & 0xC0) != 0x80) return -3;
    return 4;
  }
  return -1;
}

/* The codepoint count of p[0..n) when it is well-formed UTF-8, else -1.  Eight
 * ASCII bytes at a time until the first non-ASCII byte, so the common input
 * costs about one load and one test per word. */
static long long mdk_utf8_valid_count(const char *s, size_t n) {
  const unsigned char *p = (const unsigned char *)s;
  size_t i = 0;
  long long c = 0;
  while (i < n) {
    if (i + 8 <= n) {
      uint64_t w;
      memcpy(&w, p + i, 8);
      if ((w & 0x8080808080808080ULL) == 0) { i += 8; c += 8; continue; }
    }
    if (p[i] < 0x80) { i++; c++; continue; }
    int st = mdk_utf8_step(p, i, n);
    if (st < 0) return -1;
    i += (size_t)st;
    c++;
  }
  return c;
}

/* Validate one complete byte range as canonical UTF-8 encoding Unicode scalar
 * values: the trust-boundary check for bytes supplied by foreign C code. */
static int mdk_utf8_is_valid(const char *p, size_t n) {
  return mdk_utf8_valid_count(p, n) >= 0;
}

/* A String cell holding `byte_len` bytes whose codepoint count the caller
 * already knows.  The bytes must be well-formed UTF-8. */
static long long mdk_str_cell(const char *bytes, long long byte_len,
                              long long cp_count) {
  char *cell = (char *)mdk_alloc_atomic(24 + byte_len + 1);
  ((long long *)cell)[0] = MDK_STR_TAG;
  ((long long *)cell)[1] = byte_len;
  ((long long *)cell)[2] = cp_count;
  memcpy(cell + 24, bytes, (size_t)byte_len);
  cell[24 + byte_len] = '\0';
  return (long long)cell;
}

/* Build a boxed String cell from `byte_len` bytes of well-formed UTF-8 that the
 * runtime or the program itself produced (a literal, a rendered number, a
 * slice of an existing String); return the value word (cell pointer as i64,
 * low bit 0).  Bytes from outside the program go through mdk_str_lossy. */
long long mdk_str_lit(const char *bytes, long long byte_len) {
  return mdk_str_cell(bytes, byte_len, mdk_utf8_cp_count(bytes, byte_len));
}

/* A String cell from bytes of unknown provenance: verbatim when they are
 * well-formed UTF-8, otherwise with one U+FFFD (`EF BF BD`) substituted for
 * each maximal ill-formed subpart, exactly as `bytes.decodeUtf8Lossy` does.
 * Every producer that turns outside bytes into a String routes through here or
 * validates them itself. */
static long long mdk_str_lossy(const char *bytes, long long byte_len) {
  long long valid = mdk_utf8_valid_count(bytes, (size_t)byte_len);
  if (valid >= 0) return mdk_str_cell(bytes, byte_len, valid);
  const unsigned char *p = (const unsigned char *)bytes;
  size_t n = (size_t)byte_len, out = 0;
  for (size_t i = 0; i < n;) {
    int st = mdk_utf8_step(p, i, n);
    if (st > 0) { out += (size_t)st; i += (size_t)st; }
    else { out += 3; i += (size_t)-st; }
  }
  char *cell = (char *)mdk_alloc_atomic(24 + out + 1);
  char *dst = cell + 24;
  size_t j = 0;
  long long cps = 0;
  for (size_t i = 0; i < n; cps++) {
    int st = mdk_utf8_step(p, i, n);
    if (st > 0) {
      memcpy(dst + j, p + i, (size_t)st);
      j += (size_t)st; i += (size_t)st;
    } else {
      dst[j] = (char)0xEF; dst[j + 1] = (char)0xBF; dst[j + 2] = (char)0xBD;
      j += 3; i += (size_t)-st;
    }
  }
  ((long long *)cell)[0] = MDK_STR_TAG;
  ((long long *)cell)[1] = (long long)out;
  ((long long *)cell)[2] = cps;
  dst[out] = '\0';
  return (long long)cell;
}


/* Polymorphic `==`/`!=` for operands whose static LTy the emitter could not
 * recover (both default to LTInt — e.g. a `feq a b = a == b` over inferred-Float
 * params, or two String-typed params whose only use is `n == name`).
 * Discriminates at run time on the low bit / header tag, the EXACT peer of
 * mdk_value_cmp_raw's Ord discriminator (they MUST stay in lockstep):
 *   - boxed String cell (even pointer, header == MDK_STR_TAG) -> byte compare;
 *   - boxed Float cell  (even pointer, header == 2)           -> double compare
 *     (issue #181: without this arm two independently-boxed floats compared as
 *     value words — i.e. by POINTER — so `feq 0.5 0.5` was False in native);
 *   - otherwise (tagged immediates — Int/Bool/Char, nullary-ctor words) compares
 *     by value word.  Well-typed operands share a type, so testing the LEFT
 *     operand suffices (matching mdk_value_cmp_raw).  Returns a TAGGED Bool
 *     (3 = True, 1 = False), matching mdk_string_eq.  `da == db` gives IEEE
 *     semantics (NaN != NaN, -0.0 == 0.0), matching the inline `fcmp oeq` path. */
long long mdk_value_eq(long long a, long long b) {
  int a_str = MDK_IS_CELL_WORD(a) && ((const long long *)a)[0] == MDK_STR_TAG;
  int b_str = MDK_IS_CELL_WORD(b) && ((const long long *)b)[0] == MDK_STR_TAG;
  if (a_str && b_str) return mdk_string_eq(a, b);
  /* A byte block compares by CONTENT, matching the interpreter's
   * `valueEq (VByteBlock …)`; the word compare below would compare heap
   * addresses, so the engines would disagree on every pair of distinct cells
   * holding the same bytes. */
  if (mdk_is_byteblock(a) && mdk_is_byteblock(b))
    return mdk_byteblock_cmp_bytes(a, b) == 0 ? 3 : 1;
  /* A U64 compares by payload: two cells holding one value are distinct
   * addresses. */
  if (mdk_is_u64(a)) return mdk_u64_payload(a) == mdk_u64_payload(b) ? 3 : 1;
  if (mdk_is_i64(a)) return mdk_i64_payload(a) == mdk_i64_payload(b) ? 3 : 1;
  int a_flt = MDK_IS_CELL_WORD(a) && ((const long long *)a)[0] == MDK_FLOAT_TAG;
  if (a_flt) {
    double da = ((const double *)a)[1], db = ((const double *)b)[1];
    return da == db ? 3 : 1;
  }
  return a == b ? 3 : 1;
}

/* Print a String RAW (no quoting).  Matches Eval.pp_value (VString s) = s, then
 * the oracle's trailing newline (eval_probe / compiler ppValue). */
void mdk_print_str(long long w) {
  const char *cell = (const char *)w;
  long long byte_len = ((const long long *)cell)[1];
  mdk_stdout_enter();
  fwrite(cell + 24, 1, (size_t)byte_len, stdout);
  putchar('\n');
  mdk_stdout_leave();
}

/* intToString : Int -> String  (LEAF, RUNTIME-DESIGN.md §5).  The argument is a
 * TAGGED immediate int word; untag (arithmetic shift) and render decimal to match
 * OCaml string_of_int.  The rendering is ASCII, so every codepoint is one byte and
 * the cell's cp_count is its byte length: the cell is allocated once and the digits
 * are written straight into it, with no scratch buffer, copy or rescan.  The
 * magnitude is taken in unsigned space so LLONG_MIN is exact. */
long long mdk_int_to_string(long long tagged) {
  long long n = tagged >> 1;
  unsigned long long u = n < 0 ? 0ULL - (unsigned long long)n : (unsigned long long)n;
  /* Digit count by power-of-ten comparison; u <= 2^63 < 10^19, so p never wraps. */
  long long digits = 1;
  for (unsigned long long p = 10; u >= p; p *= 10) digits++;
  long long len = digits + (n < 0 ? 1 : 0);
  char *cell = (char *)mdk_alloc_atomic(24 + len + 1);
  ((long long *)cell)[0] = MDK_STR_TAG;
  ((long long *)cell)[1] = len;
  ((long long *)cell)[2] = len;
  char *p = cell + 24 + len;
  do {
    *--p = (char)('0' + u % 10);
    u /= 10;
  } while (u != 0);
  if (n < 0) *--p = '-';
  cell[24 + len] = '\0';
  return (long long)cell;
}

/* floatToString: the lexeme is ASCII (digits, '.', '-', 'e', '+', "inf"/"nan"),
 * so its codepoint count is its byte length, as in mdk_int_to_string. */
long long mdk_float_to_string(double d) {
  char buf[96];
  mdk_float_lexeme(d, buf);   /* shared canonical lexeme (see mdk_float_lexeme) */
  long long len = (long long)strlen(buf);
  return mdk_str_cell(buf, len, len);
}

/* floatToFixed: `digits` places after the point (the wrapper clamps to 0..100),
 * correctly rounded from the exact binary value, ties to even (glibc/Python
 * `%.*f`).  NaN and infinity print as floatToString prints them, decided before
 * snprintf so a negative NaN never yields "-nan".  The longest finite result is
 * 309 integer digits + '.' + 100 fraction digits + sign + NUL. */
long long mdk_float_to_fixed(long long digits, double d) {
  char buf[309 + 1 + 100 + 1 + 1 + 8];
  if (isnan(d) || isinf(d)) {
    mdk_float_lexeme(d, buf);
  } else {
    if (digits < 0) digits = 0;
    if (digits > 100) digits = 100;
    snprintf(buf, sizeof buf, "%.*f", (int)digits, d);
  }
  long long len = (long long)strlen(buf);
  return mdk_str_cell(buf, len, len);
}

/* floatToSignificant: at most `digits` significant digits (the wrapper clamps to
 * 1..100) as C's `%.*g`, correctly rounded from the exact binary value, ties to
 * even; trailing zeros and a bare point are dropped, and the exponent form
 * carries a sign and two digits at least.  NaN and infinity are decided before
 * snprintf, as for floatToFixed.  The longest result is the fixed form of 100
 * digits ("0.000" and 100 digits) or the exponent form of 100 digits, each well
 * under the buffer. */
long long mdk_float_to_significant(long long digits, double d) {
  char buf[160];
  if (isnan(d) || isinf(d)) {
    mdk_float_lexeme(d, buf);
  } else {
    if (digits < 1) digits = 1;
    if (digits > 100) digits = 100;
    snprintf(buf, sizeof buf, "%.*g", (int)digits, d);
  }
  long long len = (long long)strlen(buf);
  return mdk_str_cell(buf, len, len);
}

/* ---------------------------------------------------------------------------
 * STANDARD OUTPUT WHEN THE PROCESS ENDS BY A SIGNAL
 *
 * println and print write through libc's stdout, which is block buffered when
 * it is no terminal.  The abort paths that leave by exit() have the buffer
 * written by libc.  A process that ends by a signal has not: a fault
 * (SIGSEGV, SIGBUS, the exhausted heap) leaves by _exit, and a SIGTERM or
 * SIGINT kills.  There the runtime writes what the buffer holds itself, by
 * write(2), since fflush may not be called from a handler.
 *
 * libc's own record of the buffer says what is still to be written, so no byte is
 * written twice, provided the record is not being changed.  Every libc call
 * the runtime makes on stdout is between mdk_stdout_enter and
 * mdk_stdout_leave, and SIGTERM and SIGINT are acted on only outside them
 * (mdk_signal_end, with the signals below).  A fault is acted on at once: one
 * inside such a call is the stack's end, met on the way into a function.  glibc
 * changes its record once write(2) has answered, so what the record holds then
 * has not been written.  macOS empties its record before it calls write(2), so
 * a fault on the way there finds nothing and that text is lost, never doubled.
 *
 * Foreign C code that prints is not between the two calls, and a signal inside
 * its printf would find the record half changed.  So SIGTERM and SIGINT keep the
 * system's own effect, and nothing is written, in every program not known to be
 * without foreign code (mdk_signal_end_install).
 * ------------------------------------------------------------------------- */
static volatile int mdk_stdout_busy = 0;
/* An ending has taken the unwritten output to write it: nobody else may. */
static volatile int mdk_stdout_taken = 0;
/* The signal that is ending the process, once the thread that writes standard
   output has taken it up; 0 before. */
static atomic_int mdk_stdout_ending = 0;
static void mdk_stdout_end_now(void);

/* Only the thread that writes standard output calls these. */
static inline void mdk_stdout_enter(void) {
  mdk_stdout_busy = mdk_stdout_busy + 1;
  atomic_signal_fence(memory_order_seq_cst);
}
static inline void mdk_stdout_leave(void) {
  atomic_signal_fence(memory_order_seq_cst);
  mdk_stdout_busy = mdk_stdout_busy - 1;
  atomic_signal_fence(memory_order_seq_cst);
  if (__builtin_expect(atomic_load_explicit(&mdk_stdout_ending, memory_order_relaxed), 0)
      && mdk_stdout_busy == 0)
    mdk_stdout_end_now();
}

/* Writes all of the bytes by write(2), for a path that leaves without libc.
   With `wait` a full pipe or a descriptor that does not block is waited for;
   the caller has seen to it that the wait ends. */
static int mdk_stdout_raw(const char *bytes, long long len, int wait) {
  while (len > 0) {
    ssize_t n = write(1, bytes, (size_t)len);
    if (n < 0 && errno == EINTR) continue;
    if (n < 0 && wait && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      struct pollfd ready = {1, POLLOUT, 0};
      poll(&ready, 1, -1);
      continue;
    }
    if (n <= 0) return 0;
    bytes += n;
    len -= n;
  }
  return 1;
}

/* What libc's stdout buffer holds that has not been written. */
static int mdk_stdout_raw_pending(int wait) {
#if defined(__GLIBC__)
  const char *from = stdout->_IO_write_base, *to = stdout->_IO_write_ptr;
#elif defined(__APPLE__)
  const char *from = (const char *)stdout->_bf._base, *to = (const char *)stdout->_p;
  if (!(stdout->_flags & __SWR)) to = from;
#else
  /* Another libc, as musl, keeps its record to itself: on a stop or a fault
     what its buffer holds is not written and is lost. */
  const char *from = NULL, *to = NULL;
#endif
  return !from || to <= from || mdk_stdout_raw(from, to - from, wait);
}

/* The first error a write to standard output met, or 0.  A program whose
   output did not all arrive must not exit 0 (mdk_stdout_report_at_exit). */
static int mdk_stdout_errno = 0;

/* The reader of standard output has gone away (`prog | head`).  Nothing more
   the program prints can arrive, so it ends here, the way a C program ends on
   SIGPIPE and Go ends a program on a broken pipe at descriptor 1: at once,
   with no report, and with the status a shell reads as SIGPIPE (141), so a
   pipeline sees what it sees from any other tool.  The runtime ignores
   SIGPIPE for its sockets and for the pipes of its children, where a closed
   peer is a result the program handles; the disposition is restored for this
   one raise.  A host that holds the signal blocked gets the same status from
   the exit. */
static void mdk_stdout_reader_gone(void) {
  signal(SIGPIPE, SIG_DFL);
  raise(SIGPIPE);
  _exit(128 + SIGPIPE);
}

static void mdk_stdout_note_error(void) {
  int failure = errno ? errno : EIO;
  if (failure == EPIPE) mdk_stdout_reader_gone();
  if (!mdk_stdout_errno) mdk_stdout_errno = failure;
}

/* Standard output is block buffered when it is not a terminal, so a line the
   program printed could reach its reader after something the program did
   later: a line on standard error, a prompt's answer, a pause, a child's own
   output.  The runtime calls this before each of those (a write to standard
   error, a read of standard input, a sleep, a poll, a socket call that can wait,
   the start of a child),
   as C++ ties cout to cin and cerr.  A program that only prints keeps its
   full buffering. */
void mdk_stdout_sync(void) {
  mdk_stdout_enter();
  if (fflush(stdout) != 0) mdk_stdout_note_error();
  mdk_stdout_leave();
}

/* IO-output externs (native extern catalog slice 3).
   mdk_fwrite_str reads the string cell (bytes at offset 24, byte_len at offset 8)
   and writes to the given FILE; appends '\n' iff nl != 0. */
static void mdk_fwrite_str(long long w, FILE *out, int nl) {
  const char *cell = (const char *)w;
  long long byte_len = ((const long long *)cell)[1];
  if (out == stdout) mdk_stdout_enter();
  else mdk_stdout_sync();
  if (fwrite(cell + 24, 1, (size_t)byte_len, out) != (size_t)byte_len && out == stdout)
    mdk_stdout_note_error();
  if (nl && fputc('\n', out) == EOF && out == stdout) mdk_stdout_note_error();
  if (out == stdout) mdk_stdout_leave();
}

/* mdk_byteblock_write_stdout writes a ByteBlock cell's bytes ([i64 tag | i64
   count | count bytes], count at offset 8, bytes at offset 16 -- no
   string-specific fields) straight to stdout, byte-for-byte, no NUL or UTF-8
   assumption. */
void mdk_byteblock_write_stdout(long long bb) {
  mdk_performed_extern("byteBlockWriteStdout", 0);
  const char *cell = (const char *)bb;
  long long n = ((const long long *)cell)[1];
  mdk_stdout_enter();
  if (fwrite(cell + 16, 1, (size_t)n, stdout) != (size_t)n) mdk_stdout_note_error();
  mdk_stdout_leave();
}

/* mdk_byteblock_write_stderr writes a ByteBlock cell's bytes to standard error
   byte-for-byte, the twin of mdk_byteblock_write_stdout.  Standard error is not
   buffered, so the bytes are written at once; what waits in the standard
   output buffer is handed over first (mdk_stdout_sync), as mdk_fwrite_str does
   for mdk_eputstr, so the two streams stay in program order.  A failed or short
   write to standard error is not reported, as for mdk_eputstr.  An empty block
   writes no byte. */
void mdk_byteblock_write_stderr(long long bb) {
  mdk_performed_extern("byteBlockWriteStderr", 0);
  const char *cell = (const char *)bb;
  long long n = ((const long long *)cell)[1];
  mdk_stdout_sync();
  if (n > 0) (void)fwrite(cell + 16, 1, (size_t)n, stderr);
}

void mdk_putstr(long long w)    { mdk_performed_extern("putStr", 0); mdk_fwrite_str(w, stdout, 0); }
void mdk_putstrln(long long w)  { mdk_performed_extern("putStrLn", 0); mdk_fwrite_str(w, stdout, 1); }
void mdk_eputstr(long long w)   { mdk_performed_extern("ePutStr", 0); mdk_fwrite_str(w, stderr, 0); }
void mdk_eputstrln(long long w) { mdk_performed_extern("ePutStrLn", 0); mdk_fwrite_str(w, stderr, 1); }
void mdk_flushstdout(long long w) {
  mdk_performed_extern("flushStdout", 0);
  (void)w;
  mdk_stdout_sync();
}
void mdk_print_unit(void) {
  mdk_stdout_enter();
  printf("()\n");
  mdk_stdout_leave();
}

/* ---------------------------------------------------------------------------
 * "run drops stdout on panic" fix.  `medaka run`'s tree-walking interpreter
 * buffers a program's stdout in an in-language list of chunks (eval.mdk's
 * outputChunks) and only writes it to real stdout via ONE final `putStr` call
 * after `main` returns NORMALLY (medaka_cli.mdk's `runProgramOutput`).
 * Medaka panics are NOT catchable (no exception handling, no unwind), so a
 * panicking program's buffered stdout used to be silently discarded — the
 * printed trace before the crash never reached the terminal, which made the
 * standard "does this ill-typed program actually EXECUTE" probe (`println`
 * a sentinel, then check whether it appears) blind: both `run`'s stdout AND
 * its exit code look identical whether the program ran or not.
 *
 * mdk_stash_run_stdout lets eval.mdk register each printed chunk's raw bytes (a
 * pointer + length into an already-allocated, GC-owned, IMMUTABLE string
 * cell; see the chunk list below) after every print.  mdk_enable_run_stdout_flush is called exactly
 * once, only by the real `medaka run` CLI driver (evalModulesOutputRunFacts /
 * evalModulesOutputAsync) -- never by the pure differential-oracle eval
 * probes, which share this exact source but never call it, so their
 * captured output (many goldens pin an EMPTY capture for a deliberately
 * panicking fixture) is unaffected.  Every abort path below -- mdk_panic,
 * mdk_div_zero, mdk_mod_zero, mdk_nonexhaustive_match, mdk_let_refute,
 * mdk_oob, and the SIGSEGV/SIGBUS fault handler for a genuine stack overflow
 * or fatal signal -- flushes the stash via write(2) before printing its own
 * diagnostic and exiting.  write(2) is async-signal-safe (unlike fflush/
 * fwrite), so the SAME flush function is safe to call from the fault
 * handler too, matching its existing "no allocation, no stdio" discipline.
 *
 * A compiled (non-interpreter) `medaka build` binary never calls
 * mdk_stash_run_stdout or mdk_enable_run_stdout_flush at all (its own
 * mdk_putstr/mdk_putstrln write straight to the real stdio `stdout` stream,
 * which `exit()` -- used by every abort path except the signal handler --
 * already flushes automatically), so the flag stays 0 and every check below
 * is a no-op for it.
 */
/* Set once by `medaka run`'s driver (mdk_enable_run_stdout_flush). */
static volatile int mdk_run_stdout_flush_enabled = 0;

/* The stash is a chunk list, oldest first: each non-empty call appends the
   string's bytes (pointer+length into a GC-owned, immutable cell kept alive by
   eval.mdk's outputChunks).  The empty string clears the list, so the caller
   never stashes an empty chunk; only resetOutput clears.  Appending is
   amortized O(1), so printing stays linear in total output.  The array lives
   in plain malloc memory, which the abort path may read without allocating. */
typedef struct { const char *bytes; long long len; } mdk_run_chunk;
static mdk_run_chunk *volatile mdk_run_chunks = NULL;
static volatile long long mdk_run_chunk_count = 0;
static long long mdk_run_chunk_cap = 0;
/* Set when the array cannot grow: later chunks are then not stashed, so an
   abort flushes a prefix of the output and never skips a chunk in the middle. */
static int mdk_run_chunks_full = 0;

void mdk_enable_run_stdout_flush(long long w) {
  (void)w;
  mdk_run_stdout_flush_enabled = 1;
}

void mdk_stash_run_stdout(long long w) {
  const char *cell = (const char *)w;
  long long byte_len = ((const long long *)cell)[1];
  if (byte_len == 0) {
    mdk_run_chunk_count = 0;
    mdk_run_chunks_full = 0;
    return;
  }
  if (mdk_run_chunks_full) return;
  if (mdk_run_chunk_count == mdk_run_chunk_cap) {
    long long cap = mdk_run_chunk_cap ? mdk_run_chunk_cap * 2 : 256;
    /* A signal's handler reads the list, which realloc may have freed. */
    mdk_stdout_enter();
    mdk_run_chunk *grown = realloc(mdk_run_chunks, (size_t)cap * sizeof *grown);
    if (grown) {
      mdk_run_chunks = grown;
      mdk_run_chunk_cap = cap;
    } else mdk_run_chunks_full = 1;
    mdk_stdout_leave();
    if (!grown) return;
  }
  mdk_run_chunks[mdk_run_chunk_count].bytes = cell + 24;
  mdk_run_chunks[mdk_run_chunk_count].len = byte_len;
  atomic_signal_fence(memory_order_seq_cst);
  mdk_run_chunk_count++;
}

static char *mdk_copy_abort_string(long long w) {
  const char *cell = (const char *)w;
  long long byte_len = ((const long long *)cell)[1];
  if (byte_len == 0) return 0;
  char *copy = malloc((size_t)byte_len + 1);
  if (!copy) return 0;
  memcpy(copy, cell + 24, (size_t)byte_len);
  copy[byte_len] = 0;
  return copy;
}

void mdk_set_abort_report(long long note, long long tmpl) {
  char *new_note = mdk_copy_abort_string(note);
  char *new_tmpl = mdk_copy_abort_string(tmpl);
  char *old_note = mdk_abort_note;
  char *old_tmpl = mdk_abort_tmpl;
  atomic_signal_fence(memory_order_seq_cst);
  mdk_abort_note = new_note;
  mdk_abort_tmpl = new_tmpl;
  atomic_signal_fence(memory_order_seq_cst);
  free(old_note);
  free(old_tmpl);
}

/* Async-signal-safe: only word-sized reads and write(2), no allocation, no
   stdio.  Clears the stash first so a re-entrant abort during the flush
   itself (or a later abort path, e.g. mdk_exit after this already ran)
   can't double-print. */
static void mdk_stdout_raw_run(int wait) {
  if (!mdk_run_stdout_flush_enabled) return;
  mdk_run_chunk *chunks = mdk_run_chunks;
  long long count = mdk_run_chunk_count;
  mdk_run_chunk_count = 0;
  for (long long i = 0; i < count; i++)
    if (!mdk_stdout_raw(chunks[i].bytes, chunks[i].len, wait)) return;
}
static void mdk_flush_run_stdout_on_abort(void) { mdk_stdout_raw_run(0); }

/* All that the program has printed and the process has not written, for an
   ending that libc has no part in.  What libc holds is the older: eval.mdk
   empties its own list whenever it hands text to libc.  It is written once: a
   signal can arrive in the report of a fault, and a fault in a signal's end.
   Async-signal-safe. */
static void mdk_stdout_raw_all(int wait) {
  if (mdk_stdout_taken) return;
  mdk_stdout_taken = 1;
  atomic_signal_fence(memory_order_seq_cst);
  if (mdk_stdout_raw_pending(wait)) mdk_stdout_raw_run(wait);
}

/* What `medaka run` owes standard error when its program ends the process
 * instead of returning: the total row of the `[perf]` table and the `[stage]`
 * counts, which the driver prints itself after a program that returns.
 * mdk_run_end is set between medakaRunStarts and medakaRunEnded. */
static void (*volatile mdk_run_end)(void);
static char *mdk_run_end_lines;
static double mdk_run_end_since;

/* Async-signal-safe, as mdk_flush_run_stdout_on_abort is: a stack overflow and an
 * exhausted heap leave by _exit, which runs no exit handler. */
static void mdk_run_end_fatal(void) {
  void (*report)(void) = mdk_run_end;
  mdk_run_end = NULL;
  if (report) report();
}

/* Boehm calls this from inside its allocator when a request cannot be met, so it
   must not allocate or take a lock: it reports through the write(2)-only abort
   emitter and leaves with _exit. A returned NULL would be dereferenced and
   misreported as a segmentation fault. */
static void *mdk_gc_oom(size_t bytes) {
  struct mdk_abort_buf a = MDK_ABORT_BUF_INIT;
  mdk_abuf_u64(&a, (unsigned long long)bytes);
  mdk_stdout_raw_all(0);
  mdk_abort_coded(0, "E-OUT-OF-MEMORY", "out of memory (could not allocate ", a.b, a.n,
                  " bytes)");
  mdk_run_end_fatal();
  _exit(1);
}

/* While an abort template is armed, stderr must stay one JSON document, and the
   failed size is already in the coded message, so Boehm's own warnings (printed
   as the heap fills) are dropped; otherwise they pass to the previous proc. */
static void mdk_gc_warn(char *msg, GC_word arg) {
  if (mdk_abort_tmpl || mdk_active_abort_scope) return;
  if (mdk_gc_prev_warn) mdk_gc_prev_warn(msg, arg);
}

/* `panic` is BOTH the abort primitive the interpreter's `runtimePanic` uses to
   print an already-formatted, coded+located runtime diagnostic AND the lowering
   of a user's `panic "msg"` in a natively-compiled program.  The two want
   different framing: runtimePanic's string is complete (`f:L:C: runtime error
   [E-CODE]: msg`, or the `--json` envelope) and must print verbatim, whereas a
   raw user message needs the `runtime error [E-PANIC]:` banner so native matches
   the interpreter (loc still blocked on Core-IR-loc).  The interpreter marks its
   pre-formatted strings with a leading 0x01 sentinel byte (eval.mdk's
   runtimePanic); mdk_panic strips that and prints verbatim, else it adds the
   E-PANIC banner.  A user panic message never begins with 0x01. */
noreturn void mdk_panic(long long w) { mdk_panic_at(w, 0); }

/* Integer divide/modulo by zero traps (LLVM emitter guards the divisor before
   the hardware sdiv/srem, whose zero-divisor behaviour is UB → silent garbage +
   exit 0).  Message matches the interpreter's runtimePanic MINUS the source
   location (Core IR carries no loc); nonzero exit. */
noreturn void mdk_div_zero(void) { mdk_div_zero_at(0); }
noreturn void mdk_mod_zero(void) { mdk_mod_zero_at(0); }

/* Int overflow trap.  `Int` arithmetic whose exact result falls outside
   -2^62 .. 2^62 - 1 stops the program; the U types are the wrapping opt-out.
   The emitter checks `+`, `-`, `*`, negation and `/` (only intMinBound / -1
   overflows) with the llvm.s*.with.overflow intrinsics and calls this on the
   cold path with the untagged operands; `op` is 0 `+`, 1 `-`, 2 `*`, 3 `/`,
   4 negation (b unused).  The message matches the interpreter's runtimePanic
   minus the source location: a negative operand is parenthesized. */
noreturn void mdk_int_overflow(long long op, long long a, long long b) {
  mdk_int_overflow_at(op, a, b, 0);
}

/* Non-exhaustive match trap.  A compiled match whose decision tree matches no
   arm previously terminated the block with a bare `unreachable` (LLVM `ud2` →
   SIGTRAP, a silent signal death with no output).  The emitter now calls this
   before the `unreachable`, matching the interpreter's runtimePanic MINUS the
   source location (Core IR carries no loc — a located native trap is a
   follow-on); nonzero exit. */
noreturn void mdk_nonexhaustive_match(void) { mdk_nonexhaustive_match_at(0); }
/* Dict-key-mismatch dispatcher trap (#1958).  A `@mdk_disp_*`/arg-tag dispatch
   chain's fallthrough is reached when the caller's dict/discriminant cell
   carries a key that matches NONE of the emitted arms.  Every fallthrough site
   used to terminate with a bare `unreachable` on the header comment's claim
   "the typechecker proves the dict names a real impl" — that claim was already
   caught false once for a sibling chain (llvm_emit.mdk :5287, #948: a
   method-less cross-module impl produced a dict with no matching arm and the
   bare `unreachable` there was a SIGSEGV on a check-green, eval-correct
   program).  UB at `-O0` (`ud2` -> SIGTRAP) is an optimizer's coin-flip at
   `-O1`/`-O2`; this makes the failure loud and identical across opt levels
   instead.  Matches the interpreter's dispatch-miss shape MINUS the source
   location (Core IR carries no loc); nonzero exit. */
noreturn void mdk_dispatch_no_impl(void) {
  mdk_flush_run_stdout_on_abort();
  mdk_abort_coded(0, "E-DISPATCH-NO-IMPL",
                  "dispatch found no implementation matching the dict key", 0, 0, 0);
  exit(1);
}
/* Arg-tag dispatch reached an arm whose runtime constructor tag is shared by two
   or more DECLARED impls of the interface (#2445).  The receiver's cell tag is the
   head tycon only -- it cannot tell `Pair Int _` from `Pair String _` -- so the
   chain has two arms testing the identical constant and the first one would win
   every receiver silently, at exit 0 (measured `1|1` where the semantics and
   `medaka run` both say `1|2`).

   The emitter used to refuse the whole `medaka build` at COMPILE time on the same
   declaration facts.  That refusal could not be scoped: a program that declares the
   colliding impls but never CONSTRUCTS a receiver at that head is perfectly
   decidable, and the emitter's static view cannot tell it from a program that does
   without a whole-program receiver-reachability analysis.  So the loudness is RETIMED
   to run time here, which scopes it by ACTUAL receiver exactly the way the
   interpreter's `checkArgTagDecidable` guard already is -- only the colliding arms
   carry this trap, everything else in the chain emits its normal call.

   Echoes the interpreter's `E-AMBIGUOUS-DISPATCH` wording MINUS the source location
   and the receiver's type name (Core IR carries no loc, and this trap takes no
   arguments -- same convention as its siblings above); nonzero exit. */
noreturn void mdk_dispatch_ambiguous(void) {
  mdk_flush_run_stdout_on_abort();
  mdk_abort_coded(0, "E-AMBIGUOUS-DISPATCH",
                  "arg-tag dispatch on this receiver is "
                  "undecidable: more than one impl is declared at that type head and the runtime "
                  "tag cannot choose between them", 0, 0, 0);
  exit(1);
}
/* A refutable block-`let` (`let (Some y) = e` with no `else`) whose scrutinee did
   not match the pattern.  The interpreter's blockLet runtimePanics
   "E-LET-REFUTE"; the emitter previously destructured with NO tag check → an OOB
   field load on a mismatching cell → SIGSEGV.  The emitter now tag-checks the
   head ctor and calls this noreturn trap on a miss, matching run's message MINUS
   the source location (Core IR carries no loc); nonzero exit. */
noreturn void mdk_let_refute(void) { mdk_let_refute_at(0); }

/* LOCATED TRAPS.  Each abort above has an `_at` twin taking one more argument,
   the trap's source site packed as (file + 1) << 44 | line << 20 | col (16, 24
   and 20 bits; col 0-based), which prints `file:line:col: ` ahead of the same
   line, as `medaka run` does.  The plain entries are the twins at site 0 and keep
   their signatures: the seed calls them. */

static noreturn void mdk_div_zero_located(unsigned long long site, const struct mdk_source_location *source) {
  mdk_flush_run_stdout_on_abort();
  struct mdk_source_location inherited;
  mdk_abort_coded_source(site, call_source(site, source, &inherited), "E-DIV-ZERO", "division by zero", 0, 0, 0);
  exit(1);
}
noreturn void mdk_div_zero_at(unsigned long long site) {
  mdk_div_zero_located(site, NULL);
}
noreturn void mdk_div_zero_source(const struct mdk_source_location *source) {
  mdk_div_zero_located(0, source);
}
static noreturn void mdk_mod_zero_located(unsigned long long site, const struct mdk_source_location *source) {
  mdk_flush_run_stdout_on_abort();
  struct mdk_source_location inherited;
  mdk_abort_coded_source(site, call_source(site, source, &inherited), "E-MOD-ZERO", "modulo by zero", 0, 0, 0);
  exit(1);
}
noreturn void mdk_mod_zero_at(unsigned long long site) {
  mdk_mod_zero_located(site, NULL);
}
noreturn void mdk_mod_zero_source(const struct mdk_source_location *source) {
  mdk_mod_zero_located(0, source);
}
static noreturn void mdk_int_overflow_located(long long op, long long a, long long b, unsigned long long site, const struct mdk_source_location *source) {
  static const char ops[] = "+-*/";
  struct mdk_abort_buf buf = MDK_ABORT_BUF_INIT;
  if (op == 4) {
    mdk_abuf_str(&buf, "-");
    mdk_abuf_operand(&buf, a);
  } else {
    char opstr[5] = {' ', ops[op & 3], ' ', 0, 0};
    mdk_abuf_operand(&buf, a);
    mdk_abuf_str(&buf, opstr);
    mdk_abuf_operand(&buf, b);
  }
  mdk_abuf_str(&buf, " overflows Int");
  mdk_flush_run_stdout_on_abort();
  struct mdk_source_location inherited;
  mdk_abort_coded_source(site, call_source(site, source, &inherited), "E-INT-OVERFLOW", buf.b, 0, 0, 0);
  exit(1);
}
noreturn void mdk_int_overflow_at(long long op, long long a, long long b, unsigned long long site) {
  mdk_int_overflow_located(op, a, b, site, NULL);
}
noreturn void mdk_int_overflow_source(long long op, long long a, long long b, const struct mdk_source_location *source) {
  mdk_int_overflow_located(op, a, b, 0, source);
}
static noreturn void mdk_nonexhaustive_match_located(unsigned long long site, const struct mdk_source_location *source) {
  mdk_flush_run_stdout_on_abort();
  struct mdk_source_location inherited;
  mdk_abort_coded_source(site, call_source(site, source, &inherited), "E-NONEXHAUSTIVE-MATCH", "non-exhaustive match", 0, 0, 0);
  exit(1);
}
noreturn void mdk_nonexhaustive_match_at(unsigned long long site) {
  mdk_nonexhaustive_match_located(site, NULL);
}
noreturn void mdk_nonexhaustive_match_source(const struct mdk_source_location *source) {
  mdk_nonexhaustive_match_located(0, source);
}
static noreturn void mdk_let_refute_located(unsigned long long site, const struct mdk_source_location *source) {
  mdk_flush_run_stdout_on_abort();
  struct mdk_source_location inherited;
  mdk_abort_coded_source(site, call_source(site, source, &inherited), "E-LET-REFUTE", "let pattern match failed", 0, 0, 0);
  exit(1);
}
noreturn void mdk_let_refute_at(unsigned long long site) {
  mdk_let_refute_located(site, NULL);
}
/* `w` is the Medaka string naming the constructor the update requires. */
static noreturn void mdk_variant_update_miss_located(long long w, unsigned long long site, const struct mdk_source_location *source) {
  const char *cell = (const char *)w;
  long long byte_len = ((const long long *)cell)[1];
  mdk_flush_run_stdout_on_abort();
  struct mdk_source_location inherited;
  mdk_abort_coded_source(site, call_source(site, source, &inherited), "E-VARIANT-UPDATE", "variant update expects a value built by constructor ", cell + 24, (size_t)byte_len, 0);
  exit(1);
}
noreturn void mdk_variant_update_miss_at(long long w, unsigned long long site) {
  mdk_variant_update_miss_located(w, site, NULL);
}
noreturn void mdk_variant_update_miss_source(long long w, const struct mdk_source_location *source) {
  mdk_variant_update_miss_located(w, 0, source);
}
noreturn void mdk_let_refute_source(const struct mdk_source_location *source) {
  mdk_let_refute_located(0, source);
}
static noreturn void mdk_oob_at_located(long long idx, unsigned long long site, const struct mdk_source_location *source) {
  struct mdk_abort_buf buf = MDK_ABORT_BUF_INIT;
  mdk_abuf_str(&buf, "index ");
  mdk_abuf_int(&buf, idx);
  mdk_abuf_str(&buf, " out of bounds");
  mdk_flush_run_stdout_on_abort();
  struct mdk_source_location inherited;
  mdk_abort_coded_source(site, call_source(site, source, &inherited), "E-INDEX-OOB", buf.b, 0, 0, 0);
  exit(1);
}
noreturn void mdk_oob_at_at(long long idx, unsigned long long site) {
  mdk_oob_at_located(idx, site, NULL);
}
noreturn void mdk_oob_at_source(long long idx, const struct mdk_source_location *source) {
  mdk_oob_at_located(idx, 0, source);
}
/* A pre-formatted message (the 0x01 sentinel, see above) already carries its own
   location, so it prints verbatim. */
static noreturn void mdk_panic_located(long long w, unsigned long long site, const struct mdk_source_location *source) {
  const char *cell = (const char *)w;
  long long byte_len = ((const long long *)cell)[1];
  const char *bytes = cell + 24;
  mdk_flush_run_stdout_on_abort();
  if (!mdk_active_abort_scope && byte_len > 0 && bytes[0] == '\x01')
    mdk_abort_verbatim(bytes + 1, (size_t)(byte_len - 1));
  else {
    struct mdk_source_location inherited;
    mdk_abort_coded_source(site, call_source(site, source, &inherited), "E-PANIC", "", bytes, (size_t)byte_len, 0);
  }
  exit(1);
}
noreturn void mdk_panic_at(long long w, unsigned long long site) {
  mdk_panic_located(w, site, NULL);
}
noreturn void mdk_panic_source(long long w, const struct mdk_source_location *source) {
  mdk_panic_located(w, 0, source);
}
/* User `exit n`. Unlike the other abort paths above this carries no diagnostic
   -- it is a silent, coded-free process termination -- but it still needs the
   SAME mdk_flush_run_stdout_on_abort() call they all make: under `medaka run`
   stdout is buffered in the interpreter's outputChunks and normally only printed
   by the CLI driver AFTER `main` returns, so a mid-`main` `exit` call would
   otherwise silently drop everything printed before it (the same class of bug
   as "run drops stdout on panic", just for a clean exit instead of a crash).
   For a compiled `medaka build` binary the call is a no-op (mdk_run_stdout_
   flush_enabled stays 0 there — see the block comment above), and libc's own
   exit() already flushes its real buffered stdout normally, so this is safe on
   both engines without double-printing. */
noreturn void mdk_exit(long long tagged) {
  mdk_flush_run_stdout_on_abort();
  struct mdk_abort_scope *scope = mdk_active_abort_scope;
  if (scope) {
    mdk_active_abort_scope = NULL;
    atomic_signal_fence(memory_order_seq_cst);
    if (*scope->clean) {
      mdk_abort_write(scope->clean, strlen(scope->clean));
      mdk_abort_write("\n", 1);
    }
  }
  exit((int)(tagged >> 1));
}

/* Concatenate a built-in List String (native extern catalog slice 5).
   Nil = odd immediate (low bit 1, stop); Cons = even pointer to [tag | head@8 | tail@16].
   head is a String cell (byte_len@8, cp_count@16, bytes@24).  Pass 1 sums byte_len and
   cp_count of every piece; pass 2 blits the pieces straight into ONE result cell.  The
   cp_count sum is additive for the same reason mdk_string_append's is (see its
   comment): each piece already stores a conforming count.  Empty list (Nil) -> "" cell. */
long long mdk_string_concat(long long list) {
  long long total = 0, cps = 0;
  for (long long w = list; (w & 1) == 0; w = ((const long long *)w)[2]) {
    const long long *s = (const long long *)((const long long *)w)[1];
    total += s[1];
    cps += s[2];
  }
  char *cell = (char *)mdk_alloc_atomic(24 + total + 1);
  ((long long *)cell)[0] = MDK_STR_TAG;
  ((long long *)cell)[1] = total;
  ((long long *)cell)[2] = cps;
  long long off = 0;
  for (long long w = list; (w & 1) == 0; w = ((const long long *)w)[2]) {
    const char *s = (const char *)((const long long *)w)[1];
    long long bl = ((const long long *)s)[1];
    memcpy(cell + 24 + off, s + 24, (size_t)bl);
    off += bl;
  }
  cell[24 + total] = '\0';
  return (long long)cell;
}

/* Append two String cells (++ on String, E2a).
   String cell: [i64 tag | i64 byte_len | i64 cp_count | bytes...].
   Builds the result cell DIRECTLY - one allocation, two blits, no rescan.

   This used to allocate a scratch buffer, blit both spans into it, and hand it to
   mdk_str_lit, which allocated a SECOND cell, memcpy'd the whole thing again, and
   re-counted the codepoints with mdk_utf8_cp_count.  That is 2 allocations, 2x the
   bytes, 2 full copies and one full UTF-8 scan per `++`.  On a hello-world
   `medaka check` mdk_string_append is called 902,342 times and was the #2 symbol in
   the whole process at 9.62% of instructions (callgrind, S-3-check-floor), so the
   redundancy was worth removing on attribution alone.

   PARITY, not an approximation, on both fields the old path recomputed:
     * byte_len is al + bl by construction, exactly as before.
     * cp_count is ADDITIVE.  mdk_utf8_cp_count counts bytes whose top two bits are
       not 0b10 - a per-BYTE predicate with no cross-byte state - so its count over
       the concatenation of two byte spans is always the sum of its counts over each
       span.  Each operand cell already stores a cp_count at word 2, so the sum is
       exactly what a rescan would have returned - PROVIDED every producer of a
       String cell stores a count that agrees with mdk_utf8_cp_count's definition.
       That count is the true codepoint count, and the one mdk_string_to_chars
       and mdk_utf8_cursor_offset walk by, only because every cell holds well-formed
       UTF-8: two well-formed spans concatenate to a well-formed span, and every
       producer of a cell keeps the rule, so the invariant holds by induction:
         - mdk_str_lit, which calls mdk_utf8_cp_count outright, over bytes the
           program or the runtime itself produced;
         - mdk_str_cell / mdk_str_lossy, which validate outside bytes (replacing
           each ill-formed subpart with U+FFFD) and store the counted codepoints;
         - this function, whose result is a sum of two conforming counts;
         - the EMITTER, which mints a String-literal cell as a module-scope constant
           (`@.strc.N`, llvm_emit.mdk `emitLit (LString s)`) with the count computed
           at compile time as `arrayLength (stringToChars s)` - i.e. one per decoded
           codepoint, which for the byte encoding of that same literal is exactly the
           number of non-continuation bytes mdk_utf8_cp_count would count.
       A producer that stores anything else (a UTF-16 unit count, a grapheme count,
       a lazily-filled 0), or that copies outside bytes in without validating them,
       silently breaks this function, without touching it.
   Atomic allocation is retained (the cell is a header plus raw bytes, never a
   pointer), and every byte of it is written here, so GC_malloc_atomic not zeroing is
   irrelevant - matching mdk_str_lit's own contract. */
long long mdk_string_append(long long a, long long b) {
  long long al = ((const long long *)a)[1];
  long long bl = ((const long long *)b)[1];
  long long total = al + bl;
  char *cell = (char *)mdk_alloc_atomic(24 + total + 1);
  ((long long *)cell)[0] = MDK_STR_TAG;
  ((long long *)cell)[1] = total;
  ((long long *)cell)[2] = ((const long long *)a)[2] + ((const long long *)b)[2];
  memcpy(cell + 24,      (const char *)a + 24, (size_t)al);
  memcpy(cell + 24 + al, (const char *)b + 24, (size_t)bl);
  cell[24 + total] = '\0';
  return (long long)cell;
}



/* List index `xs.[i]` (Medaka EIndex on a List receiver).  A List is a chain of
 * Cons cells ([tag@0 | head@8 | tail@16], Nil = odd immediate), NOT an array, so
 * we walk the chain.  Mirrors the interpreter's listNthAt (eval.mdk): `i <= 0`
 * returns the current head (negative index returns the head, NOT a panic);
 * running off the end (hitting Nil) panics via @mdk_oob.  `idx` is a tagged Int
 * (>> 1 to untag).  Returns the stored head word verbatim. */
long long mdk_list_index(long long xs, long long idx) {
  long long i = idx >> 1;
  for (long long w = xs; (w & 1) == 0; w = ((const long long *)w)[2]) {
    if (i <= 0) return ((const long long *)w)[1];
    i--;
  }
  mdk_oob();
  return 0; /* unreachable */
}

/* List slice `xs.[lo..hi]` (Medaka ESlice on a List receiver).  Collects the
 * elements at indices [lo, hi) into a NEW list.  Mirrors the interpreter's
 * listSliceV/listSliceGo (eval.mdk): CLAMPS (no OOB panic) — walks with a running
 * index, keeps heads where lo <= i < hi, stops at hi or end-of-list.  `lo`/`hi`
 * are tagged Ints (>> 1 to untag); the emitter has already applied the inclusive
 * hi+1 adjustment.  Two passes (count then cons back-to-front) so the result is in
 * original order; the result is always Nil-terminated (mdk_nil). */
long long mdk_nil(void);
long long mdk_list_slice(long long xs, long long lo, long long hi) {
  long long l = lo >> 1, h = hi >> 1;
  long long n = 0, i = 0;
  for (long long w = xs; (w & 1) == 0; w = ((const long long *)w)[2], i++) {
    if (i >= h) break;
    if (i >= l) n++;
  }
  if (n == 0) return mdk_nil();
  long long *heads = (long long *)mdk_alloc_private(8 * n);
  long long k = 0;
  i = 0;
  for (long long w = xs; (w & 1) == 0; w = ((const long long *)w)[2], i++) {
    if (i >= h) break;
    if (i >= l) heads[k++] = ((const long long *)w)[1];
  }
  long long acc = mdk_nil();
  for (long long j = n - 1; j >= 0; j--) acc = mdk_cons(heads[j], acc);
  return acc;
}

/* Runtime header-dispatch fallback for `++` (Medaka concat) whose operand
 * static LTy the emitter cannot recover (census-B gap #3 residual: the
 * scanTriple/splitLines string-builders).  Every left operand this arm can
 * legitimately meet is a String or a List, distinguishable at runtime:
 *   Nil immediate                      -> list append
 *   even boxed, header==MDK_STR_TAG    -> String cell   -> string append
 *   even boxed, header==MDK_TAG_CONS   -> Cons cell     -> list append
 * The result VALUE is always correct; the caller's static result LTy only
 * drives downstream instruction/print selection.
 *
 * Anything else FAILS CLOSED.  This helper is untyped, so a typechecker gap that
 * leaves a `++` on a user `Semigroup` type unrouted delivers that type's cell
 * here; walking it as a Cons chain reads an arbitrary field as a tail pointer
 * (#3204: a SIGSEGV where the interpreter panicked).  A byte block is the one
 * such header with its own message, because `stdlib/bytes.mdk`'s `Bytes` is a
 * newtype over `ByteBlock` and its packed payload is the shape most likely to be
 * mistaken for cells; every other header takes the generic arm. */
long long mdk_append(long long a, long long b) {
  if (MDK_IS_CELL_WORD(a) && ((const long long *)a)[0] == MDK_STR_TAG)
    return mdk_string_append(a, b);
  if (mdk_is_byteblock(a)) mdk_byteblock_append_unsupported();
  if (!mdk_is_list_word(a)) mdk_append_unsupported();
  return mdk_list_append(a, b);
}

/* Array cell: [i64 count | elem0@8 | ...]; total 8*(count+1) bytes.
   count is raw (untagged); Int args are tagged (>> 1 to untag).
   Native extern catalog slice 7 (array leaf). */
static noreturn void mdk_allocation_error(const char *message) {
  mdk_flush_run_stdout_on_abort();
  mdk_abort_coded(0, "E-PANIC", message, 0, 0, 0);
  exit(1);
}

void *mdk_array_alloc(long long n) {
  if (n < 0) mdk_allocation_error("arrayMake: invalid array length");
  if (n > LLONG_MAX / (long long)sizeof(long long) - 1 ||
      (unsigned long long)n > SIZE_MAX / sizeof(long long) - 1)
    mdk_allocation_error("arrayMake: array size overflow");
  long long bytes = (n + 1) * (long long)sizeof(long long);
  long long *cell;
  if (mdk_rgn_cur != NULL && (unsigned long long)bytes < MDK_RGN_BIG) {
    /* An array is a program value like any cell emitted code builds: in a
     * region it is the arena's, cleared as mdk_alloc's is. */
    cell = (long long *)mdk_alloc_fields(bytes);
    memset(cell, 0, (size_t)bytes);
  } else {
    /* In a region this is a heap cell the exit is told of, as mdk_rgn_overflow's is. */
    cell = (long long *)mdk_alloc(bytes);
  }
  if (cell == NULL) mdk_allocation_error("arrayMake: allocation failed");
  cell[0] = n;
  return cell;
}

long long mdk_array_make(long long n_tagged, long long x) {
  long long n = n_tagged >> 1;
  long long *cell = mdk_array_alloc(n);
  for (long long i = 0; i < n; i++) cell[i + 1] = x;
  return (long long)cell;
}
long long mdk_array_copy(long long src) {
  const long long *s = (const long long *)src;
  long long n = s[0];
  long long *cell = (long long *)mdk_alloc(8 * (n + 1));
  memcpy(cell, s, (size_t)(8 * (n + 1)));
  return (long long)cell;
}
void mdk_array_blit(long long src, long long so_t, long long dst,
                    long long dof_t, long long len_t) {
  const long long *s = (const long long *)src;
  long long *d = (long long *)dst;
  memmove(d + 1 + (dof_t >> 1), s + 1 + (so_t >> 1),
          (size_t)(8 * (len_t >> 1)));
  mdk_gc_wb(d);
}
void mdk_array_fill(long long x, long long arr) {
  long long *a = (long long *)arr;
  long long n = a[0];
  for (long long i = 0; i < n; i++) a[i + 1] = x;
  mdk_gc_wb(a);
}
long long mdk_array_from_list(long long list) {
  long long n = 0;
  for (long long w = list; (w & 1) == 0; w = ((const long long *)w)[2]) n++;
  long long *cell = (long long *)mdk_alloc(8 * (n + 1));
  cell[0] = n;
  long long i = 0;
  for (long long w = list; (w & 1) == 0; w = ((const long long *)w)[2])
    cell[++i] = ((const long long *)w)[1];
  return (long long)cell;
}

/* ── byte-block leaf externs (the `ByteBlock` builtin) ──────────────────────
   Cell = [i64 MDK_BYTEBLOCK_TAG | i64 count | count bytes, word-padded]; see the
   BYTEBLOCK REPRESENTATION note beside MDK_STR_TAG.  These mirror the array leaf
   helpers above, one byte per element instead of one tagged word.  Int args are
   tagged (>> 1 to untag); Int results are tagged ((x << 1) | 1).  The Unsafe
   variants take no bounds check -- `internalExterns` (compiler/frontend/
   resolve.mdk) keeps them out of user programs. */
static unsigned char *mdk_byteblock_bytes(long long bb) {
  return (unsigned char *)bb + 16;
}
static long long mdk_byteblock_count(long long bb) {
  return ((const long long *)bb)[1];
}
static int mdk_is_byteblock(long long w) {
  return MDK_IS_CELL_WORD(w) && ((const long long *)w)[0] == MDK_BYTEBLOCK_TAG;
}
noreturn static void mdk_byteblock_append_unsupported(void) {
  mdk_flush_run_stdout_on_abort();
  mdk_abort_coded(0, "E-BYTEBLOCK-APPEND", "++ is not defined on ByteBlock", 0, 0, 0);
  exit(1);
}

/* Fresh zeroed cell of `n` bytes.  mdk_alloc_atomic leaves the block
   uninitialised, so the whole cell is memset before the header is stamped. */
static long long *mdk_byteblock_alloc(long long n) {
  if (n < 0) mdk_allocation_error("byteBlockMake: invalid buffer length");
  if ((unsigned long long)n > (unsigned long long)LLONG_MAX - 23 ||
      (unsigned long long)n > SIZE_MAX - 23)
    mdk_allocation_error("byteBlockMake: buffer size overflow");
  long long bytes = 16 + ((n + 7) / 8) * 8;
  long long *cell = (long long *)mdk_alloc_atomic(bytes);
  if (cell == NULL) mdk_allocation_error("byteBlockMake: allocation failed");
  memset(cell, 0, (size_t)bytes);
  cell[0] = MDK_BYTEBLOCK_TAG;
  cell[1] = n;
  return cell;
}

/* Lexicographic over the bytes, shorter prefix first -- the ordering half of
   mdk_value_eq / mdk_value_cmp_raw's byte-block arms. */
static long long mdk_byteblock_cmp_bytes(long long a, long long b) {
  long long na = mdk_byteblock_count(a), nb = mdk_byteblock_count(b);
  long long n = na < nb ? na : nb;
  int c = n > 0 ? memcmp(mdk_byteblock_bytes(a), mdk_byteblock_bytes(b),
                         (size_t)n)
                : 0;
  if (c != 0) return c < 0 ? -1 : 1;
  return na < nb ? -1 : na > nb ? 1 : 0;
}

long long mdk_byteblock_make(long long n_tagged) {
  return (long long)mdk_byteblock_alloc(n_tagged >> 1);
}
long long mdk_byteblock_length(long long bb) {
  return (mdk_byteblock_count(bb) << 1) | 1;
}
long long mdk_byteblock_get(long long i_tagged, long long bb) {
  return ((long long)mdk_byteblock_bytes(bb)[i_tagged >> 1] << 1) | 1;
}
void mdk_byteblock_set(long long i_tagged, long long v_tagged, long long bb) {
  mdk_byteblock_bytes(bb)[i_tagged >> 1] = (unsigned char)(v_tagged >> 1);
}
long long mdk_byteblock_copy(long long n_tagged, long long bb) {
  long long n = n_tagged >> 1;
  long long *cell = mdk_byteblock_alloc(n);
  if (n > 0) memcpy((unsigned char *)cell + 16, mdk_byteblock_bytes(bb),
                    (size_t)n);
  return (long long)cell;
}
/* byteBlockBlit src srcOff dst dstOff len.  memmove, not memcpy: src and dst
   may be the same cell with overlapping regions, and the interpreter's arm
   delegates to arrayBlit, which is memmove too. */
void mdk_byteblock_blit(long long src, long long so_t, long long dst,
                        long long dof_t, long long len_t) {
  long long len = len_t >> 1;
  if (len > 0)
    memmove(mdk_byteblock_bytes(dst) + (dof_t >> 1),
            mdk_byteblock_bytes(src) + (so_t >> 1), (size_t)len);
}
long long mdk_byteblock_from_int_array(long long arr) {
  const long long *a = (const long long *)arr;
  long long n = a[0];
  long long *cell = mdk_byteblock_alloc(n);
  unsigned char *p = (unsigned char *)cell + 16;
  for (long long i = 0; i < n; i++) p[i] = (unsigned char)(a[i + 1] >> 1);
  return (long long)cell;
}
long long mdk_byteblock_to_int_array(long long bb) {
  long long n = mdk_byteblock_count(bb);
  const unsigned char *p = mdk_byteblock_bytes(bb);
  long long *cell = mdk_array_alloc(n);
  for (long long i = 0; i < n; i++) cell[i + 1] = ((long long)p[i] << 1) | 1;
  return (long long)cell;
}
long long mdk_byteblock_from_string(long long s) {
  long long n = ((const long long *)s)[1];
  long long *cell = mdk_byteblock_alloc(n);
  if (n > 0) memcpy((unsigned char *)cell + 16, (const char *)s + 24,
                    (size_t)n);
  return (long long)cell;
}
/* byteBlockToString: the block's bytes as a fresh String cell, the same route
   as mdk_string_from_utf8_bytes: well-formed UTF-8 is copied verbatim and each
   ill-formed subpart becomes U+FFFD (mdk_str_lossy). */
long long mdk_byteblock_to_string(long long bb) {
  return mdk_str_lossy((const char *)mdk_byteblock_bytes(bb),
                       mdk_byteblock_count(bb));
}

/* sha256Native: FIPS 180-4 SHA-256 of a whole block, into a fresh 32-byte
   block.  Self-contained so the digest is identical on every platform. */
static const uint32_t mdk_sha256_k[64] = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2};

#define MDK_ROTR32(x, n) (((x) >> (n)) | ((x) << (32 - (n))))

static void mdk_sha256_block(uint32_t h[8], const unsigned char *p) {
  uint32_t w[64];
  for (int i = 0; i < 16; i++)
    w[i] = ((uint32_t)p[4 * i] << 24) | ((uint32_t)p[4 * i + 1] << 16) |
           ((uint32_t)p[4 * i + 2] << 8) | (uint32_t)p[4 * i + 3];
#ifdef __clang__
#pragma clang loop unroll_count(4)
#endif
  for (int i = 16; i < 64; i++) {
    uint32_t s0 = MDK_ROTR32(w[i - 15], 7) ^ MDK_ROTR32(w[i - 15], 18) ^
                  (w[i - 15] >> 3);
    uint32_t s1 = MDK_ROTR32(w[i - 2], 17) ^ MDK_ROTR32(w[i - 2], 19) ^
                  (w[i - 2] >> 10);
    w[i] = w[i - 16] + s0 + w[i - 7] + s1;
  }
  uint32_t a = h[0], b = h[1], c = h[2], d = h[3];
  uint32_t e = h[4], f = h[5], g = h[6], hh = h[7];
#ifdef __clang__
#pragma clang loop unroll_count(8)
#endif
  for (int i = 0; i < 64; i++) {
    uint32_t t1 = hh +
                  (MDK_ROTR32(e, 6) ^ MDK_ROTR32(e, 11) ^ MDK_ROTR32(e, 25)) +
                  ((e & f) ^ (~e & g)) + mdk_sha256_k[i] + w[i];
    uint32_t t2 = (MDK_ROTR32(a, 2) ^ MDK_ROTR32(a, 13) ^ MDK_ROTR32(a, 22)) +
                  ((a & b) ^ (a & c) ^ (b & c));
    hh = g; g = f; f = e; e = d + t1;
    d = c; c = b; b = a; a = t1 + t2;
  }
  h[0] += a; h[1] += b; h[2] += c; h[3] += d;
  h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
}

#ifdef MDK_X86_SHA
__attribute__((target("sha,ssse3")))
static void mdk_sha256_x86(uint32_t h[8], const unsigned char *p, size_t count) {
  const __m128i reverse_bytes = _mm_setr_epi8(
      3, 2, 1, 0, 7, 6, 5, 4, 11, 10, 9, 8, 15, 14, 13, 12);
  /* SHA256RNDS2 takes ABEF and CDGH from the high lane down. */
  __m128i abef = _mm_set_epi32(h[0], h[1], h[4], h[5]);
  __m128i cdgh = _mm_set_epi32(h[2], h[3], h[6], h[7]);
  for (size_t block = 0; block < count; block++, p += 64) {
    __m128i initial_abef = abef, initial_cdgh = cdgh;
    __m128i words[4];
    for (unsigned group = 0; group < 16; group++) {
      unsigned i = group & 3;
      if (group < 4) {
        __m128i input = _mm_loadu_si128((const __m128i *)(p + 16 * i));
        words[i] = _mm_shuffle_epi8(input, reverse_bytes);
      } else {
        /* Add W[t-7] between the two message-schedule instructions. */
        __m128i sum = _mm_sha256msg1_epu32(words[i], words[(i + 1) & 3]);
        __m128i w7 = _mm_alignr_epi8(words[(i + 3) & 3], words[(i + 2) & 3], 4);
        words[i] = _mm_sha256msg2_epu32(_mm_add_epi32(sum, w7), words[(i + 3) & 3]);
      }
      const uint32_t *k = &mdk_sha256_k[4 * group];
      __m128i wk = _mm_add_epi32(words[i], _mm_loadu_si128((const __m128i *)k));
      cdgh = _mm_sha256rnds2_epu32(cdgh, abef, wk);
      abef = _mm_sha256rnds2_epu32(abef, cdgh, _mm_shuffle_epi32(wk, 0xee));
    }
    abef = _mm_add_epi32(abef, initial_abef);
    cdgh = _mm_add_epi32(cdgh, initial_cdgh);
  }
  uint32_t x[4], y[4];
  _mm_storeu_si128((__m128i *)x, abef);
  _mm_storeu_si128((__m128i *)y, cdgh);
  h[0] = x[3]; h[1] = x[2]; h[2] = y[3]; h[3] = y[2];
  h[4] = x[1]; h[5] = x[0]; h[6] = y[1]; h[7] = y[0];
}

static pthread_once_t mdk_sha256_once = PTHREAD_ONCE_INIT;
static int mdk_has_sha256_x86;

static void mdk_sha256_detect(void) {
  unsigned eax, ebx, ecx, edx;
  mdk_has_sha256_x86 =
      __get_cpuid(1, &eax, &ebx, &ecx, &edx) && (ecx & bit_SSSE3) &&
      __get_cpuid_count(7, 0, &eax, &ebx, &ecx, &edx) && (ebx & bit_SHA);
}
#endif

static void mdk_sha256_blocks(uint32_t h[8], const unsigned char *p, size_t count) {
#ifdef MDK_X86_SHA
  pthread_once(&mdk_sha256_once, mdk_sha256_detect);
  if (mdk_has_sha256_x86) {
    mdk_sha256_x86(h, p, count);
    return;
  }
#endif
  for (size_t i = 0; i < count; i++) mdk_sha256_block(h, p + 64 * i);
}

long long mdk_sha256(long long bb) {
  uint32_t h[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                   0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
  long long n = mdk_byteblock_count(bb);
  const unsigned char *p = mdk_byteblock_bytes(bb);
  long long full = n / 64;
  if (full) mdk_sha256_blocks(h, p, (size_t)full);
  unsigned char tail[128];
  long long rem = n - full * 64;
  memset(tail, 0, sizeof tail);
  if (rem > 0) memcpy(tail, p + full * 64, (size_t)rem);
  tail[rem] = 0x80;
  size_t size = rem + 1 + 8 <= 64 ? 64 : 128;
  uint64_t bits = (uint64_t)n * 8;
  for (int i = 0; i < 8; i++)
    tail[size - 1 - i] = (unsigned char)(bits >> (8 * i));
  mdk_sha256_blocks(h, tail, size / 64);
  long long *cell = mdk_byteblock_alloc(32);
  unsigned char *out = (unsigned char *)cell + 16;
  for (int i = 0; i < 8; i++) {
    out[4 * i] = (unsigned char)(h[i] >> 24);
    out[4 * i + 1] = (unsigned char)(h[i] >> 16);
    out[4 * i + 2] = (unsigned char)(h[i] >> 8);
    out[4 * i + 3] = (unsigned char)h[i];
  }
  return (long long)cell;
}


/* ── FFI boundary marshalling (#2074, compiler/FFI-ABI.md §2) ───────────────
 * The two crossings the emitter cannot express as a couple of inline LLVM
 * instructions.  Everything else in §2 is inline codegen: immediates are an
 * `ashr`/`shl`, a Float is the emitter's existing box/unbox, and a String going
 * OUT is just the cell pointer plus 24.
 *
 * NOT reachable from any Medaka program that declares no `extern` of its own —
 * the emitter emits their `declare`s only when the FFI index is non-empty. */

/* §2.4, Medaka → C.  MANDATORY COPY.  The Medaka array cell is
 * `{i64 count, TAGGED elem…}` (mdk_array_make above), so a raw `int64_t*` view of
 * it would hand the C side `2*v+1` for every element and a bogus leading count.
 * Copy `count` UNTAGGED words into a fresh pointer-free buffer and hand that over.
 *
 * The buffer is GC-allocated (atomic: it holds no pointers), not malloc'd, so
 * nothing has to free it — Boehm reclaims it once the call returns and the
 * caller's frame stops referencing it.  Per §2.5 the C side must not retain it
 * past its own return. */
void *mdk_ffi_array_int_out(long long arr) {
  const long long *a = (const long long *)arr;
  long long n = a[0];
  long long *buf = (long long *)mdk_alloc_atomic(8 * (n > 0 ? n : 1));
  for (long long i = 0; i < n; i++) buf[i] = a[i + 1] >> 1;
  return (void *)buf;
}

/* The buffer of an array argument after the first.  `shared` is the buffer of an
 * earlier argument that is this same array, or NULL when none is. */
void *mdk_ffi_array_int_shared(long long arr, void *shared) {
  return shared != NULL ? shared : mdk_ffi_array_int_out(arr);
}

/* §2.4, C → Medaka: the COPY-BACK (#2164).  The mirror of mdk_ffi_array_int_out
 * above, emitted unconditionally after the call for every `Array` parameter.
 *
 * WHY IT MUST EXIST.  §2.4 hands C a COPY, never the live cell, so without this
 * a C function that fills a caller-allocated array fills a throwaway buffer and
 * the Medaka array is silently unchanged at exit 0 (#2164).  A Medaka FFI
 * signature has no "in" vs "out" parameter distinction, so this runs for every
 * Array argument whether or not C wrote anything — copying back an unmodified
 * buffer restores the identical words, a no-op rather than a case to detect.
 *
 * `n` is read from the LIVE cell (`a[0]`), the same count the out-copy used, so
 * this can never write past the cell however the C side mangled its own view of
 * the buffer — C was given no length channel and cannot have grown it.  Each
 * word is re-tagged `(w << 1) | 1` on the way in, exactly inverting the
 * `>> 1` the out-copy applied.
 *
 * The buffer is still live here: the emitter keeps its pointer in an SSA
 * register across the `call`, which Boehm's conservative stack scan covers the
 * same way it covers any local referenced after a call. */
void mdk_ffi_array_int_in(long long arr, const void *buf) {
  long long *a = (long long *)arr;
  const long long *b = (const long long *)buf;
  long long n = a[0];
  /* A word outside Int's 63 bits would lose its top bit to the tag, a different
   * number at exit 0; the whole copy-back is checked before any element is
   * written, so a refused call leaves the array as it was.  The same rule as an
   * `Int` result (FFI-ABI.md section 2.1a). */
  for (long long i = 0; i < n; i++) {
    if (b[i] < -4611686018427387904LL || b[i] > 4611686018427387903LL) {
      static const char msg[] =
        "foreign call wrote an int64_t outside Int's range "
        "-4611686018427387904..4611686018427387903 into an Array Int argument "
        "(compiler/FFI-ABI.md section 2.4)";
      mdk_panic(mdk_str_lit(msg, (long long)(sizeof msg - 1)));
    }
  }
  for (long long i = 0; i < n; i++) a[i + 1] = (b[i] << 1) | 1;
}

/* §2.3, C → Medaka.  MANDATORY COPY — Medaka never adopts a C-allocated buffer
 * as a String cell, so this routes through mdk_str_lit (alloc + memcpy), exactly
 * as every String-returning builtin already does.  If the C side malloc'd `s`,
 * freeing it stays the C side's job; this copy is independent.
 *
 * Length comes from the NUL terminator: a C-ABI return carries one value, so
 * there is no second channel for a byte count.  A NULL return becomes "" rather
 * than a segfault — a C function signalling failure with NULL is common, and §4
 * says a foreign call cannot fail INTO Medaka. */
long long mdk_ffi_str_in(const char *s) {
  if (s == NULL) return mdk_str_lit("", 0);
  size_t n = strlen(s);
  if (!mdk_utf8_is_valid(s, n)) {
    static const char msg[] =
      "foreign call returned a String that is not valid UTF-8: a String must "
      "contain only canonical UTF-8 encodings of Unicode scalar values "
      "(compiler/FFI-ABI.md section 2.3)";
    mdk_panic(mdk_str_lit(msg, (long long)(sizeof msg - 1)));
  }
  return mdk_str_lit(s, (long long)n);
}

/* Char scalar externs (native extern catalog slice 8).
 * Char = immediate codepoint word: word = (codepoint << 1) | 1 (same tag as Int).
 * charCode is INTRINSIC (identity re-type) — no C helper needed.
 * mdk_print_char: auto-print a Char main value (UTF-8 bytes + newline).
 * mdk_char_to_str: charToStr — encode codepoint to a boxed String cell. */
static int mdk_utf8_encode(long long cp, char *out) {
  if (cp < 0x80) { out[0]=(char)cp; return 1; }
  if (cp < 0x800) {
    out[0]=(char)(0xC0|(cp>>6)); out[1]=(char)(0x80|(cp&0x3F)); return 2; }
  if (cp < 0x10000) {
    out[0]=(char)(0xE0|(cp>>12)); out[1]=(char)(0x80|((cp>>6)&0x3F));
    out[2]=(char)(0x80|(cp&0x3F)); return 3; }
  out[0]=(char)(0xF0|(cp>>18)); out[1]=(char)(0x80|((cp>>12)&0x3F));
  out[2]=(char)(0x80|((cp>>6)&0x3F)); out[3]=(char)(0x80|(cp&0x3F)); return 4;
}
void mdk_print_char(long long tagged) {
  char buf[4]; int n = mdk_utf8_encode(tagged >> 1, buf);
  mdk_stdout_enter();
  fwrite(buf, 1, (size_t)n, stdout);
  putchar('\n');
  mdk_stdout_leave();
}
long long mdk_char_to_str(long long tagged) {
  char buf[4]; int n = mdk_utf8_encode(tagged >> 1, buf);
  return mdk_str_cell(buf, n, 1);
}

/* String↔Char + codepoint slicing (native extern catalog slice 9).
 * Char = immediate codepoint word (cp << 1) | 1 (same as Int).
 * String cell: [i64 header | i64 byte_len@8 | i64 cp_count@16 | bytes@24 | NUL]. */
/* One-entry cursor for non-ASCII slicing: the last (cell, codepoint index,
 * byte offset) resolved.  A loop that slices a string at nearby indices
 * (either direction) resumes the walk there instead of rescanning from byte 0.  The static slot
 * lives in .bss, which the collector scans, so the cell it names cannot be
 * freed and its address reused while cached.  Cells are immutable, and the
 * program runs on a single mutator thread. */
static const char *mdk_cur_cell = 0;
static long long mdk_cur_cpi = 0, mdk_cur_b = 0;
static long long mdk_utf8_cursor_offset(const char *cell, const char *p,
                                        long long byte_len, long long cpi) {
  long long b = 0, c = 0;
  if (mdk_cur_cell == cell) {
    if (mdk_cur_cpi <= cpi) { b = mdk_cur_b; c = mdk_cur_cpi; }
    else if (mdk_cur_cpi - cpi < cpi) {
      b = mdk_cur_b; c = mdk_cur_cpi;
      while (c > cpi) {
        b--;
        while (b > 0 && ((unsigned char)p[b] & 0xC0) == 0x80) b--;
        c--;
      }
    }
  }
  while (b < byte_len && c < cpi) {
    b++;
    while (b < byte_len && ((unsigned char)p[b] & 0xC0) == 0x80) b++;
    c++;
  }
  mdk_cur_cell = cell; mdk_cur_cpi = c; mdk_cur_b = b;
  return b;
}
/* Decode the codepoint at p[b], of a cell's `byte_len` bytes.  The cell is
 * well-formed UTF-8, so the width read from the lead byte is its sequence's;
 * the clamp to `byte_len` only keeps a cell that broke that invariant from
 * being read past its end. */
static long long mdk_utf8_decode(const char *p, long long b, long long byte_len,
                                 int *w) {
  unsigned char ch = (unsigned char)p[b];
  long long cp; int n;
  if (ch < 0x80)             { cp = ch;        n = 1; }
  else if ((ch >> 5) == 0x6) { cp = ch & 0x1F; n = 2; }
  else if ((ch >> 4) == 0xE) { cp = ch & 0x0F; n = 3; }
  else                       { cp = ch & 0x07; n = 4; }
  if (n > byte_len - b) n = (int)(byte_len - b);
  for (int k = 1; k < n; k++) cp = (cp << 6) | ((unsigned char)p[b+k] & 0x3F);
  *w = n; return cp;
}
/* The output array is sized from the cached cp_count, and the loop stops
 * there even if the bytes would decode to more, so it never writes past the
 * allocation.
 *
 * The elements are immediate Chars, so the block holds no pointers and is
 * allocated pointer-free: mdk_alloc_atomic skips the zero-fill and the scan.
 * So every slot is written here, and any slot past the decoded count is
 * zero-filled explicitly. An all-ASCII byte string is its own codepoint
 * sequence, so it skips the decoder. */
long long mdk_string_to_chars(long long s) {
  const char *cell = (const char *)s;
  long long byte_len = ((const long long *)cell)[1];
  long long cp_count = ((const long long *)cell)[2];
  const char *bytes = cell + 24;
  long long *arr = (long long *)mdk_alloc_atomic(8 * (cp_count + 1));
  arr[0] = cp_count;
  unsigned char hi = 0;
  for (long long k = 0; k < byte_len; k++) hi |= (unsigned char)bytes[k];
  long long i = 0;
  if (hi < 0x80) {
    long long n = byte_len < cp_count ? byte_len : cp_count;
    for (; i < n; i++) arr[i + 1] = ((long long)(unsigned char)bytes[i] << 1) | 1;
  } else {
    long long b = 0;
    while (b < byte_len && i < cp_count) {
      int w; long long cp = mdk_utf8_decode(bytes, b, byte_len, &w);
      arr[++i] = (cp << 1) | 1; b += w;
    }
  }
  for (; i < cp_count; i++) arr[i + 1] = 0;
  return (long long)arr;
}
/* Byte width mdk_utf8_encode writes for a codepoint, from the same thresholds. */
static int mdk_utf8_width(long long cp) {
  return cp < 0x80 ? 1 : cp < 0x800 ? 2 : cp < 0x10000 ? 3 : 4;
}
/* One pass sizes the cell, a second writes it, and the codepoint count is n.
 * Each encoded char has exactly one non-continuation lead byte, so the count
 * is n for every codepoint >= 0. A negative value is encoded as one raw byte
 * that may be a continuation byte, so that case recounts the bytes. */
long long mdk_string_from_chars(long long arr) {
  const long long *a = (const long long *)arr;
  long long n = a[0], total = 0, neg = 0;
  for (long long i = 0; i < n; i++) {
    long long cp = a[i+1] >> 1;
    total += mdk_utf8_width(cp);
    neg |= (cp < 0);
  }
  char *cell = (char *)mdk_alloc_atomic(24 + total + 1);
  char *dst = cell + 24;
  for (long long i = 0; i < n; i++) dst += mdk_utf8_encode(a[i+1] >> 1, dst);
  ((long long *)cell)[0] = MDK_STR_TAG;
  ((long long *)cell)[1] = total;
  ((long long *)cell)[2] = neg ? mdk_utf8_cp_count(cell + 24, total) : n;
  cell[24 + total] = '\0';
  return (long long)cell;
}
/* stringToUtf8Bytes : String -> Array Int.  Expose the String cell's raw UTF-8
 * backing as an Array of tagged Int bytes 0..255 (O(n) copy, NO codepoint
 * re-encode).  Array cell: [i64 count | elem0@8 | ...]; Int elems are tagged. */
long long mdk_string_to_utf8_bytes(long long s) {
  const char *cell = (const char *)s;
  long long byte_len = ((const long long *)cell)[1];
  const unsigned char *bytes = (const unsigned char *)(cell + 24);
  long long *arr = (long long *)mdk_alloc(8 * (byte_len + 1));
  arr[0] = byte_len;
  for (long long i = 0; i < byte_len; i++)
    arr[i + 1] = (((long long)bytes[i]) << 1) | 1;
  return (long long)arr;
}
/* stringFromUtf8Bytes : Array Int -> String.  The low 8 bits of each tagged Int
 * element, read as UTF-8: valid UTF-8 round-trips byte-for-byte, and each
 * ill-formed subpart becomes U+FFFD (mdk_str_lossy). */
long long mdk_string_from_utf8_bytes(long long arr) {
  const long long *a = (const long long *)arr;
  long long n = a[0];
  char *buf = (char *)mdk_alloc_atomic(n + 1);
  for (long long i = 0; i < n; i++) buf[i] = (char)((a[i + 1] >> 1) & 0xFF);
  return mdk_str_lossy(buf, n);
}
long long mdk_string_slice(long long lo_t, long long hi_t, long long s) {
  const char *cell = (const char *)s;
  long long byte_len = ((const long long *)cell)[1];
  long long cp_count = ((const long long *)cell)[2];
  const char *bytes = cell + 24;
  long long lo = lo_t >> 1, hi = hi_t >> 1;
  if (lo < 0) lo = 0; else if (lo > cp_count) lo = cp_count;
  if (hi < lo) hi = lo; else if (hi > cp_count) hi = cp_count;
  /* A cell whose codepoint count equals its byte length is all ASCII, so a
   * codepoint index is its byte offset.  An offset at either end of the cell
   * is known without a walk. */
  long long blo, bhi;
  if (cp_count == byte_len) { blo = lo; bhi = hi; }
  else {
    blo = lo == 0 ? 0 : mdk_utf8_cursor_offset(cell, bytes, byte_len, lo);
    bhi = hi == cp_count ? byte_len
                         : mdk_utf8_cursor_offset(cell, bytes, byte_len, hi);
  }
  /* The bytes [blo, bhi) are whole codepoints lo..hi-1 of a well-formed cell,
   * so the result's codepoint count is hi - lo without a rescan. */
  return mdk_str_cell(bytes + blo, bhi - blo, hi - lo);
}

/* stringCodepointAtByte : String -> Int -> Int.  Packs the codepoint starting
 * at byte offset `b` as codepoint * 8 + width.  The caller passes an offset
 * on a codepoint boundary inside the cell; an offset outside [0, byte_len)
 * yields 0 rather than reading past the end. */
long long mdk_string_codepoint_at_byte(long long s, long long b_t) {
  const char *cell = (const char *)s;
  long long byte_len = ((const long long *)cell)[1];
  const char *bytes = cell + 24;
  long long b = b_t >> 1;
  if (b < 0 || b >= byte_len) return 1;
  int w; long long cp = mdk_utf8_decode(bytes, b, byte_len, &w);
  return ((cp * 8 + w) << 1) | 1;
}

/* stringSliceBytes : Int -> Int -> String -> String.  The byte range
 * [lo, hi) of the cell, as a fresh well-formed cell.  Both offsets must lie
 * in [0, byte_len], lo <= hi, and neither may land on a continuation byte, so
 * the result is whole codepoints of a well-formed cell; anything else panics
 * at the packed trap site `site` (0 for none). */
long long mdk_string_slice_bytes_at(long long lo_t, long long hi_t, long long s,
                                    unsigned long long site) {
  const char *cell = (const char *)s;
  long long byte_len = ((const long long *)cell)[1];
  const char *bytes = cell + 24;
  long long lo = lo_t >> 1, hi = hi_t >> 1;
  if (lo < 0 || hi > byte_len || lo > hi
      || (lo < byte_len && ((unsigned char)bytes[lo] & 0xC0) == 0x80)
      || (hi < byte_len && ((unsigned char)bytes[hi] & 0xC0) == 0x80)) {
    static const char msg[] =
      "stdlib/string.mdk sliceBetween: the cursors do not bound a slice of "
      "one string (offset out of range, reversed, or inside a character)";
    mdk_panic_at(mdk_str_lit(msg, (long long)(sizeof msg - 1)), site);
  }
  return mdk_str_cell(bytes + lo, hi - lo, mdk_utf8_cp_count(bytes + lo, hi - lo));
}

long long mdk_string_slice_bytes(long long lo_t, long long hi_t, long long s) {
  return mdk_string_slice_bytes_at(lo_t, hi_t, s, 0);
}

/* ── native extern catalog slice 14: ASCII char classification + case mapping ── */
/* Predicates take a tagged Char, return raw 0/1 (emitter tags to Bool). */
long long mdk_char_is_alpha(long long t) {
  long long c = t >> 1;
  return ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) ? 1 : 0;
}
long long mdk_char_is_space(long long t) {
  long long c = t >> 1;
  return (c == ' ' || (c >= 9 && c <= 13)) ? 1 : 0;
}
long long mdk_char_is_upper(long long t) {
  long long c = t >> 1;
  return (c >= 'A' && c <= 'Z') ? 1 : 0;
}
long long mdk_char_is_lower(long long t) {
  long long c = t >> 1;
  return (c >= 'a' && c <= 'z') ? 1 : 0;
}
/* charIsPunct matches Unicode general categories Pc/Pd/Pe/Pf/Pi/Po/Ps for ASCII.
   Several ASCII chars that C's ispunct() includes are Unicode symbols (Sm/Sc/Sk):
   $ + < = > ^ ` | ~  — these return 0. */
long long mdk_char_is_punct(long long t) {
  long long c = t >> 1;
  switch ((int)c) {
    case '!': case '"': case '#': case '%': case '&': case '\'':
    case '(': case ')': case '*': case ',': case '-': case '.':
    case '/': case ':': case ';': case '?': case '@': case '[':
    case '\\': case ']': case '_': case '{': case '}': return 1;
    default: return 0;
  }
}
long long mdk_char_to_upper(long long t) {
  long long c = t >> 1;
  if (c >= 'a' && c <= 'z') c -= 32;
  return (c << 1) | 1;
}
long long mdk_char_to_lower(long long t) {
  long long c = t >> 1;
  if (c >= 'A' && c <= 'Z') c += 32;
  return (c << 1) | 1;
}
/* Byte-wise ASCII case map: bytes >=0x80 (UTF-8 lead/continuation) are left
   untouched, so multibyte codepoints pass through unchanged. */
long long mdk_string_to_upper(long long s) {
  const long long *src_cell = (const long long *)s;
  long long bl = src_cell[1];
  char *cell = (char *)mdk_alloc_atomic(24 + bl + 1);
  ((long long *)cell)[0] = MDK_STR_TAG;
  ((long long *)cell)[1] = bl;
  ((long long *)cell)[2] = src_cell[2];
  const char *src = (const char *)s + 24;
  for (long long i = 0; i < bl; i++) {
    char c = src[i];
    cell[24 + i] = (c >= 'a' && c <= 'z') ? (char)(c - 32) : c;
  }
  cell[24 + bl] = '\0';
  return (long long)cell;
}
long long mdk_string_to_lower(long long s) {
  const long long *src_cell = (const long long *)s;
  long long bl = src_cell[1];
  char *cell = (char *)mdk_alloc_atomic(24 + bl + 1);
  ((long long *)cell)[0] = MDK_STR_TAG;
  ((long long *)cell)[1] = bl;
  ((long long *)cell)[2] = src_cell[2];
  const char *src = (const char *)s + 24;
  for (long long i = 0; i < bl; i++) {
    char c = src[i];
    cell[24 + i] = (c >= 'A' && c <= 'Z') ? (char)(c + 32) : c;
  }
  cell[24 + bl] = '\0';
  return (long long)cell;
}

/* ── Reserved ADT tags + cell constructors (native extern catalog, slice 10) ──
 * The runtime ADTs (List, Option, Result, Ordering) get FIXED composite tags so a C
 * extern can construct their cells with a tag a later Medaka `match` agrees with.
 * These MUST stay in sync with compiler/llvm_emit.mdk `reservedTag` / `ctorTagShift`:
 *   cellTag = (reservedTypeBase + typeId) * 2^32 + ordinal.
 * Nullary ctors are IMMEDIATE ((tag<<1)|1, RUNTIME-DESIGN §8.1); ctors with fields
 * are boxed cells [i64 tag | field… ] (fields at offset 8*(i+1)), matching
 * emitCtorAlloc.  Ordinals follow core.mdk: Option = Some|None, Result = Ok|Err,
 * Ordering = Lt|Eq|Gt; List = Cons|Nil. */
/* mdk_append's list discriminator and its fail-closed arm (forward-declared with
 * the byte-block ones, up beside MDK_STR_TAG): a List word is either the Nil
 * immediate or a boxed cell whose header is the reserved Cons tag.  A nullary
 * constructor of some OTHER type is also an odd immediate, and a boxed cell of
 * some other type also has a header, so both halves test the tag itself rather
 * than the low bit alone. */
static int mdk_is_list_word(long long w) {
  if ((w & 1) == 1) return (w >> 1) == MDK_TAG_NIL;
  return MDK_IS_CELL_WORD(w) && ((const long long *)w)[0] == MDK_TAG_CONS;
}
noreturn static void mdk_append_unsupported(void) {
  mdk_flush_run_stdout_on_abort();
  mdk_abort_coded(0, "E-APPEND-UNROUTED",
                  "++ reached the untyped runtime "
                  "fallback on a value that is not a String or a List", 0, 0, 0);
  exit(1);
}

/* An `Option` has no cell (compiler/RUNTIME-DESIGN.md §8.8).  `None` is the
 * word 2 and `Some^k None` the word 8k + 2: even, so not an immediate, and not
 * a multiple of 8, so not a cell.  `Some x` is `x` itself unless `x` is one of
 * those words, when it is `x + 8`.  Generated code (`emitSomeWord` in
 * compiler/backend/llvm_emit.mdk) and the VM (runtime/vm/constructor.c) build
 * the same words. */
long long mdk_none(void) { return MDK_NONE_WORD; }
long long mdk_some(long long x) { return MDK_IS_OPTION_WORD(x) ? x + 8 : x; }

/* Nullary ctors — immediate words. */
long long mdk_nil(void)  { return (MDK_TAG_NIL  << 1) | 1; }
long long mdk_lt(void)   { return (MDK_TAG_LT   << 1) | 1; }
long long mdk_eq(void)   { return (MDK_TAG_EQ   << 1) | 1; }
long long mdk_gt(void)   { return (MDK_TAG_GT   << 1) | 1; }

/* Ctors with fields — boxed cells [tag | field…]. */
long long mdk_ok(long long x) {
  long long *c = (long long *)mdk_alloc(16); c[0] = MDK_TAG_OK; c[1] = x;
  return (long long)c;
}
long long mdk_err(long long x) {
  long long *c = (long long *)mdk_alloc(16); c[0] = MDK_TAG_ERR; c[1] = x;
  return (long long)c;
}

/* charFromCode : Int -> Option Char — slice-10 canary.  Valid scalar value (0..0x10FFFF
 * excluding the UTF-16 surrogate range, matching OCaml Uchar.is_valid) -> Some (Char
 * immediate); otherwise None.  Exercises both the boxed Some and immediate None
 * reserved tags end-to-end against the oracle. */
long long mdk_char_from_code(long long n_tagged) {
  long long n = n_tagged >> 1;
  if (n >= 0 && n <= 0x10FFFF && !(n >= 0xD800 && n <= 0xDFFF))
    return mdk_some((n << 1) | 1);   /* Some (Char immediate) */
  return mdk_none();
}

/* slice 11: ADT-returning string externs. */

/* Box a double as a Float cell [header=2 | double], matching emitter boxFloat. */
static long long mdk_box_float(double d) {
  long long *c = (long long *)mdk_alloc_atomic(16);
  c[0] = MDK_FLOAT_TAG; ((double *)c)[1] = d; return (long long)c;
}

/* ── G3: polymorphic `Num a =>` arithmetic (runtime numeric dispatch) ─────────
 * A `Num a =>`-constrained function (`double x = x + x`) is monomorphic at the
 * IR level: its operand could be an immediate Int (odd word, low bit 1) OR a
 * boxed Float (even pointer to {header=2, double}).  The emitter cannot pick
 * int- vs float-instructions statically (the param type is the type variable
 * `a`), so for LTNum operands it emits a call to these helpers, which discriminate
 * on the low bit — exactly the discipline `mdk_append` uses for `++`.  At a
 * CONCRETE Int or Float type the emitter keeps its specialized inline IR (these
 * helpers are never reached), so every byte-diff gate is unchanged.
 *
 * Both operands of one `Num` op share a type (well-typed), so testing the LEFT
 * operand's tag suffices.  Int untag = >>1 (arithmetic); re-tag = (n<<1)|1.
 * A boxed U64 (header MDK_U64_TAG) is the third shape: it wraps modulo 2^64 and
 * divides unsigned, as the typecheck-stamped inline U64 path does, and must be
 * tested before the Float fallback, which would read its payload as a double.
 * A boxed I64 (MDK_I64_TAG) is the fourth: the same bits for `+ - *`, boxed back
 * under its own header, and a signed, truncating `/` and `%`. */
static inline int mdk_is_int(long long w) { return (w & 1) != 0; }

static int mdk_is_w64(long long w) { return mdk_is_u64(w) || mdk_is_i64(w); }

/* a 64-bit result under the header of `like`, a U64 or I64 cell. */
static long long mdk_box_w64_like(long long like, unsigned long long x) {
  return mdk_is_i64(like) ? mdk_box_i64((long long)x) : mdk_box_u64(x);
}

long long mdk_num_add(long long l, long long r) {
  if (mdk_is_int(l)) return mdk_tagged_add(l, r, NULL);
  if (mdk_is_w64(l)) return mdk_box_w64_like(l, mdk_u64_payload(l) + mdk_u64_payload(r));
  return mdk_box_float(((double *)l)[1] + ((double *)r)[1]);
}
long long mdk_num_sub(long long l, long long r) {
  if (mdk_is_int(l)) return mdk_tagged_sub(l, r, NULL);
  if (mdk_is_w64(l)) return mdk_box_w64_like(l, mdk_u64_payload(l) - mdk_u64_payload(r));
  return mdk_box_float(((double *)l)[1] - ((double *)r)[1]);
}
long long mdk_num_mul(long long l, long long r) {
  if (mdk_is_int(l)) return mdk_tagged_mul(l, r, NULL);
  if (mdk_is_w64(l)) return mdk_box_w64_like(l, mdk_u64_payload(l) * mdk_u64_payload(r));
  return mdk_box_float(((double *)l)[1] * ((double *)r)[1]);
}
long long mdk_num_div(long long l, long long r) {
  if (mdk_is_int(l)) {
    long long q, t;
    if ((r >> 1) == 0) mdk_div_zero();
    q = (l >> 1) / (r >> 1);
    if (__builtin_add_overflow(q, q, &t)) mdk_int_overflow(3, l >> 1, r >> 1);
    return t | 1;
  }
  if (mdk_is_u64(l)) {
    if (mdk_u64_payload(r) == 0) mdk_div_zero();
    return mdk_box_u64(mdk_u64_payload(l) / mdk_u64_payload(r));
  }
  if (mdk_is_i64(l)) {
    if (mdk_i64_payload(r) == 0) mdk_div_zero();
    return mdk_box_i64(mdk_i64_div(mdk_i64_payload(l), mdk_i64_payload(r)));
  }
  return mdk_box_float(((double *)l)[1] / ((double *)r)[1]);
}
long long mdk_num_mod(long long l, long long r) {
  if (mdk_is_int(l)) {
    if ((r >> 1) == 0) mdk_mod_zero();
    return (((l >> 1) % (r >> 1)) << 1) | 1;
  }
  if (mdk_is_u64(l)) {
    if (mdk_u64_payload(r) == 0) mdk_mod_zero();
    return mdk_box_u64(mdk_u64_payload(l) % mdk_u64_payload(r));
  }
  if (mdk_is_i64(l)) {
    if (mdk_i64_payload(r) == 0) mdk_mod_zero();
    return mdk_box_i64(mdk_i64_mod(mdk_i64_payload(l), mdk_i64_payload(r)));
  }
  double a = ((double *)l)[1], b = ((double *)r)[1];
  /* #345: fmod, not `a - b*trunc(a/b)`.  The trunc-cast overflows i64 when
   * |a/b| > ~9.2e18 (e.g. 1e300 % 7) -> UB garbage -> silent wrong answer.
   * fmod matches every other `%` path (frem inline emit, mdk_float_rem, eval). */
  return mdk_box_float(fmod(a, b));
}
/* floatRem : Float -> Float -> Float — fmod, which is bit-for-bit LLVM `frem`
 * (the inline emit for `Float % Float`) so the interpreter's `%` matches build. */
double mdk_float_rem(double a, double b) {
  return fmod(a, b);
}

/* libm math shims (native/LLVM only) — each a thin wrapper over math.h.
 * The evaluator (compiler/eval/eval.mdk) calls these via the runtime.mdk
 * externs; the LLVM emitter emits direct `call double @mdk_<name>(...)`. */
double mdk_sqrt(double a) { return sqrt(a); }
double mdk_cbrt(double a) { return cbrt(a); }
double mdk_exp(double a) { return exp(a); }
double mdk_log(double a) { return log(a); }
double mdk_log2(double a) { return log2(a); }
double mdk_log10(double a) { return log10(a); }
double mdk_sin(double a) { return sin(a); }
double mdk_cos(double a) { return cos(a); }
double mdk_tan(double a) { return tan(a); }
double mdk_asin(double a) { return asin(a); }
double mdk_acos(double a) { return acos(a); }
double mdk_atan(double a) { return atan(a); }
double mdk_sinh(double a) { return sinh(a); }
double mdk_cosh(double a) { return cosh(a); }
double mdk_tanh(double a) { return tanh(a); }
double mdk_floor(double a) { return floor(a); }
double mdk_ceil(double a) { return ceil(a); }
double mdk_round(double a) { return round(a); }
double mdk_trunc(double a) { return trunc(a); }
double mdk_pow(double a, double b) { return pow(a, b); }
double mdk_atan2(double a, double b) { return atan2(a, b); }
double mdk_hypot(double a, double b) { return hypot(a, b); }

/* Print a polymorphic numeric value (LTNum result of `Num a =>` arithmetic):
 * dispatch on the runtime tag like the arithmetic helpers above. */
void mdk_print_num(long long w) {
  if (mdk_is_int(w)) mdk_print_int(w >> 1);
  else if (mdk_is_u64(w)) mdk_print_u64(w);
  else if (mdk_is_i64(w)) mdk_print_i64(w);
  else mdk_print_float(((double *)w)[1]);
}

long long mdk_string_to_float(long long s) {
  const char *cell = (const char *)s;
  long long bl = ((const long long *)cell)[1];
  const char *bytes = cell + 24;
  if (bl == 0) return mdk_none();
  char *end; errno = 0;
  double d = strtod(bytes, &end);
  if (end != bytes + bl) return mdk_none();
  return mdk_some(mdk_box_float(d));
}

/* First byte offset b >= from at which the needle (nl >= 1 bytes at nb) occurs in
 * the haystack (hl bytes at hb), or -1.  Eight candidate starts per step: a start
 * can match only if its first byte is nb[0] and its last byte is nb[nl-1], so the
 * two 8-lane equality masks reject a whole block with one test.  Blocks that
 * survive are checked start by start.  Reads stay inside [0, hl). */
static long long mdk_find_bytes(const char *hb, long long hl, const char *nb,
                                long long nl, long long from) {
  long long last = hl - nl;   /* largest valid start */
  long long b = from;
  if (nl == 1) {
    if (b > last) return -1;
    const char *p = memchr(hb + b, nb[0], (size_t)(last - b + 1));
    return p == NULL ? -1 : (long long)(p - hb);
  }
  const uint64_t ones = 0x0101010101010101ULL, lo7 = 0x7F7F7F7F7F7F7F7FULL;
  uint64_t first = (uint64_t)(unsigned char)nb[0] * ones;
  uint64_t lastb = (uint64_t)(unsigned char)nb[nl - 1] * ones;
  for (; b + 7 <= last; b += 8) {
    uint64_t a, z;
    memcpy(&a, hb + b, 8);
    memcpy(&z, hb + b + nl - 1, 8);
    uint64_t x = a ^ first, y = z ^ lastb;
    /* 0x80 in each lane whose byte is zero; no carry crosses a lane. */
    uint64_t zx = ~(((x & lo7) + lo7) | x | lo7);
    uint64_t zy = ~(((y & lo7) + lo7) | y | lo7);
    if ((zx & zy) == 0) continue;
    for (long long k = b; k < b + 8; k++)
      if (memcmp(hb + k, nb, (size_t)nl) == 0) return k;
  }
  for (; b <= last; b++)
    if (memcmp(hb + b, nb, (size_t)nl) == 0) return b;
  return -1;
}

long long mdk_string_index_of(long long needle, long long hay) {
  const char *nc = (const char *)needle, *hc = (const char *)hay;
  long long nl = ((const long long *)nc)[1], hl = ((const long long *)hc)[1];
  const char *nb = nc + 24, *hb = hc + 24;
  if (nl == 0) return mdk_some(1);   /* empty needle -> index 0 (Int immediate) */
  long long b = mdk_find_bytes(hb, hl, nb, nl, 0);
  if (b < 0) return mdk_none();
  return mdk_some((mdk_utf8_cp_count(hb, b) << 1) | 1);
}

/* Byte-level searches over String cells.  UTF-8 is self-synchronizing, so a byte
 * match is a codepoint match; every operand is well-formed (see mdk_utf8_cp_count).
 * Results are raw 0/1 or counts; the emitter tags them. */
long long mdk_string_starts_with(long long prefix, long long s) {
  const char *pc = (const char *)prefix, *sc = (const char *)s;
  long long pl = ((const long long *)pc)[1], sl = ((const long long *)sc)[1];
  if (pl > sl) return 0;
  return memcmp(sc + 24, pc + 24, (size_t)pl) == 0;
}

long long mdk_string_ends_with(long long suffix, long long s) {
  const char *xc = (const char *)suffix, *sc = (const char *)s;
  long long xl = ((const long long *)xc)[1], sl = ((const long long *)sc)[1];
  if (xl > sl) return 0;
  return memcmp(sc + 24 + (sl - xl), xc + 24, (size_t)xl) == 0;
}

/* Non-overlapping occurrences; 0 for an empty needle. */
long long mdk_string_count_occurrences(long long needle, long long hay) {
  const char *nc = (const char *)needle, *hc = (const char *)hay;
  long long nl = ((const long long *)nc)[1], hl = ((const long long *)hc)[1];
  const char *nb = nc + 24, *hb = hc + 24;
  if (nl == 0) return 0;
  long long count = 0, from = 0;
  for (;;) {
    long long b = mdk_find_bytes(hb, hl, nb, nl, from);
    if (b < 0) break;
    count++;
    from = b + nl;
  }
  return count;
}

/* stringFindBytesFrom : String -> String -> Int -> Int.  The byte offset of the
 * first occurrence of the needle at or after byte offset `from`, or -1; an empty
 * needle is found at `from`, and a `from` outside [0, byte_len] gives -1.  UTF-8
 * is self-synchronizing and both cells are well-formed, so a match of a
 * non-empty needle starts on a codepoint boundary whatever `from` is.  The Int
 * is taken and returned tagged. */
long long mdk_string_find_bytes_from(long long needle, long long hay,
                                     long long from_t) {
  const char *nc = (const char *)needle, *hc = (const char *)hay;
  long long nl = ((const long long *)nc)[1], hl = ((const long long *)hc)[1];
  const char *nb = nc + 24, *hb = hc + 24;
  long long from = from_t >> 1;
  if (from < 0 || from > hl) return -1;   /* tagged -1 */
  long long b = nl == 0 ? from : mdk_find_bytes(hb, hl, nb, nl, from);
  return b < 0 ? -1 : (b * 2) | 1;
}

/* Overlapping occurrences are allowed; the last one wins.  An empty needle is
 * found at the end of the haystack, i.e. at its codepoint count. */
long long mdk_string_last_index_of(long long needle, long long hay) {
  const char *nc = (const char *)needle, *hc = (const char *)hay;
  long long nl = ((const long long *)nc)[1], hl = ((const long long *)hc)[1];
  const char *nb = nc + 24, *hb = hc + 24;
  if (nl == 0) return mdk_some((((const long long *)hc)[2] << 1) | 1);
  long long last = -1, from = 0;
  for (;;) {
    long long b = mdk_find_bytes(hb, hl, nb, nl, from);
    if (b < 0) break;
    last = b;
    from = b + 1;
  }
  if (last < 0) return mdk_none();
  return mdk_some((mdk_utf8_cp_count(hb, last) << 1) | 1);
}

/* A String cell of `byte_len` bytes with its codepoint count set; the caller
 * fills the bytes at cell + 24 with well-formed UTF-8. */
static char *mdk_str_cell_new(long long byte_len, long long cp_count) {
  char *cell = (char *)mdk_alloc_atomic(24 + byte_len + 1);
  ((long long *)cell)[0] = MDK_STR_TAG;
  ((long long *)cell)[1] = byte_len;
  ((long long *)cell)[2] = cp_count;
  cell[24 + byte_len] = '\0';
  return cell;
}

/* stringToInt : String -> Option Int.  A byte-level parser: the running magnitude
 * stays non-positive, and each digit is
 * checked against the limit before the multiply and before the add, so no step
 * leaves the i64 range.  Non-ASCII bytes are never digits or signs, so a byte
 * scan decides exactly what the codepoint scan decides. */
long long mdk_string_to_int(long long s) {
  const char *c = (const char *)s;
  long long n = ((const long long *)c)[1];
  const unsigned char *b = (const unsigned char *)c + 24;
  const long long min_bound = -(1LL << 62);
  const long long max_bound = (1LL << 62) - 1;
  if (n == 0) return mdk_none();
  long long i = 0;
  int negative = 0;
  if (b[0] == '-') { negative = 1; i = 1; }
  else if (b[0] == '+') i = 1;
  long long acc = 0;
  int seen = 0;
  for (; i < n; i++) {
    if (b[i] < '0' || b[i] > '9') return mdk_none();
    long long d = b[i] - '0';
    long long limit = negative ? min_bound : 0 - max_bound;
    if (acc < limit / 10) return mdk_none();
    long long acc2 = acc * 10;
    if (acc2 < limit + d) return mdk_none();
    acc = acc2 - d;
    seen = 1;
  }
  if (!seen) return mdk_none();
  long long v = negative ? acc : 0 - acc;
  return mdk_some(v * 2 + 1);
}

/* stringReverse : String -> String.  Walks the UTF-8 bytes from the end, each
 * codepoint's lead byte found by skipping continuation bytes, and copies each
 * sequence whole.  The codepoint count is unchanged. */
long long mdk_string_reverse(long long s) {
  const char *c = (const char *)s;
  long long n = ((const long long *)c)[1];
  long long cp = ((const long long *)c)[2];
  const char *b = c + 24;
  char *out = mdk_str_cell_new(n, cp);
  char *o = out + 24;
  long long end = n;
  while (end > 0) {
    long long start = end - 1;
    while (start > 0 && (((unsigned char)b[start]) & 0xC0) == 0x80) start--;
    memcpy(o, b + start, (size_t)(end - start));
    o += end - start;
    end = start;
  }
  return (long long)out;
}

/* stringJoin : String -> List String -> String, the same bytes as
 * stringConcat (intersperse sep parts).  Pass one sums byte and codepoint
 * counts (both are additive over the pieces); pass two blits. */
long long mdk_string_join(long long sep, long long list) {
  const char *sc = (const char *)sep;
  long long sl = ((const long long *)sc)[1];
  long long scp = ((const long long *)sc)[2];
  long long total = 0, cp = 0, parts = 0;
  for (long long w = list; (w & 1) == 0; w = ((const long long *)w)[2]) {
    const long long *piece = (const long long *)((const long long *)w)[1];
    total += piece[1];
    cp += piece[2];
    parts++;
  }
  if (parts > 1) { total += (parts - 1) * sl; cp += (parts - 1) * scp; }
  char *out = mdk_str_cell_new(total, cp);
  char *o = out + 24;
  int first = 1;
  for (long long w = list; (w & 1) == 0; w = ((const long long *)w)[2]) {
    if (!first) { memcpy(o, sc + 24, (size_t)sl); o += sl; }
    first = 0;
    const char *p = (const char *)((const long long *)w)[1];
    long long bl = ((const long long *)p)[1];
    memcpy(o, p + 24, (size_t)bl);
    o += bl;
  }
  return (long long)out;
}



/* Polymorphic three-way compare over operands whose static LTy the emitter could
 * not recover — both default to LTInt, e.g. a String/Float bound through a tuple
 * destructure inside a recursive list walk (`k <= k2` where `(k,_)`/`(k2,_)` came
 * from `(String,String)` pair fields).  An inline integer `icmp` there compares
 * boxed-String/Float POINTERS as ints — pointer-identity ordering, the heap-ADDRESS
 * bug.  This is the ordering analog of mdk_value_eq: discriminate at run time on
 * the low bit / header tag and return a PLAIN -1/0/1 i64 (like
 * mdk_string_compare_raw).  Both operands of one Ord op share a type (well-typed),
 * so testing the LEFT operand suffices:
 *   - boxed String cell (even pointer, header == MDK_STR_TAG) -> byte compare;
 *   - boxed Float cell  (even pointer, header == 2)           -> double compare;
 *   - otherwise (tagged immediate: Int/Bool/Char, or a ctor word) -> word compare
 *     of the untagged (>>1) immediates, matching the inline Int icmp path.
 * At a CONCRETE Int/Float/String type the emitter keeps its specialized inline
 * IR (the `==` peer is mdk_value_eq, which carries the same String/Float/word
 * arms — keep the two in lockstep), so this is reached only at a genuinely
 * type-unknown site.
 *
 * ⚠️ #305: the Float arm is NOT IEEE — an unordered (NaN) pair collapses to 0,
 * which reads as EQ.  A three-way -1/0/1 cannot express unorderedness at all, so
 * this function MUST NOT back a relational operator: `<`/`<=`/`>`/`>=` go through
 * mdk_value_lt/le/gt/ge, which take the Float arm themselves and only fall back
 * here for the String/immediate shapes (where -1/0/1 is exact). */
long long mdk_value_cmp_raw(long long a, long long b) {
  int a_str = MDK_IS_CELL_WORD(a) && ((const long long *)a)[0] == MDK_STR_TAG;
  if (a_str) return mdk_string_compare_raw(a, b);
  /* Lockstep with mdk_value_eq's byte-block arm and with the interpreter's
   * `valueCompare (VByteBlock …)`: lexicographic over the bytes, shorter
   * prefix first. */
  if (mdk_is_byteblock(a)) return mdk_byteblock_cmp_bytes(a, b);
  /* Lockstep with mdk_value_eq's U64 arm: unsigned order on the payload, so a
   * value at or above 2^63 sorts above every smaller one. */
  if (mdk_is_u64(a)) {
    unsigned long long ua = mdk_u64_payload(a), ub = mdk_u64_payload(b);
    return ua < ub ? -1 : ua > ub ? 1 : 0;
  }
  /* An I64 is the same payload read signed. */
  if (mdk_is_i64(a)) {
    long long sa = mdk_i64_payload(a), sb = mdk_i64_payload(b);
    return sa < sb ? -1 : sa > sb ? 1 : 0;
  }
  int a_flt = MDK_IS_CELL_WORD(a) && ((const long long *)a)[0] == MDK_FLOAT_TAG;
  if (a_flt) {
    double da = ((const double *)a)[1], db = ((const double *)b)[1];
    return da < db ? -1 : da > db ? 1 : 0;
  }
  long long ia = a >> 1, ib = b >> 1;
  return ia < ib ? -1 : ia > ib ? 1 : 0;
}

/* #305 (S0) — IEEE relational predicates for the TYPE-LOST ordering path.
 * EMITTER-SEMANTICS §4 N5/N6: `<` `<=` `>` `>=` at Float are PRIMITIVE IEEE
 * predicates on EVERY path (all four FALSE at NaN) and must never be derived
 * from `compare`/value_cmp.  The 3-way -1/0/1 Ordering that mdk_value_cmp_raw
 * returns STRUCTURALLY CANNOT express NaN's unorderedness — its Float arm
 * collapses an unordered pair to 0 (EQ), so a caller doing `cmp <= 0` read
 * `nan <= nan` as TRUE.  These four answer the relational question DIRECTLY
 * for a boxed-Float operand (the same f64 compare as the inline `fcmp ole`/…
 * the emitter uses when it CAN see Float statically — so the type-lost and
 * static paths now agree), and delegate every other shape (String cell /
 * tagged immediate) to the 3-way, which is exact for those.  Returns a TAGGED
 * Bool (3 = True, 1 = False), matching mdk_value_eq.
 *
 * mdk_value_cmp_raw KEEPS its Float arm: it is a three-way answer, still used
 * for the non-Float shapes below.  But it is NOT IEEE at NaN and must never
 * again be made to back a relational operator — that is exactly bug #305.
 * (`compare`/`min`/`max`/`sort` never route here; they go through the Ord
 * dict.  Whether `compare` at NaN should be IEEE totalOrder is issue #360.) */
static int mdk_value_is_float(long long a) {
  return MDK_IS_CELL_WORD(a) && ((const long long *)a)[0] == MDK_FLOAT_TAG;
}

long long mdk_value_lt(long long a, long long b) {
  if (mdk_value_is_float(a))
    return ((const double *)a)[1] < ((const double *)b)[1] ? 3 : 1;
  return mdk_value_cmp_raw(a, b) < 0 ? 3 : 1;
}

long long mdk_value_le(long long a, long long b) {
  if (mdk_value_is_float(a))
    return ((const double *)a)[1] <= ((const double *)b)[1] ? 3 : 1;
  return mdk_value_cmp_raw(a, b) <= 0 ? 3 : 1;
}

long long mdk_value_gt(long long a, long long b) {
  if (mdk_value_is_float(a))
    return ((const double *)a)[1] > ((const double *)b)[1] ? 3 : 1;
  return mdk_value_cmp_raw(a, b) > 0 ? 3 : 1;
}

long long mdk_value_ge(long long a, long long b) {
  if (mdk_value_is_float(a))
    return ((const double *)a)[1] >= ((const double *)b)[1] ? 3 : 1;
  return mdk_value_cmp_raw(a, b) >= 0 ? 3 : 1;
}

/* slice 12: args + env ---------------------------------------------------- */
static _Thread_local struct mdk_args_scope *mdk_active_args;
void mdk_args_scope_enter(struct mdk_args_scope *storage, long long arguments) {
  storage->arguments = arguments;
  storage->parent = mdk_active_args;
  mdk_active_args = storage;
}
void mdk_args_scope_leave(struct mdk_args_scope *storage) {
  mdk_active_args = storage->parent;
}
int mdk_args_scope_active(void) { return mdk_active_args != NULL; }
int mdk_args_scope_holds(long long arguments) {
  return mdk_active_args && mdk_active_args->arguments == arguments;
}

static int    mdk_argc = 0;
static char **mdk_argv = 0;
void mdk_set_args(int argc, char **argv) { mdk_argc = argc; mdk_argv = argv; }

/* args : Unit -> List String — argv[1..] as Cons cells, built back-to-front. */
long long mdk_args(long long unit_ignored) {
  (void)unit_ignored;
  if (mdk_active_args) return mdk_active_args->arguments;
  long long acc = mdk_nil();
  for (int i = mdk_argc - 1; i >= 1; i--)
    acc = mdk_cons(mdk_str_lossy(mdk_argv[i], (long long)strlen(mdk_argv[i])), acc);
  return acc;
}

static int mdk_name_has_nul(long long name);

/* getEnv : String -> Option String.  name cell is NUL-terminated at +24.  No
 * variable's name holds a NUL, so such a name is None. */
long long mdk_get_env(long long name) {
  mdk_performed_extern("getEnv", 1, name);
  if (mdk_name_has_nul(name)) return mdk_none();
  /* getenv(3) compares up to the name's own `=`, so `A=B` would answer with
   * the tail of `A`'s value.  No variable has such a name. */
  if (strchr((const char *)name + 24, '=')) return mdk_none();
  const char *v = getenv((const char *)name + 24);
  if (v == 0) return mdk_none();
  return mdk_some(mdk_str_lossy(v, (long long)strlen(v)));
}

/* slice 13: file IO + stdin readers --------------------------------------- */

/* Helper: String cell from a NUL-terminated C string handed back by the host
 * (a path, a directory entry, an strerror message), so read as outside bytes. */
static long long mdk_str_cstr(const char *s) {
  return mdk_str_lossy(s, (long long)strlen(s));
}

long long mdk_runtime_string(const char *s) {
  return mdk_str_cstr(s);
}

/* Every file extern whose path is an authority receives, after its value
 * arguments, the authority granted for each path (EFFECTS-SEMANTICS §8): a
 * List String of domain elements, a trailing `*` spelling a pattern, and Nil
 * for the whole domain.  It exists for confinement and cannot change a value
 * an extern returns.
 *
 * Confinement compares canonical paths, never strings, because the kernel
 * resolves `..` and symlinks and the type checker cannot.  A path is admitted
 * when its canonical form is admitted by some element of the grant, each
 * element canonicalized the same way against the working directory:
 *   - an exact element admits the path whose canonical form equals its own;
 *   - a pattern `<dir>/<stem>*` admits a canonical path that starts with the
 *     canonical `<dir>` followed by `/<stem>`, and a pattern whose stem is empty
 *     also admits `<dir>` itself; a pattern with no `/` has the working
 *     directory as its `<dir>`, and `*` alone admits every path.
 * An `Exec` element that names no path is read by `mdk_fix_programs` instead,
 * and a `Net` element, which is text, by `mdk_fix_hosts`.
 * A refused path is reported as "<path> is outside the granted authority
 * [<elements>]": an Err from an extern that returns a Result, a panic from
 * fileExists and canonicalizePath.  The interpreter's confinePath in
 * compiler/eval/eval.mdk states the same rules and must stay in step with this
 * one. */

/* Components of `p`, split on `/`, with empty and `.` components dropped.
 * Writes into `buf` (a copy of p) and `comps`; returns the count, or -1 when
 * `p` is too long to canonicalize. */
static int mdk_path_components(const char *p, char *buf, char **comps) {
  size_t n = strlen(p);
  if (n >= PATH_MAX) return -1;
  memcpy(buf, p, n + 1);
  int count = 0;
  char *s = buf;
  while (*s) {
    while (*s == '/') *s++ = '\0';
    if (!*s) break;
    char *start = s;
    while (*s && *s != '/') s++;
    if (*s) *s++ = '\0';
    if (strcmp(start, ".") != 0) comps[count++] = start;
  }
  return count;
}

/* `base` (`/` or `.`) followed by comps[0..k), joined by `/`, into `out`. */
static int mdk_path_join(int absolute, char **comps, int k, char *out) {
  size_t len = 0;
  out[len++] = absolute ? '/' : '.';
  out[len] = '\0';
  for (int i = 0; i < k; i++) {
    size_t cl = strlen(comps[i]);
    if (len + 1 + cl >= PATH_MAX) return 0;
    if (!(absolute && len == 1)) out[len++] = '/';
    memcpy(out + len, comps[i], cl);
    len += cl;
    out[len] = '\0';
  }
  return 1;
}

/* `dir` followed by `/name`, into `out`, `dir` being canonical. */
static int mdk_path_append(char *out, const char *name) {
  size_t len = strlen(out), nl = strlen(name);
  int root = len == 1 && out[0] == '/';
  if (len + (root ? 0 : 1) + nl >= PATH_MAX) return 0;
  if (!root) out[len++] = '/';
  memcpy(out + len, name, nl + 1);
  return 1;
}

/* realpath(3), failing with EXDEV when the name it gives is not a name of the
 * file `p` reaches.  The kernel follows a link such as `/proc/<pid>/root` into
 * another process's file tree, and the link's text, which is what realpath
 * reads, names a place in this one. */
static int mdk_realpath(const char *p, char *out) {
  struct stat reached, named;
  if (realpath(p, out) == 0) return 0;
  if (stat(p, &reached) != 0 || stat(out, &named) != 0) return 0;
  if (reached.st_dev == named.st_dev && reached.st_ino == named.st_ino) return 1;
  errno = EXDEV;
  return 0;
}

static int mdk_fd_digit(char c) { return c >= '0' && c <= '9'; }

/* Whether `link`, a canonical path, is the link of one of this process's own
 * descriptors: `/proc/<pid>/fd/<n>` or `/proc/<pid>/task/<tid>/fd/<n>`.  No
 * program can make a link there.  The number is the one `/proc` gives this
 * process: where `/proc` was mounted for another PID namespace it is not
 * getpid's, and getpid's number names another process there. */
static int mdk_own_fd_link(const char *link) {
  char self[24], own[40];
  ssize_t got = readlink("/proc/self", self, sizeof self - 1);
  if (got <= 0) return 0;
  self[got] = '\0';
  int n = snprintf(own, sizeof own, "/proc/%s/", self);
  if (strncmp(link, own, (size_t)n) != 0) return 0;
  const char *rest = link + n;
  if (strncmp(rest, "task/", 5) == 0) {
    rest += 5;
    if (!mdk_fd_digit(*rest)) return 0;
    while (mdk_fd_digit(*rest)) rest++;
    if (*rest++ != '/') return 0;
  }
  if (strncmp(rest, "fd/", 3) != 0) return 0;
  rest += 3;
  if (!mdk_fd_digit(*rest)) return 0;
  while (mdk_fd_digit(*rest)) rest++;
  return *rest == '\0';
}

/* Whether the text of a descriptor's link, an absolute path, names a file
 * that was removed while the descriptor held it: Linux writes the path the
 * file had and ` (deleted)`, and that path leads nowhere, or to another file
 * made there since.  A path that cannot be searched is not known to be gone. */
static int mdk_fd_link_removed(const char *link, const char *target) {
  struct stat held, named;
  size_t n = strlen(target);
  if (n <= 10 || strcmp(target + n - 10, " (deleted)") != 0) return 0;
  if (stat(link, &held) != 0) return 0;
  if (stat(target, &named) != 0) return errno == ENOENT || errno == ENOTDIR;
  return held.st_dev != named.st_dev || held.st_ino != named.st_ino;
}

/* Linux names the file of an open descriptor that has no place in the
 * filesystem (a pipe, a socket, an anonymous inode) by a link whose target is
 * no path, such as `pipe:[4026]`; `/dev/stdin` reaches one through
 * `/proc/self/fd/0` when a pipe is on it.  The text alone does not show one,
 * since a program can make a link with any text: a descriptor's link reaches a
 * file while its text, read as a path, reaches none, and a link in the
 * filesystem reaches what its text reaches.  Such a link names a file the process
 * already holds, so the canonical form of a path that ends at one is the last
 * link on the way, in its canonical directory: `/proc/<pid>/fd/0`.  A file
 * whose name was removed while one of this process's own descriptors holds it
 * has the same form (`mdk_fd_link_removed`); a link of any other kind whose
 * text is a path is followed, since `/proc/<pid>/root` and its like lead
 * into the file tree another process sees.  Into `out`, or 0 when `p` does
 * not end at one.  canonPath in compiler/eval/eval.mdk follows the same
 * steps. */
static int mdk_canon_fd_link(const char *p, char *out) {
  char cur[PATH_MAX], dir[PATH_MAX], name[PATH_MAX], link[PATH_MAX], target[PATH_MAX];
  if (strlen(p) >= PATH_MAX) return 0;
  strcpy(cur, p);
  for (int hops = 0; hops < 40; hops++) {
    char *slash = strrchr(cur, '/');
    if (slash == 0) {
      strcpy(dir, ".");
      strcpy(name, cur);
    } else {
      strcpy(name, slash + 1);
      if (slash == cur) strcpy(dir, "/");
      else { *slash = '\0'; strcpy(dir, cur); }
    }
    if (name[0] == '\0' || strcmp(name, ".") == 0 || strcmp(name, "..") == 0) return 0;
    if (!mdk_realpath(dir, link) || !mdk_path_append(link, name)) return 0;
    ssize_t n = readlink(link, target, sizeof target - 1);
    if (n < 0) return 0;
    target[n] = '\0';
    if (target[0] == '/') {
      if (mdk_own_fd_link(link) && mdk_fd_link_removed(link, target)) {
        strcpy(out, link);
        return 1;
      }
      strcpy(cur, target);
    } else {
      struct stat held, named;
      strcpy(cur, link);
      char *end = strrchr(cur, '/');
      end[end == cur ? 1 : 0] = '\0';
      if (!mdk_path_append(cur, target)) return 0;
      if ((strstr(target, ":[") != 0 || strncmp(target, "anon_inode:", 11) == 0)
          && stat(link, &held) == 0 && stat(cur, &named) != 0) {
        strcpy(out, link);
        return 1;
      }
    }
  }
  return 0;
}

/* The canonical form of `p` into `out` (PATH_MAX bytes); 0 when it has none.
 * When every component resolves it is mdk_realpath.  Otherwise it is the
 * mdk_realpath of the longest prefix that resolves, followed by the remaining
 * components, which may not include `..` and whose first must be absent: an
 * entry that is present yet does not resolve is a dangling or looping symlink,
 * whose target could lie anywhere, or a file no name here reaches.  A path whose
 * links end at an open descriptor's file has the form `mdk_canon_fd_link` gives.  In entry mode the last component is
 * appended to its directory's canonical form unresolved, since unlink, rmdir,
 * rename and mkdir act on the entry, not on what it points to.  That holds
 * only for a path whose text ends in a name: after a trailing `/` or `.` the
 * system resolves the name before it, links included, so such a path has the
 * followed form in either mode. */
static int mdk_canon_path(const char *p, int entry, char *out) {
  char *comps[PATH_MAX / 2 + 1];
  char buf[PATH_MAX], probe[PATH_MAX];
  if (p[0] == '\0') return 0;
  int absolute = p[0] == '/';
  int n = mdk_path_components(p, buf, comps);
  if (n < 0) return 0;
  const char *slash = strrchr(p, '/');
  const char *leaf = slash ? slash + 1 : p;
  if (leaf[0] == '\0' || strcmp(leaf, ".") == 0) entry = 0;
  if (entry && n > 0 && strcmp(comps[n - 1], "..") != 0) {
    char last[PATH_MAX];
    strcpy(last, comps[n - 1]);
    if (!mdk_path_join(absolute, comps, n - 1, probe)) return 0;
    if (!mdk_canon_path(probe, 0, out)) return 0;
    return mdk_path_append(out, last);
  }
  int k = n;
  for (; k >= 0; k--) {
    if (!mdk_path_join(absolute, comps, k, probe)) return 0;
    if (mdk_realpath(probe, out)) break;
    struct stat reached;
    if (stat(probe, &reached) == 0) return k == n && mdk_canon_fd_link(p, out);
  }
  if (k < 0) return 0;
  if (k == n) return 1;
  for (int i = k; i < n; i++)
    if (strcmp(comps[i], "..") == 0) return 0;
  strcpy(probe, out);
  if (!mdk_path_append(probe, comps[k])) return 0;
  struct stat st;
  if (lstat(probe, &st) == 0) return 0;
  for (int i = k; i < n; i++)
    if (!mdk_path_append(out, comps[i])) return 0;
  return 1;
}

/* `p` as an absolute path by its text alone, as the checker reads a path: over
 * `cwd` when relative, with `.` and empty names dropped.  A `..` removes the
 * name before it only while that name is one of `cwd`'s own, which is no link,
 * and at the root it is dropped; any other `..` stays.  0 when the result
 * does not fit PATH_MAX.  What is written can be of any length: a path
 * longer than the system reads is judged by the place it names, as any
 * other is, and the system's answer for its length comes after. */
static int mdk_path_text(const char *cwd, const char *p, char *out) {
  char held[2 * PATH_MAX + 2];
  char *names[PATH_MAX];
  size_t cl = p[0] == '/' ? 0 : strlen(cwd), pl = strlen(p);
  char *buf = cl + pl + 2 > sizeof held ? (char *)malloc(cl + pl + 2) : held;
  if (!buf) return 0;
  memcpy(buf, cwd, cl);
  buf[cl] = '/';
  memcpy(buf + cl + 1, p, pl + 1);
  int n = 0, own = 0, fits = 1;
  for (char *at = buf; *at;) {
    if (*at == '/') { at++; continue; }
    char *end = at + strcspn(at, "/");
    int last = *end == '\0';
    *end = '\0';
    if (strcmp(at, "..") == 0 && n <= own) {
      if (n > 0) n--;
      own = n;
    } else if (strcmp(at, ".") != 0) {
      /* More names than PATH_MAX bytes spell.  The count never falls from
       * here: a `..` removes only a name of `cwd`'s, and those are fewer. */
      if (n == PATH_MAX) {
        fits = 0;
        break;
      }
      names[n++] = at;
      if (at < buf + cl) own = n;
    }
    if (last) break;
    at = end + 1;
  }
  size_t len = 0;
  for (int i = 0; fits && i < n; i++) {
    size_t nl = strlen(names[i]);
    if (len + nl + 2 > PATH_MAX) {
      fits = 0;
      break;
    }
    out[len++] = '/';
    memcpy(out + len, names[i], nl);
    len += nl;
  }
  if (fits) {
    if (n == 0) out[len++] = '/';
    out[len] = '\0';
  }
  if (buf != held) free(buf);
  return fits;
}

/* What follows the directory `root` in `text`, both from mdk_path_text; 0
 * when `text` is neither `root` nor beneath it. */
static const char *mdk_text_beneath(const char *text, const char *root) {
  size_t n = strlen(root);
  if (n == 1) return text + 1;
  if (strncmp(text, root, n) != 0) return 0;
  if (text[n] == '\0') return "";
  return text[n] == '/' ? text + n + 1 : 0;
}

/* Whether the path, as written, names a directory by what it leads to: 2
 * when its last name is `.`, whatever `/` follows it, and else 1 when it ends
 * in `/`; mdk_path_text drops both.  The system then follows the name before,
 * and no call on such a path is one on an entry.  The two differ in one
 * answer: a file made by a path whose last name is no `.` and that ends in
 * `/` is EISDIR whatever is there.  0 for any other path. */
static int mdk_text_names_directory(const char *p) {
  const char *end = p + strlen(p), *last = end;
  while (last > p && last[-1] == '/') last--;
  if (last == p) return end > p;
  if (last[-1] == '.' && (last - p == 1 || last[-2] == '/')) return 2;
  return last < end;
}

/* Whether the absolute text `t` is `dir` or lies under it. */
static int mdk_text_under(const char *t, const char *dir) {
  size_t n = strlen(dir);
  return strncmp(t, dir, n) == 0 && (t[n] == '/' || t[n] == '\0');
}

/* Whether the absolute text `t` lies under /proc, or is one of the names /dev
 * has for this process's own descriptors: there a link is not an ordinary
 * link.  The rest of /dev is ordinary, /dev/shm included. */
static int mdk_text_special(const char *t) {
  return mdk_text_under(t, "/proc") || mdk_text_under(t, "/dev/fd")
         || mdk_text_under(t, "/dev/stdin") || mdk_text_under(t, "/dev/stdout")
         || mdk_text_under(t, "/dev/stderr");
}

/* One grant element as the file system reads it, its links followed.  `kind`
 * is 0 for `*` alone, 1 for a pattern and 2 for an exact element.  A pattern's
 * `followed` is the text an admitted path begins with, and `named` is the
 * pattern's directory when its stem is empty, which the pattern also admits.
 * An exact element's `followed` is its canonical form and `named` that form
 * taken as an entry's, which is resolved only when `entry` asks for it.
 * Either is absent when it does not resolve.  An exact element, or a pattern's
 * directory, with no canonical form whose path goes through a link with no
 * target has `pointed` (mdk_pointed_place).
 *
 * `text` is the element as it is written, with nothing read: a pattern's
 * directory or an exact element, empty when it is too long to be a path.
 * `stem` is a pattern's, and `dir` its directory's canonical path. */
struct mdk_element_form {
  int kind, has_followed, has_named, has_dir, has_pointed;
  char followed[PATH_MAX], named[PATH_MAX], dir[PATH_MAX], text[PATH_MAX];
  char pointed[PATH_MAX];
  char stem[NAME_MAX + 1];
};

/* The kind, `text` and `stem` of an element, with nothing read. */
static void mdk_element_parse(const char *elem, long long elem_len,
                              struct mdk_element_form *form) {
  form->kind = 2;
  form->has_followed = form->has_named = form->has_dir = form->has_pointed = 0;
  form->text[0] = form->stem[0] = '\0';
  if (elem_len >= PATH_MAX) return;
  memcpy(form->text, elem, (size_t)elem_len);
  form->text[elem_len] = '\0';
  if (elem_len == 0 || form->text[elem_len - 1] != '*') return;
  form->text[elem_len - 1] = '\0';
  if (form->text[0] == '\0') { form->kind = 0; return; }
  form->kind = 1;
  char *slash = strrchr(form->text, '/');
  const char *stem = slash ? slash + 1 : form->text;
  /* No name begins with a stem longer than a name can be. */
  if (strlen(stem) > NAME_MAX) { form->kind = 2; form->text[0] = '\0'; return; }
  strcpy(form->stem, stem);
  if (slash == 0) strcpy(form->text, ".");
  else if (slash == form->text) strcpy(form->text, "/");
  else *slash = '\0';
}

static int mdk_pointed_place(const char *p, int entry, char *out);

static void mdk_element_resolve(const char *elem, long long elem_len, int entry,
                                struct mdk_element_form *form) {
  mdk_element_parse(elem, elem_len, form);
  if (form->kind == 0 || (form->kind == 2 && elem_len >= PATH_MAX)) return;
  if (form->kind == 1) {
    if (!mdk_canon_path(form->text, 0, form->followed)) {
      form->has_pointed = mdk_pointed_place(form->text, 0, form->pointed);
      return;
    }
    strcpy(form->dir, form->followed);
    form->has_dir = 1;
    if (form->stem[0] == '\0') {
      strcpy(form->named, form->followed);
      form->has_named = 1;
    }
    form->has_followed = mdk_path_append(form->followed, form->stem);
    return;
  }
  form->has_followed = mdk_canon_path(form->text, 0, form->followed);
  form->has_named = entry && mdk_canon_path(form->text, 1, form->named);
  form->has_pointed = !form->has_followed && mdk_pointed_place(form->text, 0, form->pointed);
}

/* Whether a resolved element admits the canonical path `canon`.  `entry` says
 * `canon` was taken as an entry's (its last component not followed): an exact
 * element then also admits the entry it names, so a grant naming a link admits
 * the extern that removes or inspects that link. */
static int mdk_form_admits(int kind, const char *followed, const char *named,
                           const char *canon, int entry) {
  if (kind == 0) return 1;
  if (kind == 1) {
    if (named && strcmp(canon, named) == 0) return 1;
    return followed && strncmp(canon, followed, strlen(followed)) == 0;
  }
  if (followed && strcmp(followed, canon) == 0) return 1;
  return entry && named && strcmp(named, canon) == 0;
}

/* Whether one grant element, resolved now, admits `canon`. */
static int mdk_element_admits(const char *elem, long long elem_len, const char *canon,
                              int entry) {
  struct mdk_element_form form;
  mdk_element_resolve(elem, elem_len, entry, &form);
  return mdk_form_admits(form.kind, form.has_followed ? form.followed : 0,
                         form.has_named ? form.named : 0, canon, entry);
}

/* Whether the path `written`, its links followed, is the file `st` describes. */
static int mdk_leads_to(const char *written, const struct stat *st) {
  struct stat named;
  return stat(written, &named) == 0 && named.st_dev == st->st_dev && named.st_ino == st->st_ino;
}

/* Whether the absolute path `text` names the entry `name` of the directory
 * `holder` describes: the same last name, in a directory that leads there.  A
 * text whose last name is a link to the entry names the link. */
static int mdk_text_names(const char *text, const char *name, const struct stat *holder) {
  const char *slash = strrchr(text, '/');
  char above[PATH_MAX];
  size_t al = slash == text ? 1 : (size_t)(slash - text);
  memcpy(above, text, al);
  above[al] = '\0';
  return strcmp(slash + 1, name) == 0 && mdk_leads_to(above, holder);
}

/* The performed log.  When MEDAKA_PERFORMED_LOG names a file, an engine
 * appends one line for each extern call a program makes, and this file one
 * `refused` line for each call it did not make (one it refused by its
 * authority or for a NUL in a name, and a file call whose path the system
 * failed to walk), so that a test can compare what a run performed with the manifest the
 * checker derived for the program (compiler/tools/containment_gate_test.mdk
 * states the line format).
 * The variable is read once.  A file that cannot be opened ends the process:
 * a run that was asked for a log and wrote none would read as a run that
 * performed nothing.  Each line is one write to a descriptor opened O_APPEND,
 * so a child that inherits the variable does not split another's line. */
static int mdk_performed_fd = -2; /* -2: the variable is unread; -1: no log */

int mdk_performed_on(void) {
  if (mdk_performed_fd != -2) return mdk_performed_fd >= 0;
  const char *path = getenv("MEDAKA_PERFORMED_LOG");
  if (!path || !*path) { mdk_performed_fd = -1; return 0; }
  mdk_performed_fd =
      open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
  if (mdk_performed_fd < 0) {
    fprintf(stderr, "medaka: cannot open MEDAKA_PERFORMED_LOG %s: %s\n", path,
            strerror(errno));
    _exit(1);
  }
  mdk_performed_line("log 1\n", 6);
  return 1;
}

/* The log's line for one call of the extern `name`: `call`, the name, then one
 * field for each of `count` String cells, tab-separated: the arguments that
 * the extern's effect row names, in the row's order.  A field is `=` and the
 * text.  A byte below 0x20, a backslash and 0x7f are written \xHH, so a field
 * holds no tab and no newline.  Text past MDK_PERFORMED_TEXT_MAX bytes is cut
 * and its field begins `+` in place of `=`. */
#define MDK_PERFORMED_TEXT_MAX 4096

/* Every host operation a program performs, counted before it acts. */
static long long mdk_host_operations;

/* The stall report.  MEDAKA_ASYNC_STALL_MS=N, N a positive integer, has
 * `mdk_io_watch` report a gap of more than N ms between two of its calls while
 * tasks wait on descriptors; anything else leaves it off.  A program none of
 * whose tasks waits on a descriptor never calls `ioWatch`, so nothing is
 * reported for it.  -1: the variable is unread; 0: off. */
static long long mdk_stall_limit_ms = -1;

/* Of this thread, since `mdk_io_watch` last returned: the extern performed last
 * and when, and the extern that began the longest stretch and how long it was.
 * The names are the string literals `mdk_performed_extern` is given. */
static _Thread_local const char *mdk_stall_last_name, *mdk_stall_longest_name;
static _Thread_local long long mdk_stall_last_ns, mdk_stall_longest_ns;

static long long mdk_stall_now_ns(void) {
  struct timespec t = {0, 0};
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (long long)t.tv_sec * 1000000000 + t.tv_nsec;
}

static long long mdk_stall_limit(void) {
  long long limit = __atomic_load_n(&mdk_stall_limit_ms, __ATOMIC_RELAXED);
  if (limit >= 0) return limit;
  const char *text = getenv("MEDAKA_ASYNC_STALL_MS");
  limit = 0;
  for (const char *c = text ? text : ""; *c; c++) {
    if (*c < '0' || *c > '9') { limit = 0; break; }
    /* Capped where the limit in nanoseconds still fits. */
    if (limit < 100000000000) limit = 10 * limit + (*c - '0');
  }
  __atomic_store_n(&mdk_stall_limit_ms, limit, __ATOMIC_RELAXED);
  return limit;
}

/* Ends the stretch of the extern performed last and begins one for `name`. */
static void mdk_stall_note(const char *name) {
  if (!mdk_stall_limit()) return;
  long long now = mdk_stall_now_ns();
  if (mdk_stall_last_name && now - mdk_stall_last_ns >= mdk_stall_longest_ns) {
    mdk_stall_longest_name = mdk_stall_last_name;
    mdk_stall_longest_ns = now - mdk_stall_last_ns;
  }
  mdk_stall_last_name = name;
  mdk_stall_last_ns = now;
}

void mdk_performed_extern(const char *name, int count, ...) {
  __atomic_add_fetch(&mdk_host_operations, 1, __ATOMIC_RELAXED);
  if (__builtin_expect(__atomic_load_n(&mdk_stall_limit_ms, __ATOMIC_RELAXED) != 0, 0))
    mdk_stall_note(name);
  if (!mdk_performed_on()) return;
  static const char hex[] = "0123456789abcdef";
  size_t name_length = strlen(name);
  char *line = malloc(6 + name_length + (size_t)count * (2 + 4 * MDK_PERFORMED_TEXT_MAX));
  if (!line) return;
  size_t at = 5;
  memcpy(line, "call\t", 5);
  memcpy(line + at, name, name_length);
  at += name_length;
  va_list cells;
  va_start(cells, count);
  for (int i = 0; i < count; ++i) {
    const long long *cell = (const long long *)va_arg(cells, long long);
    const unsigned char *bytes = (const unsigned char *)cell + 24;
    size_t length = cell[1] < 0 ? 0 : (size_t)cell[1];
    line[at++] = '\t';
    line[at++] = length > MDK_PERFORMED_TEXT_MAX ? '+' : '=';
    if (length > MDK_PERFORMED_TEXT_MAX) length = MDK_PERFORMED_TEXT_MAX;
    for (size_t k = 0; k < length; ++k) {
      unsigned char byte = bytes[k];
      if (byte < 0x20 || byte == '\\' || byte == 0x7f) {
        line[at++] = '\\';
        line[at++] = 'x';
        line[at++] = hex[byte >> 4];
        line[at++] = hex[byte & 15];
      } else {
        line[at++] = (char)byte;
      }
    }
  }
  va_end(cells);
  line[at++] = '\n';
  mdk_performed_line(line, at);
  free(line);
}

void mdk_performed_line(const char *line, size_t length) {
  if (!mdk_performed_on()) return;
  while (length > 0) {
    ssize_t written = write(mdk_performed_fd, line, length);
    if (written < 0 && errno == EINTR) continue;
    if (written <= 0) return;
    line += written;
    length -= (size_t)written;
  }
}

/* The refusal message for `path` under `grant`: `resolved` says the path had a
 * canonical form.  A path without one (a dangling link, such as /dev/stdin
 * with fd 0 closed, or `..` past a missing directory) is refused too, and the
 * message says so rather than calling it outside the grant. */
static long long mdk_refusal(long long path, long long grant, int resolved) {
  long long msg = mdk_string_append(
      path, mdk_str_cstr(resolved ? " is outside the granted authority ["
                                  : " cannot be resolved to a real path, so the granted authority ["));
  for (long long g = grant; g != mdk_nil(); g = ((const long long *)g)[2]) {
    if (g != grant) msg = mdk_string_append(msg, mdk_str_cstr(", "));
    msg = mdk_string_append(msg, mdk_str_cstr("\""));
    msg = mdk_string_append(msg, ((const long long *)g)[1]);
    msg = mdk_string_append(msg, mdk_str_cstr("\""));
  }
  return mdk_string_append(msg, mdk_str_cstr(resolved ? "]" : "] cannot admit it"));
}

/* Whether the grant made at a call, its elements resolved now, admits the
 * canonical path `canon`. */
static int mdk_grant_admits(long long grant, const char *canon, int entry) {
  if (grant == mdk_nil()) return 1;
  for (long long g = grant; g != mdk_nil(); g = ((const long long *)g)[2]) {
    long long s = ((const long long *)g)[1];
    if (mdk_element_admits((const char *)s + 24, ((const long long *)s)[1], canon, entry))
      return 1;
  }
  return 0;
}

static _Thread_local struct mdk_file_bound *mdk_file_bounds;
static const long long mdk_file_bound_unit = 1;

static int mdk_same_file_grant(long long a, long long b) {
  while (a != b) {
    if (a == mdk_nil() || b == mdk_nil()) return 0;
    if (mdk_string_eq(((const long long *)a)[1], ((const long long *)b)[1]) != 3)
      return 0;
    a = ((const long long *)a)[2];
    b = ((const long long *)b)[2];
  }
  return 1;
}

static char *mdk_form_text(int present, const char *text) {
  if (!present) return 0;
  size_t n = strlen(text) + 1;
  char *copy = GC_malloc_atomic(n);
  memcpy(copy, text, n);
  return copy;
}

static void mdk_fixed_leave(struct mdk_fixed_element *fixed, int kind);
static const char *mdk_way_links(const char *text);
static struct mdk_fixed_element *mdk_fix_elements(int kind, long long grant) {
  long long count = 0, i = 0;
  for (long long g = grant; g != mdk_nil(); g = ((const long long *)g)[2]) count++;
  struct mdk_fixed_element *fixed = mdk_alloc_private((long long)((size_t)(count + 1) * sizeof(*fixed)));
  char cwd[PATH_MAX], text[PATH_MAX];
  int placed = getcwd(cwd, sizeof cwd) != 0;
  for (long long g = grant; g != mdk_nil(); g = ((const long long *)g)[2], i++) {
    long long s = ((const long long *)g)[1];
    struct mdk_element_form form;
    mdk_element_resolve((const char *)s + 24, ((const long long *)s)[1], 1, &form);
    char *followed = mdk_form_text(form.has_followed, form.followed);
    char *named = mdk_form_text(form.has_named, form.named);
    int written = form.kind != 0 && form.text[0] != '\0' && (placed || form.text[0] == '/')
                  && mdk_path_text(cwd, form.text, text);
    char *written_text = mdk_form_text(written, text);
    char *dir = mdk_form_text(form.has_dir, form.dir);
    char *stem = mdk_form_text(form.kind == 1, form.stem);
    char *pointed = mdk_form_text(form.has_pointed, form.pointed);
    fixed[i].kind = form.kind;
    fixed[i].followed = followed;
    fixed[i].named = named;
    fixed[i].written = written_text;
    fixed[i].dir = dir;
    fixed[i].stem = stem;
    fixed[i].pointed = pointed;
    fixed[i].returns = 0;
    const char *led = form.kind == 2 ? followed : dir;
    /* Under `/proc` and a descriptor's name a link's text is the system's. */
    int linked = written && !(led && strcmp(led, text) == 0)
                 && !mdk_text_special(led ? led : pointed ? pointed : text);
    fixed[i].links = linked ? mdk_way_links(text) : 0;
    mdk_gc_wb_private(fixed);
  }
  fixed[count].kind = -1;
  mdk_fixed_leave(fixed, kind);
  return fixed;
}

/* The list a program name is looked up in: PATH, or the system's own when it
 * is unset.  `standard` holds the latter. */
static const char *mdk_search_path(char *standard, size_t size) {
  const char *path = getenv("PATH");
  if (path) return path;
  size_t n = confstr(_CS_PATH, standard, size);
  return n > 0 && n <= size ? standard : "/bin:/usr/bin";
}

/* The directory `*at` starts with into `dir`, `*at` moved past it; 0 at the end
 * of the list.  One too long to be a path is given as empty with *fits 0. */
static int mdk_search_next(const char **at, char *dir, int *fits) {
  if (!*at) return 0;
  const char *end = strchr(*at, ':');
  size_t n = end ? (size_t)(end - *at) : strlen(*at);
  *fits = n < PATH_MAX;
  if (n == 0) strcpy(dir, ".");
  else if (*fits) { memcpy(dir, *at, n); dir[n] = '\0'; }
  *at = end ? end + 1 : 0;
  return 1;
}

/* The program file a name without a `/` stands for, into `file`: that of the
 * first directory of the list that holds a regular file of that name this
 * process may execute, an empty directory being the working one.  The search
 * does not go on past that file when the system starts nothing by it, where a
 * search made by the system (posix_spawnp, execvp) does.  Otherwise 0,
 * with errno the reason a search that fails gives: EACCES when some directory
 * holds the name, else ENOENT. */
static int mdk_find_program(const char *name, char *file) {
  char standard[256], dir[PATH_MAX];
  int held = 0, fits;
  if (name[0] == '\0') { errno = ENOENT; return 0; }
  const char *at = mdk_search_path(standard, sizeof standard);
  while (mdk_search_next(&at, dir, &fits)) {
    struct stat st;
    if (!fits || !mdk_path_append(dir, name)) continue;
    if (stat(dir, &st) != 0) { if (errno == EACCES) held = 1; continue; }
    if (S_ISREG(st.st_mode) && faccessat(AT_FDCWD, dir, X_OK, AT_EACCESS) == 0) {
      strcpy(file, dir);
      return 1;
    }
    held = 1;
  }
  errno = held ? EACCES : ENOENT;
  return 0;
}

/* The file a start by name runs, for a caller in another unit: what PATH
 * gives, in the canonical form a judged program has. A relative or empty PATH
 * entry gives a relative path, and the child changes directory before it
 * executes, so the path is fixed here, from this program's directory. */
int mdk_program_file(const char *name, char *file) {
  char found[PATH_MAX];
  if (!mdk_find_program(name, found)) return 0;
  if (mdk_canon_path(found, 0, file)) return 1;
  errno = ENOENT;
  return 0;
}

/* The elements of an `Exec` authority as the file system reads them now.  One
 * with a `/` before any trailing `*` is a path, read as a file element is.  An
 * exact name is the file PATH gives for it, and a pattern `s*` is, for each
 * directory `d` of PATH, the files of `d` itself whose names begin with `s`
 * (MDK_NAME_FILES): a name holds no `/`, so nothing under a directory of `d`
 * is one of them.  Either also has a form of its text, MDK_NAME_EXACT or
 * MDK_NAME_PATTERN, for a name that leads to no program. */
enum { MDK_NAME_EXACT = 3, MDK_NAME_PATTERN = 4, MDK_NAME_FILES = 5 };

struct mdk_program_forms { size_t count, room; struct mdk_fixed_element *at; };

/* `written` and `dir` are strings of the collector's, or NULL. */
static void mdk_program_path(struct mdk_program_forms *forms, int kind, const char *followed,
                             const char *named, const char *written, const char *dir,
                             int returns, const char *links) {
  if (forms->count == forms->room) {
    size_t room = forms->room ? 2 * forms->room : 4;
    struct mdk_fixed_element *wider = mdk_alloc_private((long long)(room * sizeof *wider));
    if (forms->count) memcpy(wider, forms->at, forms->count * sizeof *wider);
    forms->at = wider; forms->room = room;
  }
  char *followed_text = followed ? mdk_form_text(1, followed) : 0;
  char *named_text = named ? mdk_form_text(1, named) : 0;
  forms->at[forms->count++] = (struct mdk_fixed_element){
      .kind = kind, .followed = followed_text, .named = named_text,
      .written = written, .dir = dir, .returns = returns, .links = links};
  mdk_gc_wb_private(forms->at);
}

static void mdk_program_form(struct mdk_program_forms *forms, int kind,
                             const char *followed, const char *named) {
  mdk_program_path(forms, kind, followed, named, 0, 0, 0, 0);
}

/* ── The way to a program ─────────────────────────────────────────────────────
 *
 * A program is judged by where its path leads, and the links on the way are
 * the system's own as often as not: `/usr/bin/awk` is a link to
 * `/etc/alternatives/awk`, a link back to `/usr/bin/mawk`.  So the way may
 * leave a bound and come back, where a file's may not (mdk_walk_beneath).
 *
 * One way back is refused.  A link `in/l -> ../out/d/../../in/kept` names
 * `in/kept` if `out/d` is a directory and nothing if it is not, so a program
 * that may make a link in `in` could ask of any place at all whether it is
 * there.  What sets it apart is that one link's text enters a name and then
 * leaves it by a `..`.  The `..` a target begins with leave only the directories
 * the link itself is in, which its being read has shown to be there. */
#define MDK_WAY_LINKS 40 /* the system's own limit */
struct mdk_way {
  int returns;        /* a `..` left a name that the same text had entered */
  int strays;         /* ... and that name was outside the authority asked about */
  int leaves;         /* the text of a link the authority knows of says as much by itself */
  int changed;        /* a link is none of those the way was to pass */
  char at[PATH_MAX];  /* where the way leads, the absent names on it kept */
  char *links;        /* the links passed: of each its place and its text, a NUL after both */
  size_t links_size;
};

/* Whether the authority tells already that the directory `dir` is there, or
 * admits what is in it: one under a pattern, or on the canonical way to an
 * element. */
static int mdk_program_dir_known(const struct mdk_fixed_element *forms, const char *dir) {
  for (const struct mdk_fixed_element *f = forms; f->kind >= 0; f++) {
    if (f->kind == 0) return 1;
    const char *place = f->dir ? f->dir : f->kind == 2 ? f->followed : 0;
    if (place && mdk_text_beneath(place, dir)) return 1;
    if (f->kind == 1 && f->followed && strncmp(dir, f->followed, strlen(f->followed)) == 0)
      return 1;
  }
  return 0;
}

/* Whether the text `target` of a link in the directory `holder` enters a name
 * outside the authority and leaves it by a `..`.  Nothing is read, so the
 * answer tells nothing but what the link says. */
static int mdk_target_leaves(const struct mdk_fixed_element *forms, const char *holder,
                             const char *target) {
  char at[PATH_MAX], name[NAME_MAX + 1];
  int entered = 0;
  strcpy(at, target[0] == '/' || !*holder ? "/" : holder);
  for (const char *t = target; *t;) {
    size_t n = strcspn(t, "/");
    int up = n == 2 && t[0] == '.' && t[1] == '.';
    if (n > NAME_MAX) return 0;
    if (up) {
      if (entered > 0 && entered-- && !mdk_program_dir_known(forms, at)) return 1;
      char *slash = strrchr(at, '/');
      slash[slash == at] = '\0';
    } else if (n > 0 && !(n == 1 && t[0] == '.')) {
      memcpy(name, t, n);
      name[n] = '\0';
      if (!mdk_path_append(at, name)) return 0;
      entered++;
    }
    t += n;
    if (*t) t++;
  }
  return 0;
}

/* Whether `links` (mdk_way) has the link at `at` with the text `target`. */
static int mdk_links_have(const char *links, const char *at, const char *target) {
  while (*links) {
    const char *said = links + strlen(links) + 1;
    if (strcmp(links, at) == 0 && strcmp(said, target) == 0) return 1;
    links = said + strlen(said) + 1;
  }
  return 0;
}

static void mdk_links_note(struct mdk_way *way, const char *target) {
  size_t held = way->links ? way->links_size : 0;
  size_t place = strlen(way->at) + 1, said = strlen(target) + 1;
  char *wider = GC_malloc_atomic(held + place + said + 1);
  if (held) memcpy(wider, way->links, held);
  memcpy(wider + held, way->at, place);
  memcpy(wider + held + place, target, said);
  way->links = wider;
  way->links_size = held + place + said;
  wider[way->links_size] = '\0';
}

/* Whether the text `target` of a link in the directory `holder` enters no name
 * but those on the way to `led`, a path with no link on it. */
static int mdk_target_toward(const char *led, const char *holder, const char *target) {
  char at[PATH_MAX], name[NAME_MAX + 1];
  strcpy(at, target[0] == '/' || !*holder ? "/" : holder);
  for (const char *t = target; *t;) {
    size_t n = strcspn(t, "/");
    if (n > NAME_MAX) return 0;
    if (n == 2 && t[0] == '.' && t[1] == '.') {
      char *slash = strrchr(at, '/');
      slash[slash == at] = '\0';
    } else if (n > 0 && !(n == 1 && t[0] == '.')) {
      memcpy(name, t, n);
      name[n] = '\0';
      if (!mdk_path_append(at, name) || !mdk_text_beneath(led, at)) return 0;
    }
    t += n;
    if (*t) t++;
  }
  return 1;
}

/* Walks the absolute path `text`, its links read one at a time as the system
 * reads them.  From a name that cannot be read on, the rest is taken by its
 * text, so an absent directory and a present one give one answer.  A way the
 * buffers do not hold strays.
 *
 * With `kept`, links as `links` holds them, and the place `led` they led to, the
 * walk ends at the first link that is none of those and names anything but the
 * way to `led`, before its target is looked at. */
static void mdk_program_way(const char *text, const struct mdk_fixed_element *forms,
                            const char *kept, const char *led, struct mdk_way *way) {
  char pending[2 * PATH_MAX + 2], target[PATH_MAX];
  size_t len = 0;
  int leading = 0, links = 0, blind = 0, known = forms != 0;
  way->returns = way->strays = way->leaves = way->changed = 0;
  way->links = 0;
  strcpy(way->at, "/");
  snprintf(pending, sizeof pending, "%s", text);
  for (char *at = pending; *at;) {
    if (*at == '/') { at++; continue; }
    size_t n = strcspn(at, "/");
    char *name = at;
    at += n;
    if (*at) *at++ = '\0';
    if (strcmp(name, ".") == 0) continue;
    if (strcmp(name, "..") == 0) {
      if (leading > 0) leading--;
      else {
        way->returns = 1;
        if (forms && !mdk_program_dir_known(forms, way->at)) { way->strays = 1; return; }
      }
      char *slash = strrchr(way->at, '/');
      slash[slash == way->at] = '\0';
      continue;
    }
    size_t held = strlen(way->at);
    if (!mdk_path_append(way->at, name)) goto lost;
    struct stat st;
    if (blind) continue;
    if (lstat(way->at, &st) != 0) { blind = 1; continue; }
    if (!S_ISLNK(st.st_mode)) continue;
    ssize_t got = ++links > MDK_WAY_LINKS ? -1 : readlink(way->at, target, sizeof target - 1);
    if (got <= 0) { blind = 1; continue; }
    target[got] = '\0';
    if (!kept && !forms) mdk_links_note(way, target);
    int ours = !kept || mdk_links_have(kept, way->at, target);
    len = strlen(at);
    if ((size_t)got + 1 + len >= sizeof pending) goto lost;
    /* The target takes the link's place, before what is left of the path. */
    memmove(pending + got + 1, at, len + 1);
    memcpy(pending, target, (size_t)got);
    pending[got] = '/';
    at = pending;
    /* `held` is the length of the directory the link is in.  A link the
     * authority does not know of ends what may be told. */
    way->at[held] = '\0';
    if (!ours && !mdk_target_toward(led, way->at, target)) { way->changed = 1; return; }
    known = known && mdk_program_dir_known(forms, way->at);
    if (known && mdk_target_leaves(forms, way->at, target)) way->leaves = 1;
    if (target[0] == '/') way->at[1] = '\0';
    for (const char *t = target; *t;) {
      size_t step = strcspn(t, "/");
      if (step == 2 && t[0] == '.' && t[1] == '.') leading++;
      else if (step > 1 || (step == 1 && t[0] != '.')) break;
      t += step;
      if (*t) t++;
    }
  }
  return;
lost:
  way->returns = way->strays = way->changed = 1;
}

/* The links on the way `text`, for an element to be fixed through them. */
static const char *mdk_way_links(const char *text) {
  struct mdk_way way;
  mdk_program_way(text, 0, 0, 0, &way);
  return way.links && !way.changed ? way.links : "";
}

/* Whether the way `text`, the element's spelling or the directory that holds
 * it, passes no link but those the element was fixed through, and links whose
 * text names nothing but the way to `led`, the element's own place.  Where a
 * link has any other text now the element no longer answers for the path, and
 * what the new text leads to is not looked at: that place can be outside every
 * bound, and whether the path still leads where it led would tell what is
 * there. */
static int mdk_way_kept(const struct mdk_fixed_element *e, const char *led, const char *text,
                        int holder) {
  if (!e->links) return 1;
  struct mdk_way way;
  char above[PATH_MAX];
  strcpy(above, text);
  if (holder) {
    char *slash = strrchr(above, '/');
    slash[slash == above] = '\0';
  }
  mdk_program_way(above, 0, e->links, led ? led : "/", &way);
  return !way.changed;
}

/* Whether the way to the program path `text` strays from the authority.  An
 * element spelled through such a link of its own is the authority's to name,
 * so the names its spelling passes are not asked about while the path passes
 * them as the element does, by the links it was fixed through.  `leaves` is set
 * when a link's text alone says so (mdk_target_leaves). */
static int mdk_program_strays(const struct mdk_fixed_element *forms, const char *text,
                              int *leaves) {
  struct mdk_way way;
  *leaves = 0;
  char from[PATH_MAX];
  for (const struct mdk_fixed_element *f = forms; f->kind >= 0; f++) {
    if (f->kind == 0) return 0;
    const char *rest = f->returns && f->written ? mdk_text_beneath(text, f->written) : 0;
    const char *led = f->kind == 2 ? f->followed : f->dir;
    if (!rest || !mdk_way_kept(f, led, f->written, 0)) continue;
    if (f->kind == 2) {
      if (!*rest) return 0;
      continue;
    }
    if (!f->dir) continue;
    strcpy(from, f->dir);
    if (*rest && !mdk_path_append(from, rest)) continue;
    mdk_program_way(from, forms, 0, 0, &way);
    if (!way.strays) return 0;
  }
  mdk_program_way(text, forms, 0, 0, &way);
  *leaves = way.leaves;
  return way.strays;
}

/* Whether the `Exec` bounds in force let an element spelled `text` be fixed.
 * One whose way strays from a bound around it names no program: what it led to
 * would tell what stands outside that bound. */
static int mdk_program_judged(const char *text) {
  int leaves;
  for (struct mdk_file_bound *b = mdk_file_bounds; b; b = b->parent)
    if (b->kind == MDK_BOUND_EXEC && mdk_program_strays(b->fixed, text, &leaves)) return 0;
  return 1;
}

/* The form of an element that is a path, or the file PATH gives for a name.
 * `bound` says a bound is being entered with it, inside those in force. */
static void mdk_program_path_form(struct mdk_program_forms *forms, const char *elem,
                                  long long length, int bound) {
  struct mdk_element_form form;
  char cwd[PATH_MAX], text[PATH_MAX];
  mdk_element_resolve(elem, length, 0, &form);
  const char *led = form.kind == 2 ? (form.has_followed ? form.followed : 0)
                                   : (form.has_dir ? form.dir : 0);
  int returns = 0;
  const char *links = 0;
  int placed = form.kind != 0 && form.text[0] != '\0'
               && (form.text[0] == '/' || getcwd(cwd, sizeof cwd))
               && mdk_path_text(form.text[0] == '/' ? "" : cwd, form.text, text);
  if (placed && !(led && strcmp(text, led) == 0)) {
    struct mdk_way way;
    mdk_program_way(text, 0, 0, 0, &way);
    returns = way.returns;
    if (returns) links = way.links && !way.changed ? way.links : "";
    if (returns && bound && !mdk_program_judged(text)) {
      mdk_program_form(forms, form.kind, 0, 0);
      return;
    }
  }
  char *written = mdk_form_text(placed, text);
  char *dir = mdk_form_text(form.has_dir, form.dir);
  mdk_program_path(forms, form.kind, form.has_followed ? form.followed : 0,
                   form.has_named ? form.named : 0, written, dir, returns, links);
}

/* `found`, which a directory of PATH gives, with that directory in its
 * canonical form: how PATH spells a directory is the host's to say, and the
 * way to a program it gives begins in the directory. */
static void mdk_program_placed(char *found) {
  char dir[PATH_MAX], name[PATH_MAX], canon[PATH_MAX];
  const char *slash = strrchr(found, '/');
  if (!slash) return;
  strcpy(name, slash + 1);
  memcpy(dir, found, (size_t)(slash - found));
  dir[slash - found] = '\0';
  if (!mdk_canon_path(dir[0] ? dir : "/", 0, canon) || !mdk_path_append(canon, name)) return;
  strcpy(found, canon);
}

/* The form of the name pattern `dir/stem*`, `dir` a directory of PATH: the
 * files of `dir` whose names begin with `stem`. */
static void mdk_program_files_form(struct mdk_program_forms *forms, const char *pattern) {
  struct mdk_element_form form;
  mdk_element_resolve(pattern, (long long)strlen(pattern), 0, &form);
  if (form.kind != 1 || !form.has_followed) return;
  char *dir = mdk_form_text(form.has_dir, form.dir);
  mdk_program_path(forms, MDK_NAME_FILES, form.followed, 0, 0, dir, 0, 0);
}

static struct mdk_fixed_element *mdk_fix_programs(long long grant, int bound) {
  struct mdk_program_forms forms = {0, 0, 0};
  for (long long g = grant; g != mdk_nil(); g = ((const long long *)g)[2]) {
    long long cell = ((const long long *)g)[1];
    const char *text = (const char *)cell + 24;
    long long length = ((const long long *)cell)[1];
    char name[PATH_MAX], file[PATH_MAX];
    if (length <= 0 || length >= PATH_MAX - 1 || memchr(text, 0, (size_t)length)) continue;
    if ((length == 1 && text[0] == '*') || memchr(text, '/', (size_t)length)) {
      mdk_program_path_form(&forms, text, length, bound);
      continue;
    }
    memcpy(name, text, (size_t)length);
    name[length] = '\0';
    if (name[length - 1] != '*') {
      if (mdk_find_program(name, file)) {
        mdk_program_placed(file);
        mdk_program_path_form(&forms, file, (long long)strlen(file), bound);
      }
      mdk_program_form(&forms, MDK_NAME_EXACT, 0, name);
      continue;
    }
    char standard[256];
    int fits;
    const char *at = mdk_search_path(standard, sizeof standard);
    while (mdk_search_next(&at, file, &fits))
      if (fits && mdk_path_append(file, name)) mdk_program_files_form(&forms, file);
    name[length - 1] = '\0';
    mdk_program_form(&forms, MDK_NAME_PATTERN, 0, name);
  }
  mdk_program_form(&forms, -1, 0, 0);
  return forms.at;
}

/* Whether some form admits the program file `canon`, or, when `canon` is NULL,
 * the name `name` that leads to none. */
static int mdk_program_admits(const struct mdk_fixed_element *forms, const char *canon,
                              const char *name) {
  for (const struct mdk_fixed_element *f = forms; f->kind >= 0; f++) {
    if (f->kind == 0) return 1;
    if (canon && f->kind < MDK_NAME_EXACT
        && mdk_form_admits(f->kind, f->followed, f->named, canon, 0)) return 1;
    if (canon && f->kind == MDK_NAME_FILES) {
      size_t stem = strlen(f->followed);
      if (strncmp(canon, f->followed, stem) == 0 && !strchr(canon + stem, '/')) return 1;
    }
    if (!canon && f->kind == MDK_NAME_EXACT && strcmp(f->named, name) == 0) return 1;
    if (!canon && f->kind == MDK_NAME_PATTERN && strncmp(name, f->named, strlen(f->named)) == 0)
      return 1;
  }
  return 0;
}

/* A host as the bounds compare it: its ASCII letters in lower case, without the
 * one dot that may end it when `whole`.  Nothing is decoded or looked up, so
 * another spelling of an address is another name. */
static char *mdk_host_normal(const char *text, size_t length, int whole) {
  char *normal = GC_malloc_atomic(length + 1);
  for (size_t i = 0; i < length; i++)
    normal[i] = text[i] >= 'A' && text[i] <= 'Z' ? (char)(text[i] + ('a' - 'A')) : text[i];
  if (whole && length > 1 && normal[length - 1] == '.') length--;
  normal[length] = '\0';
  return normal;
}

/* The elements of a `Net` authority: kind 0 for `*`, else MDK_NAME_EXACT or
 * MDK_NAME_PATTERN over the normal form.  The empty element and one holding a
 * NUL admit nothing and have no form. */
static struct mdk_fixed_element *mdk_fix_hosts(long long grant) {
  struct mdk_program_forms forms = {0, 0, 0};
  for (long long g = grant; g != mdk_nil(); g = ((const long long *)g)[2]) {
    long long cell = ((const long long *)g)[1];
    const char *text = (const char *)cell + 24;
    long long length = ((const long long *)cell)[1];
    if (length <= 0 || memchr(text, '\0', (size_t)length)) continue;
    if (text[length - 1] != '*')
      mdk_program_form(&forms, MDK_NAME_EXACT, 0, mdk_host_normal(text, (size_t)length, 1));
    else if (length == 1)
      mdk_program_form(&forms, 0, 0, 0);
    else
      mdk_program_form(&forms, MDK_NAME_PATTERN, 0,
                       mdk_host_normal(text, (size_t)length - 1, 0));
  }
  mdk_program_form(&forms, -1, 0, 0);
  return forms.at;
}

/* What a kind's elements are resolved against, so which forms they have. */
enum mdk_form_class { MDK_FORMS_FILES, MDK_FORMS_PROGRAMS, MDK_FORMS_HOSTS };

/* The forms last taken for a few grants, and the count of host operations when
 * each was taken.  A file's forms, and a program's, are taken inside the bounds
 * of their kind in force (mdk_fixed_leave, mdk_program_judged): `within` is the forms of the innermost of those, which
 * stand for the ones around it too, and `kind` is the kind where there is one. */
#define MDK_TAKEN_FORMS 8
static struct {
  long long grant, operations;
  enum mdk_form_class taken_as;
  int kind;
  struct mdk_fixed_element *within, *forms;
} mdk_taken_forms[MDK_TAKEN_FORMS];
static int mdk_taken_next;
static pthread_mutex_t mdk_taken_lock = PTHREAD_MUTEX_INITIALIZER;

/* A bound names the files its elements name when it is entered, and keeps
 * naming them: a program that may write a name one of its bounds is spelled
 * through could otherwise put a link there and move the bound, and so could a
 * child process or the host.  A loop that enters a bound and performs nothing
 * keeps the forms its first entry took, which are older and so no wider than
 * the program was started with.  A host's forms are its text's, which nothing
 * changes. */
static struct mdk_fixed_element *mdk_bound_forms(int kind, long long grant) {
  enum mdk_form_class taken_as = kind == MDK_BOUND_EXEC ? MDK_FORMS_PROGRAMS
                               : kind == MDK_BOUND_NET ? MDK_FORMS_HOSTS : MDK_FORMS_FILES;
  long long now = __atomic_load_n(&mdk_host_operations, __ATOMIC_RELAXED);
  struct mdk_fixed_element *forms = 0, *within = 0;
  if (taken_as != MDK_FORMS_HOSTS)
    for (struct mdk_file_bound *b = mdk_file_bounds; b && !within; b = b->parent)
      if (b->kind == kind) within = b->fixed;
  pthread_mutex_lock(&mdk_taken_lock);
  for (int i = 0; i < MDK_TAKEN_FORMS && !forms; i++)
    if (mdk_taken_forms[i].forms && mdk_taken_forms[i].taken_as == taken_as &&
        mdk_taken_forms[i].within == within && (!within || mdk_taken_forms[i].kind == kind) &&
        (mdk_taken_forms[i].operations == now || taken_as == MDK_FORMS_HOSTS) &&
        mdk_same_file_grant(mdk_taken_forms[i].grant, grant))
      forms = mdk_taken_forms[i].forms;
  pthread_mutex_unlock(&mdk_taken_lock);
  if (forms) return forms;
  forms = taken_as == MDK_FORMS_PROGRAMS ? mdk_fix_programs(grant, 1)
        : taken_as == MDK_FORMS_HOSTS ? mdk_fix_hosts(grant) : mdk_fix_elements(kind, grant);
  pthread_mutex_lock(&mdk_taken_lock);
  mdk_taken_forms[mdk_taken_next].grant = grant;
  mdk_taken_forms[mdk_taken_next].operations = now;
  mdk_taken_forms[mdk_taken_next].taken_as = taken_as;
  mdk_taken_forms[mdk_taken_next].kind = kind;
  mdk_taken_forms[mdk_taken_next].within = within;
  mdk_taken_forms[mdk_taken_next].forms = forms;
  mdk_taken_next = (mdk_taken_next + 1) % MDK_TAKEN_FORMS;
  pthread_mutex_unlock(&mdk_taken_lock);
  return forms;
}

/* The statics of this file that hold a value, at the close of region `g`: the
 * grants the forms cache compares the next one with, cell by cell. */
static void mdk_rgn_fwd_statics(struct mdk_rgn *g) {
  pthread_mutex_lock(&mdk_taken_lock);
  for (int i = 0; i < MDK_TAKEN_FORMS; i++)
    if (mdk_taken_forms[i].forms) mdk_taken_forms[i].grant = mdk_rgn_fwd(g, mdk_taken_forms[i].grant);
  pthread_mutex_unlock(&mdk_taken_lock);
}

struct mdk_file_bound *mdk_file_bound_checkpoint(void) {
  return mdk_file_bounds;
}

/* Whether entering the bound adds no restriction: it grants everything, or an
 * equal one is in force.  Emitted code asks before a call in tail position, which
 * stays a tail call when it does. */
long long mdk_file_bound_active(long long kind, long long grant) {
  if (grant == mdk_nil()) return 1;
  for (struct mdk_file_bound *b = mdk_file_bounds; b; b = b->parent)
    if (b->kind == (int)kind && mdk_same_file_grant(b->grant, grant))
      return 1;
  return 0;
}

/* ── A run's policy, handed to the kernel ─────────────────────────────────────
 *
 * The authority above is judged in this process, call by call.  A program the
 * run starts is another process and is judged by nothing here, so `medaka run
 * --policy` also gives the policy to the kernel, which holds this process and
 * every process it starts (docs/design/HOST-AUTHORITY-DESIGN.md, rule 2).
 * Linux: Landlock for files and programs, a system call filter for sockets.
 *
 * medakaConfineRun is bound by the run driver through the C FFI
 * (compiler/tools/run_cmd.mdk) and called once, before the program's
 * first step.  `profile` is lines, one grant each:
 *   R  W  X          FileRead, FileWrite, Exec granted whole
 *   r<e> w<e> x<e>   one element of the label
 *   N                some Net grant
 *   L                FileLink granted
 *   F                FFI performed (a built program's profile alone; no rule)
 *   P<f>             the policy's file, for what is said of a refusal; no rule
 * A label with no line is not granted.  The answer is "" when the profile
 * holds, "elsewhere" on a system with no such mechanism, "none" on a Linux
 * kernel that has no Landlock, "old" on one whose Landlock cannot keep a file
 * from being emptied (before Linux 6.2), "processor" where the system call
 * filter is not written for the machine, "filter" where nothing installs one
 * (valgrind is running the program, or the kernel has no seccomp filters),
 * "deep" inside as many profiles as the kernel stacks, and otherwise what
 * failed.
 *
 * The kernel reads a rule as a file or a whole directory, so the profile is
 * wider than the authority it comes from, never narrower where it can help it:
 *   a pattern `d/s*` is the directory `d`, and the directory that would hold
 *   `d` when `d` is not there yet;
 *   an exact FileWrite element is the directory holding it, since making or
 *   replacing one name needs the right to write the directory, and no rule
 *   when it names a directory that is there;
 *   an exact FileRead or Exec element is the file it names now, and nothing
 *   when no file is there; one that is also a FileWrite element, or that
 *   names no file yet where a FileWrite grant admits making it, is the
 *   directory holding it, so that the run can read or start what it wrote;
 *   FileWrite granted whole is every directory of `/` but `/proc` and `/sys`,
 *   and so is any write rule that would fall on `/`;
 *   a write rule on a directory lets it and the directories under it be
 *   listed: flushing a directory to disk opens it, and a held program that
 *   writes a file and renames it into place flushes the directory after;
 *   Exec granted whole is the right to execute any file, and so to read it:
 *   the kernel opens a program to read it, and has no right to execute alone.
 * Beside the grants every run may read the system's own directories and use
 * the common device files, and a run granted `Exec` may execute programs in
 * the system directories, which is what a started program needs before its
 * first line.  Every run may also read and write a temporary directory made
 * for it (medakaConfineTemp, below).
 *
 * A binary made by `medaka build` holds itself the same way, with no policy:
 * the build bakes in what its `main` is checked to perform, as a profile
 * (compiler/driver/confine_profile.mdk), and mdk_program_confine hands it
 * to the kernel before any thread but the collector's is made and before
 * `main` runs.  So the kernel holds a built program, the programs it starts
 * and the foreign code it calls to that row.  Code a linked library runs when
 * the program is loaded comes before all of this and is held by nothing.
 *
 * Such a program defines the two symbols below
 * (compiler/backend/llvm_emit.mdk, emitProgramProfile): the profile's text,
 * and the address of mdk_program_confine, through which main() calls it.  A
 * binary built with `--no-confine`, by another verb or from the seed defines
 * neither.  Nothing else names mdk_program_confine, so that binary links
 * none of the profile's code, and a program that holds itself does not link
 * with a runtime object that has no mdk_program_confine. */
#ifdef __APPLE__
/* Mach-O links no reference to a name that nothing defines.  There the
 * runtime defines both weakly, as no profile, and a program's own definitions
 * take their place. */
__attribute__((weak)) const char mdk_program_profile[1] = "";
__attribute__((weak)) void (*const mdk_program_confine_hook)(void) = 0;
#else
extern const char mdk_program_profile[] __attribute__((weak));
extern void (*const mdk_program_confine_hook)(void) __attribute__((weak));
#endif

/* Whether `profile` has a line that begins with `kind`. */
static int mdk_profile_has(const char *profile, char kind) {
  for (const char *line = profile; line && *line; line = strchr(line, '\n'), line += !!line)
    if (line[0] == kind) return 1;
  return 0;
}
#ifdef __linux__
static int mdk_confined; /* a profile holds this process */
#include <linux/seccomp.h>
#include <linux/filter.h>
#include <linux/audit.h>
#include <sys/prctl.h>
#include <sys/mman.h>
#include <stddef.h>
#ifndef MFD_CLOEXEC
#define MFD_CLOEXEC 1U
#endif
#ifndef __NR_io_uring_setup
#define __NR_io_uring_setup 425
#endif
#ifndef __NR_pidfd_getfd
#define __NR_pidfd_getfd 438
#endif

/* Landlock's interface, spelled here so that what a run gets depends on the
 * kernel it runs on and not on the headers the runtime was compiled with. */
#define MDK_LL_EXECUTE (1ULL << 0)
#define MDK_LL_WRITE_FILE (1ULL << 1)
#define MDK_LL_READ_FILE (1ULL << 2)
#define MDK_LL_READ_DIR (1ULL << 3)
#define MDK_LL_REMOVE_DIR (1ULL << 4)
#define MDK_LL_REMOVE_FILE (1ULL << 5)
#define MDK_LL_MAKE_CHAR (1ULL << 6)
#define MDK_LL_MAKE_DIR (1ULL << 7)
#define MDK_LL_MAKE_REG (1ULL << 8)
#define MDK_LL_MAKE_SOCK (1ULL << 9)
#define MDK_LL_MAKE_FIFO (1ULL << 10)
#define MDK_LL_MAKE_BLOCK (1ULL << 11)
#define MDK_LL_MAKE_SYM (1ULL << 12)
#define MDK_LL_REFER (1ULL << 13)     /* ABI 2 */
#define MDK_LL_TRUNCATE (1ULL << 14)  /* ABI 3 */
#define MDK_LL_IOCTL_DEV (1ULL << 15) /* ABI 5 */
#define MDK_LL_NET_BIND_TCP (1ULL << 0)    /* ABI 4 */
#define MDK_LL_NET_CONNECT_TCP (1ULL << 1) /* ABI 4 */
#define MDK_LL_SCOPE_ABSTRACT_SOCKET (1ULL << 0) /* ABI 6 */
#define MDK_LL_SCOPE_SIGNAL (1ULL << 1)          /* ABI 6 */
#define MDK_LL_CREATE_VERSION 1U /* landlock_create_ruleset's flags */
#define MDK_LL_CREATE_ERRATA 2U
/* The kernel carries the fix that lets one thread of a process signal another
 * across domains; without it a scoped thread cannot stop the world for the
 * collector. */
#define MDK_LL_ERRATUM_THREAD_SIGNAL 2U
#define MDK_LL_SYS_CREATE_RULESET 444
#define MDK_LL_SYS_ADD_RULE 445
#define MDK_LL_SYS_RESTRICT_SELF 446
struct mdk_ll_ruleset {
  uint64_t handled_access_fs, handled_access_net, scoped;
};
struct mdk_ll_path_beneath {
  uint64_t allowed_access;
  int32_t parent_fd;
} __attribute__((packed));

#if __has_include(<linux/landlock.h>)
#include <linux/landlock.h>
_Static_assert(MDK_LL_EXECUTE == LANDLOCK_ACCESS_FS_EXECUTE, "landlock");
_Static_assert(MDK_LL_READ_DIR == LANDLOCK_ACCESS_FS_READ_DIR, "landlock");
_Static_assert(MDK_LL_MAKE_SYM == LANDLOCK_ACCESS_FS_MAKE_SYM, "landlock");
_Static_assert(sizeof(struct mdk_ll_path_beneath) == sizeof(struct landlock_path_beneath_attr),
               "landlock");
#ifdef SYS_landlock_create_ruleset
_Static_assert(MDK_LL_SYS_CREATE_RULESET == SYS_landlock_create_ruleset, "landlock");
_Static_assert(MDK_LL_SYS_RESTRICT_SELF == SYS_landlock_restrict_self, "landlock");
#endif
#endif

#define MDK_LL_READ (MDK_LL_READ_FILE | MDK_LL_READ_DIR)
#define MDK_LL_WRITE                                                           \
  (MDK_LL_WRITE_FILE | MDK_LL_TRUNCATE | MDK_LL_MAKE_REG | MDK_LL_MAKE_DIR |   \
   MDK_LL_REMOVE_FILE | MDK_LL_REMOVE_DIR | MDK_LL_MAKE_FIFO |                 \
   MDK_LL_MAKE_SOCK | MDK_LL_REFER)
#define MDK_LL_ON_A_FILE                                                       \
  (MDK_LL_EXECUTE | MDK_LL_WRITE_FILE | MDK_LL_READ_FILE | MDK_LL_TRUNCATE |   \
   MDK_LL_IOCTL_DEV)
#define MDK_LL_ALL                                                             \
  (MDK_LL_READ | MDK_LL_WRITE | MDK_LL_EXECUTE | MDK_LL_MAKE_CHAR |            \
   MDK_LL_MAKE_BLOCK | MDK_LL_MAKE_SYM | MDK_LL_IOCTL_DEV)

/* The profile being built. */
static int mdk_confine_ruleset = -1;
static uint64_t mdk_confine_handled;
static const char *mdk_confine_profile;
static char mdk_confine_failure[256];

/* The files and directories the profile gives the right to execute, by device
 * and inode as the kernel holds them, and the policy it was made from, NULL
 * where a built program's own row was.  They say after the fact whether the
 * profile refused a start: the kernel answers EACCES for that as for
 * any other reason.  `lost` says the list is not whole. */
static struct {
  struct { dev_t dev; ino_t ino; } *at;
  size_t count, room;
  int lost;
  char *policy;
} mdk_confine_starts;

static void mdk_confine_start_ruled(const struct stat *st) {
  if (mdk_confine_starts.count == mdk_confine_starts.room) {
    size_t room = mdk_confine_starts.room ? 2 * mdk_confine_starts.room : 16;
    void *wider = realloc(mdk_confine_starts.at, room * sizeof *mdk_confine_starts.at);
    if (!wider) { mdk_confine_starts.lost = 1; return; }
    mdk_confine_starts.at = wider;
    mdk_confine_starts.room = room;
  }
  mdk_confine_starts.at[mdk_confine_starts.count].dev = st->st_dev;
  mdk_confine_starts.at[mdk_confine_starts.count++].ino = st->st_ino;
}

static const char *mdk_confine_failed(const char *what) {
  snprintf(mdk_confine_failure, sizeof mdk_confine_failure, "%s: %s", what, strerror(errno));
  return mdk_confine_failure;
}

static int mdk_confine_rule_held(int fd, uint64_t rights);

/* With MEDAKA_CONFINE_RULES=1 in the environment, one line on standard error
 * for each rule the profile asks the kernel for by a path: what it lets
 * through and the path it is on.  The rule on a held run's temporary
 * directory is asked for by its descriptor and is not said.  The words are
 * the rights asked for, before the kernel drops the ones its version does not
 * know, so a test reads the same line on every kernel.  A rule on a file
 * holds only what a file can be given.  The lines are said as the rules are
 * made, which is before the kernel takes the profile. */
static void mdk_confine_say(const char *path, int fd, uint64_t rights) {
  static int asked = -1;
  static const struct { uint64_t bits; const char *word; } words[] = {
      {MDK_LL_READ_FILE, "read"},
      {MDK_LL_READ_DIR, "list"},
      {MDK_LL_WRITE_FILE, "write"},
      {MDK_LL_REMOVE_FILE | MDK_LL_REMOVE_DIR, "remove"},
      {MDK_LL_MAKE_REG | MDK_LL_MAKE_DIR | MDK_LL_MAKE_SYM | MDK_LL_MAKE_FIFO | MDK_LL_MAKE_SOCK |
           MDK_LL_MAKE_CHAR | MDK_LL_MAKE_BLOCK,
       "make"},
      {MDK_LL_EXECUTE, "start"},
  };
  if (asked < 0) {
    const char *set = getenv("MEDAKA_CONFINE_RULES");
    asked = set && !strcmp(set, "1");
  }
  if (!asked) return;
  struct stat st;
  if (fstat(fd, &st) == 0 && !S_ISDIR(st.st_mode)) rights &= MDK_LL_ON_A_FILE;
  fputs("medaka: rule:", stderr);
  for (size_t i = 0; i < sizeof words / sizeof words[0]; i++)
    if (rights & words[i].bits) fprintf(stderr, " %s", words[i].word);
  fprintf(stderr, " at %s\n", path);
}

/* A rule giving `rights` at `path`: the file there, or everything under the
 * directory there.  0 when the kernel refused the rule; a path that leads
 * nowhere gets no rule. */
static int mdk_confine_rule(const char *path, uint64_t rights) {
  int fd = open(path, O_PATH | O_CLOEXEC);
  if (fd < 0) return 1;
  mdk_confine_say(path, fd, rights);
  int added = mdk_confine_rule_held(fd, rights);
  int failure = errno;
  close(fd);
  errno = failure;
  return added;
}

/* The same rule for the file or directory open as `fd`. */
static int mdk_confine_rule_held(int fd, uint64_t rights) {
  struct stat st;
  int seen = fstat(fd, &st) == 0;
  if (seen && !S_ISDIR(st.st_mode)) rights &= MDK_LL_ON_A_FILE;
  rights &= mdk_confine_handled;
  if (seen && (rights & MDK_LL_EXECUTE)) mdk_confine_start_ruled(&st);
  else if (rights & MDK_LL_EXECUTE) mdk_confine_starts.lost = 1;
  struct mdk_ll_path_beneath rule = {.allowed_access = rights, .parent_fd = fd};
  if (!rights || syscall(MDK_LL_SYS_ADD_RULE, mdk_confine_ruleset, 1, &rule, 0) == 0) return 1;
  /* What the path led to is no file of a file system: a pipe or a socket, as
   * `/dev/stdin` is for a program started with one.  The kernel takes no rule
   * for it and judges no open of it. */
  return errno == EBADFD;
}

/* `path` without its last component: the directory that holds the entry. */
static void mdk_confine_holder(char *path) {
  char *slash = strrchr(path, '/');
  if (!slash) return;
  if (slash == path) path[1] = '\0';
  else *slash = '\0';
}

/* A write rule on the entries of `/` whose names begin with `stem`, all of
 * them when it is empty: every such entry that is there and is not the
 * kernel's own view of processes and devices, where a write changes a running
 * process or the system and not a file.  No rule is on `/` itself, so no
 * grant makes a new entry in it.
 *
 * An entry that is a symbolic link gets no rule.  What it leads to is under
 * another entry of `/`, which has its own rule or, as `/proc` and a name the
 * stem does not admit, is to have none.
 *
 * A program started inside another hold that does not let it list `/` cannot
 * name those entries.  Its rule is then `/` itself, which leaves what it may
 * write to the hold around it: this profile narrows that one and cannot widen
 * it. */
static int mdk_confine_write_root(const char *stem, uint64_t rights) {
  DIR *root = opendir("/");
  if (!root) return errno == EACCES && mdk_confine_rule("/", rights);
  struct dirent *entry;
  size_t stemmed = strlen(stem);
  int added = 1;
  while (added && (entry = readdir(root))) {
    const char *name = entry->d_name;
    if (!strcmp(name, ".") || !strcmp(name, "..") || !strcmp(name, "proc") || !strcmp(name, "sys"))
      continue;
    if (strncmp(name, stem, stemmed)) continue;
    char path[NAME_MAX + 2];
    struct stat st;
    snprintf(path, sizeof path, "/%s", name);
    if (lstat(path, &st) != 0 || S_ISLNK(st.st_mode)) continue;
    added = mdk_confine_rule(path, rights);
  }
  int failure = errno;
  closedir(root);
  errno = failure;
  return added;
}

/* Whether `path`, a canonical one, is `dir` or lies under it. */
static int mdk_confine_under(const char *path, const char *dir) {
  size_t n = strlen(dir);
  return !strncmp(path, dir, n) && (path[n] == '\0' || path[n] == '/');
}

/* The rule for the directory `path`, a canonical one.  `write` says the
 * rights are FileWrite's, which never reach `/proc` or `/sys`, by `/` or by
 * an element that names a place in them. */
static int mdk_confine_directory(const char *path, uint64_t rights, int write) {
  if (write && !strcmp(path, "/")) return mdk_confine_write_root("", rights);
  if (write && (mdk_confine_under(path, "/proc") || mdk_confine_under(path, "/sys"))) return 1;
  return mdk_confine_rule(path, rights);
}

/* Whether a pattern with no stem names a file: its own directory is there and
 * is no directory, and the pattern admits it as an entry.  That is the
 * question the program's own check asks of a path that is the pattern's
 * directory (`mdk_pattern_place_from`), asked the same way: the directory as
 * it is written, read as the checker reads a path, is its canonical path or
 * names that entry (`mdk_text_names`).  Such a pattern is that one name, which
 * it admits removing or replacing.
 *
 * A directory written as a link to a file is not such a name, however the
 * link is spelled (`link`, `link/`, `link/.`): the pattern admits no request
 * through the link, so it stands for the file the link leads to and for
 * nothing beside that file. */
static int mdk_form_names_file(const struct mdk_element_form *form) {
  char cwd[PATH_MAX], written[PATH_MAX], holder[PATH_MAX];
  struct stat st;
  if (form->kind != 1 || !form->has_named || form->text[0] == '\0') return 0;
  if (lstat(form->named, &st) != 0 || S_ISDIR(st.st_mode)) return 0;
  const char *from = getcwd(cwd, sizeof cwd) ? cwd : 0;
  if (!(from || form->text[0] == '/') || !mdk_path_text(from ? from : "", form->text, written))
    return 0;
  if (!strcmp(written, form->named)) return 1;
  memcpy(holder, form->named, strlen(form->named) + 1);
  mdk_confine_holder(holder);
  return stat(holder, &st) == 0 && mdk_text_names(written, strrchr(form->named, '/') + 1, &st);
}

/* Whether some FileWrite element of the profile admits writing the entry
 * `canon`, a canonical path: a file or directory the element admits, or the
 * directory of a pattern that has no stem, which such a pattern admits as an
 * entry: with `made`, where nothing is there and the pattern admits making
 * it, and where it names a file (`mdk_form_names_file`), which the pattern admits
 * removing or replacing as an element that names the file exactly does.  A
 * FileWrite that is whole, the element that is every path, and a pattern on
 * `/` name no place: they answer no, or every element read under them would
 * stand for its directory. */
static int mdk_confine_writes(const char *canon, int made) {
  for (const char *line = mdk_confine_profile; line && *line;) {
    const char *end = strchr(line, '\n');
    size_t len = end ? (size_t)(end - line) : strlen(line);
    struct mdk_element_form form;
    if (line[0] == 'w' && len > 1) {
      mdk_element_resolve(line + 1, (long long)len - 1, 0, &form);
      int placed = form.has_followed && form.kind != 0;
      if (placed && form.kind == 1) {
        char held[PATH_MAX];
        memcpy(held, form.followed, strlen(form.followed) + 1);
        mdk_confine_holder(held);
        placed = strcmp(held, "/") != 0;
        if (placed && form.has_named && !strcmp(held, canon)) {
          if (made || mdk_form_names_file(&form)) return 1;
        }
      }
      if (placed && mdk_form_admits(form.kind, form.followed, 0, canon, 0)) return 1;
    }
    line = end ? end + 1 : 0;
  }
  return 0;
}

/* The directory a read or start rule is put on for what the run may write in
 * `dir`: the nearest directory, `dir` or one above it, that the run may not
 * itself put another in the place of.  A directory that is there and that the run may
 * remove and make again is no more lasting than one that is not there yet.
 * 0 when that directory is not there, and when it is `/`, which is every
 * file. */
static int mdk_confine_standing(char *dir) {
  struct stat st;
  for (;;) {
    int there = stat(dir, &st) == 0;
    if (!strcmp(dir, "/")) return 0;
    if (!mdk_confine_writes(dir, !there)) return there;
    mdk_confine_holder(dir);
  }
}

/* Whether the entry `path`, a canonical one, is held as what is there and no
 * more, so that the run cannot put another in its place.  A device is not
 * made or replaced by a file call, so its directory is no part of writing
 * it.  The directory of an entry of `/` is every file, and that of an entry
 * of `/dev` every device of the machine, which no element stands for. */
static int mdk_confine_alone(const char *path) {
  char dir[PATH_MAX];
  struct stat st;
  memcpy(dir, path, strlen(path) + 1);
  mdk_confine_holder(dir);
  if (!strcmp(dir, "/") || !strcmp(dir, "/dev")) return 1;
  return lstat(path, &st) == 0 && (S_ISCHR(st.st_mode) || S_ISBLK(st.st_mode));
}

/* The write rule for the entry `path`, a canonical path of what is no
 * directory: the directory that holds it, since making, removing or replacing
 * a name is a write to its directory.  An entry held alone
 * (`mdk_confine_alone`) is the file or device that is there, and a symbolic
 * link or a name with nothing behind it gets no rule. */
static int mdk_confine_entry(const char *path, uint64_t rights) {
  char dir[PATH_MAX];
  struct stat st;
  memcpy(dir, path, strlen(path) + 1);
  mdk_confine_holder(dir);
  if (!mdk_confine_alone(path)) return mdk_confine_directory(dir, rights, 1);
  if (lstat(path, &st) != 0 || S_ISLNK(st.st_mode)) return 1;
  return mdk_confine_directory(path, rights, 1);
}

/* Says that the read or start pattern `elem` gets no rule, when its directory
 * `dir` is not there: a rule names a file or a directory that exists when the
 * profile is made, and a rule on the one above would let a started program
 * read all of that one.  The program's own check still admits the pattern, so
 * without this line the kernel's refusal of what is made there after the
 * start names no cause.  A pattern's own directory is an entry it admits and
 * may be a file, so the line does not say which is missing. */
static void mdk_confine_absent(const char *elem, const char *dir, char label) {
  struct stat st;
  if (stat(dir, &st) == 0 || errno != ENOENT) return;
  fprintf(stderr,
          "medaka: warning: `%s \"%s\"`: there is nothing at %s, so the kernel has no rule "
          "for it and will refuse %s if it is made after the start; make it before the "
          "program starts\n",
          label == 'x' ? "Exec" : "FileRead", elem, dir,
          label == 'x' ? "to start a program in it" : "a read of it or in it");
}

/* The rule for one file element of the label `label` ('r', 'w' or 'x'),
 * whose rights are `rights`.
 *
 * The kernel's rule names a file or a directory that is there when the
 * profile is made, and not a name.  So an element the run may also write, by
 * a FileWrite element, is held by a directory the run cannot put another in
 * the place of (`mdk_confine_standing`): the run may make the file later or
 * put another in its place, and reads back or starts what it wrote.  An Exec
 * element that is a name is the program PATH finds when the profile is made
 * (`mdk_confine_program`), whatever the run may write. */
static int mdk_confine_element(const char *elem, uint64_t rights, char label) {
  struct mdk_element_form form;
  struct stat st;
  int write = label == 'w';
  mdk_element_resolve(elem, (long long)strlen(elem), write, &form);
  if (form.kind == 0) return mdk_confine_directory("/", rights, write);
  /* An exact write element that names a symbolic link admits removing the
   * link and putting another in its place, wherever the link leads and
   * whether or not it leads anywhere.  Of the element's rights, removing a
   * file and making a link are given on the directory that holds the link,
   * and no other. */
  if (write && form.kind == 2 && form.has_named &&
      !(form.has_followed && !strcmp(form.named, form.followed)) &&
      lstat(form.named, &st) == 0 && S_ISLNK(st.st_mode) &&
      !mdk_confine_entry(form.named, rights & (MDK_LL_REMOVE_FILE | MDK_LL_MAKE_SYM)))
    return 0;
  /* A read element that leads to nothing through a link with no target is read
   * at the place it points at, which is ruled as the same element written
   * with no link is where nothing is there yet. */
  if (label == 'r' && form.kind == 1 && !form.has_followed && form.has_pointed) {
    strcpy(form.followed, form.pointed);
    /* No path is so long, so there is nothing to rule. */
    if (!mdk_path_append(form.followed, form.stem)) return 1;
    form.has_followed = 1;
  }
  const char *at = form.has_followed ? form.followed
                   : label == 'r' && form.has_pointed ? form.pointed : 0;
  if (!at) return 1;
  if (form.kind == 1) {
    char stem[PATH_MAX];
    const char *last = strrchr(form.followed, '/');
    memcpy(stem, last ? last + 1 : "", last ? strlen(last + 1) + 1 : 1);
    mdk_confine_holder(form.followed);
    char dir[PATH_MAX];
    memcpy(dir, form.followed, strlen(form.followed) + 1);
    if (write) {
      /* A pattern on `/` is the entries of `/` it admits that are there. */
      if (!strcmp(dir, "/")) return mdk_confine_write_root(stem, rights);
      /* The pattern admits making its own directory, which is a write to the
       * directory that will hold it.  No grant makes an entry of `/`, and
       * none stands for every device. */
      if (lstat(dir, &st) != 0) {
        mdk_confine_holder(dir);
        if (!strcmp(dir, "/") || !strcmp(dir, "/dev")) return 1;
      } else if (mdk_form_names_file(&form)) {
        /* A pattern with no stem admits its own directory as an entry.  Where
         * that is a file and no directory, the pattern is that one name, and
         * writing it is what writing an element that names it exactly is:
         * making, removing or replacing the name. */
        return mdk_confine_entry(dir, rights);
      }
    } else if (!mdk_confine_standing(dir)) {
      memcpy(dir, form.followed, strlen(form.followed) + 1);
      mdk_confine_absent(elem, dir, label);
    }
    return mdk_confine_directory(dir, rights, write);
  }
  int there = stat(at, &st) == 0;
  int directory = there && S_ISDIR(st.st_mode);
  if (write) {
    /* A directory named exactly is the one name: its holder would take the
     * right to write for everything beside it. */
    if (directory) return 1;
    return mdk_confine_entry(at, rights);
  }
  if (!directory && !mdk_confine_alone(at) && mdk_confine_writes(at, 0)) {
    char dir[PATH_MAX];
    memcpy(dir, at, strlen(at) + 1);
    mdk_confine_holder(dir);
    if (mdk_confine_standing(dir)) return mdk_confine_rule(dir, rights);
  }
  if (!there) return 1;
  if (directory) rights &= MDK_LL_READ_DIR;
  return mdk_confine_rule(at, rights);
}

/* The rule for one Exec element: a path is a file element; a name is the
 * program PATH gives for it now; a name pattern is every directory of PATH. */
static int mdk_confine_program(const char *elem) {
  uint64_t rights = MDK_LL_READ | MDK_LL_EXECUTE;
  size_t n = strlen(elem);
  int pattern = n > 0 && elem[n - 1] == '*';
  if (strchr(elem, '/') || (pattern && n == 1)) return mdk_confine_element(elem, rights, 'x');
  char file[PATH_MAX];
  if (!pattern) return !mdk_find_program(elem, file) || mdk_confine_rule(file, rights);
  char standard[256];
  int fits;
  const char *at = mdk_search_path(standard, sizeof standard);
  while (mdk_search_next(&at, file, &fits))
    if (fits && !mdk_confine_rule(file, rights)) return 0;
  return 1;
}

/* What every run may reach beside its grants. */
static int mdk_confine_baseline(int exec) {
  static const char *const programs[] = {"/usr", "/bin", "/sbin", "/lib", "/lib32",
                                         "/lib64", "/libx32", 0};
  static const char *const facts[] = {"/etc", "/proc", "/sys", 0};
  static const char *const devices[] = {"/dev/null", "/dev/zero", "/dev/full", "/dev/random",
                                        "/dev/urandom", "/dev/tty", 0};
  for (int i = 0; programs[i]; i++)
    if (!mdk_confine_rule(programs[i], MDK_LL_READ | (exec ? MDK_LL_EXECUTE : 0))) return 0;
  for (int i = 0; facts[i]; i++)
    if (!mdk_confine_rule(facts[i], MDK_LL_READ)) return 0;
  for (int i = 0; devices[i]; i++)
    if (!mdk_confine_rule(devices[i], MDK_LL_READ_FILE | MDK_LL_WRITE_FILE | MDK_LL_IOCTL_DEV))
      return 0;
  /* Name lookup reads this file, which on many systems is a link out of
   * `/etc` to a directory a resolver service keeps. */
  char resolver[PATH_MAX];
  if (realpath("/etc/resolv.conf", resolver) && strncmp(resolver, "/etc/", 5)) {
    mdk_confine_holder(resolver);
    if (strcmp(resolver, "/") && !mdk_confine_rule(resolver, MDK_LL_READ)) return 0;
  }
  return 1;
}

/* The system call filter, for every thread of the process and every process
 * it starts.  It refuses what Landlock does not judge:
 *   a call that reads or writes another process's memory or takes its
 *   descriptors.  The threads the runtime made before the profile (the
 *   collector's, the one that waits for the program) are in no Landlock domain
 *   and share this process's memory, and Landlock lets a started program reach
 *   the thread that started it;
 *   a call that reads or sets another process's resource limits, which the
 *   kernel allows any process of the same user, and which can stop a process
 *   outside the run;
 *   a call that sets the priority of every process of a group or of the
 *   user at once, which an ordinary user cannot take back.  The priority of
 *   one process or thread by its number is left: a thread library sets its
 *   own threads' that way, and the filter cannot tell whose a number is;
 *   the two terminal calls that put input in front of whoever reads the
 *   terminal next;
 *   io_uring, which makes its calls where the filter does not see them;
 *   System V shared memory, semaphores and message queues, POSIX message
 *   queues and the kernel's key rings, which are shared with every process
 *   of the same user and which no label names;
 *   without `reads` (FileRead granted whole), an inotify or fanotify watch,
 *   made or added to one the run was handed, which reports the names used in
 *   a directory the run cannot list.  Exec granted whole lets a started
 *   program read every file and list no directory, so it is not `reads`;
 *   without `net`, every socket but a Unix one.
 * What a kernel can be built without is answered as such a kernel answers
 * (ENOSYS), which is the answer programs fall back from; a call on another
 * process is EPERM and a socket EACCES.  A system call made through another
 * calling convention of the machine is refused whole, since the filter reads
 * one. */
static int mdk_confine_filter(int net, int reads) {
#if defined(__x86_64__)
#define MDK_SECCOMP_ARCH AUDIT_ARCH_X86_64
#elif defined(__aarch64__)
#define MDK_SECCOMP_ARCH AUDIT_ARCH_AARCH64
#else
  (void)net;
  (void)reads;
  errno = ENOTSUP;
  return 0;
#endif
#ifdef MDK_SECCOMP_ARCH
#define MDK_SECCOMP_REFUSE(code) BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | (code))
#define MDK_SECCOMP_ALLOW BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW)
#define MDK_SECCOMP_IS(value, yes, no) BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (value), (yes), (no))
  struct sock_filter filter[] = {
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch)),
    MDK_SECCOMP_IS(MDK_SECCOMP_ARCH, 1, 0),
    MDK_SECCOMP_REFUSE(ENOSYS),
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
    /* x32 numbers on x86-64 carry this bit; no other machine's reach it. */
    BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, 0x40000000, 0, 1),
    MDK_SECCOMP_REFUSE(ENOSYS),
    /* The watch rule, from `watch_rule`: `watch_tests` tests, then the refusal.
     * With `reads` the first is made a jump past them all. */
#ifdef __NR_inotify_init
    MDK_SECCOMP_IS(__NR_inotify_init, 4, 0),
#endif
    MDK_SECCOMP_IS(__NR_inotify_init1, 3, 0),
    MDK_SECCOMP_IS(__NR_inotify_add_watch, 2, 0),
    MDK_SECCOMP_IS(__NR_fanotify_init, 1, 0),
    MDK_SECCOMP_IS(__NR_fanotify_mark, 0, 1),
    MDK_SECCOMP_REFUSE(ENOSYS),
    MDK_SECCOMP_IS(__NR_io_uring_setup, 0, 1),
    MDK_SECCOMP_REFUSE(ENOSYS),
    MDK_SECCOMP_IS(__NR_shmget, 20, 0),
    MDK_SECCOMP_IS(__NR_shmat, 19, 0),
    MDK_SECCOMP_IS(__NR_shmctl, 18, 0),
    MDK_SECCOMP_IS(__NR_shmdt, 17, 0),
    MDK_SECCOMP_IS(__NR_msgget, 16, 0),
    MDK_SECCOMP_IS(__NR_msgsnd, 15, 0),
    MDK_SECCOMP_IS(__NR_msgrcv, 14, 0),
    MDK_SECCOMP_IS(__NR_msgctl, 13, 0),
    MDK_SECCOMP_IS(__NR_semget, 12, 0),
    MDK_SECCOMP_IS(__NR_semop, 11, 0),
    MDK_SECCOMP_IS(__NR_semctl, 10, 0),
    MDK_SECCOMP_IS(__NR_semtimedop, 9, 0),
    MDK_SECCOMP_IS(__NR_mq_open, 8, 0),
    MDK_SECCOMP_IS(__NR_mq_unlink, 7, 0),
    MDK_SECCOMP_IS(__NR_mq_timedsend, 6, 0),
    MDK_SECCOMP_IS(__NR_mq_timedreceive, 5, 0),
    MDK_SECCOMP_IS(__NR_mq_notify, 4, 0),
    MDK_SECCOMP_IS(__NR_mq_getsetattr, 3, 0),
    MDK_SECCOMP_IS(__NR_add_key, 2, 0),
    MDK_SECCOMP_IS(__NR_request_key, 1, 0),
    MDK_SECCOMP_IS(__NR_keyctl, 0, 1),
    MDK_SECCOMP_REFUSE(ENOSYS),
    MDK_SECCOMP_IS(__NR_ptrace, 3, 0),
    MDK_SECCOMP_IS(__NR_process_vm_readv, 2, 0),
    MDK_SECCOMP_IS(__NR_process_vm_writev, 1, 0),
    MDK_SECCOMP_IS(__NR_pidfd_getfd, 0, 1),
    MDK_SECCOMP_REFUSE(EPERM),
    /* Limits are a process's own: 0 names the caller. */
    MDK_SECCOMP_IS(__NR_prlimit64, 0, 4),
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[0])),
    MDK_SECCOMP_IS(0, 0, 1),
    MDK_SECCOMP_ALLOW,
    MDK_SECCOMP_REFUSE(EPERM),
    /* A priority is set for one process or thread, which is 0 (PRIO_PROCESS),
     * not for a group or a user. */
    MDK_SECCOMP_IS(__NR_setpriority, 0, 4),
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[0])),
    MDK_SECCOMP_IS(0, 0, 1),
    MDK_SECCOMP_ALLOW,
    MDK_SECCOMP_REFUSE(EPERM),
    /* The same for the priority of its reads and writes, where 1 is one
     * process (IOPRIO_WHO_PROCESS). */
    MDK_SECCOMP_IS(__NR_ioprio_set, 0, 4),
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[0])),
    MDK_SECCOMP_IS(1, 0, 1),
    MDK_SECCOMP_ALLOW,
    MDK_SECCOMP_REFUSE(EPERM),
    MDK_SECCOMP_IS(__NR_ioctl, 0, 5),
    /* The kernel reads the request as 32 bits, which are the low word. */
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[1])),
    MDK_SECCOMP_IS(TIOCSTI, 1, 0),
    MDK_SECCOMP_IS(TIOCLINUX, 0, 1),
    MDK_SECCOMP_REFUSE(EPERM),
    MDK_SECCOMP_ALLOW,
    /* The rest is the socket rule; with `net` the filter ends before it. */
    MDK_SECCOMP_IS(__NR_socket, 0, 3),
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[0])),
    MDK_SECCOMP_IS(AF_UNIX, 1, 0),
    MDK_SECCOMP_REFUSE(EACCES),
    MDK_SECCOMP_ALLOW,
  };
  enum {
    whole = sizeof filter / sizeof filter[0],
    socket_rule = whole - 5,
    watch_rule = 6,
#ifdef __NR_inotify_init
    watch_tests = 5,
#else
    watch_tests = 4,
#endif
  };
  struct sock_filter allow = MDK_SECCOMP_ALLOW;
  struct sock_filter past_watches = BPF_STMT(BPF_JMP | BPF_JA, watch_tests);
  if (net) filter[socket_rule] = allow;
  if (reads) filter[watch_rule] = past_watches;
  struct sock_fprog prog = {net ? socket_rule + 1 : whole, filter};
  long set = syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_TSYNC, &prog);
  /* A positive answer names a thread that could not take the filter. */
  if (set > 0) errno = EBUSY;
  return set == 0;
#endif
}

/* ── The run's temporary directory ────────────────────────────────────────────
 *
 * A profile grants no place for temporary files unless the policy names one,
 * and a compiler, `mktemp` or a large `sort` needs one.  So a run a profile
 * holds gets a directory of its own, made new under `TMPDIR` (or `/tmp`) with
 * mode 0700, which the profile lets it read and write and `TMPDIR` names from
 * the program's first step.  The rule carries no right to execute; a grant of
 * the policy that covers the directory still does.
 *
 * Once held, the run cannot remove the directory: that takes the right to
 * write the directory above it.  A process forked before the profile, the
 * keeper, waits for the run to end and removes it then.  The keeper is held by
 * nothing and the tree it removes was written by programs the profile held,
 * so it works by descriptor and never through a link, and shares no memory
 * with the run.  It is made by medakaConfineTemp, which the driver calls
 * before it loads the program: a process forked later would keep a copy of
 * every page the compiler filled for as long as the run lasts.
 *
 * The directory stays open here from the moment it is made until the profile
 * has its rule, and the rule is given that descriptor: between the two the
 * program is loaded, and whoever can write the directory above could put a
 * link under the name. */
static char mdk_confine_temp[PATH_MAX]; /* "" until the directory is made */
static int mdk_confine_temp_held = -1;  /* the directory, until its rule is in */

static void mdk_cmd_sigchld_default(struct sigaction *old);
static void mdk_cmd_sigchld_restore(const struct sigaction *old);

struct mdk_confine_dirent {
  uint64_t ino;
  int64_t off;
  unsigned short reclen;
  unsigned char type;
  char name[];
};

enum { MDK_CONFINE_TEMP_DEPTH = 128, MDK_CONFINE_TEMP_SECONDS = 30 };

/* How many directories were moved to the top of the tree, and how many names
 * were tried for them. */
static long mdk_confine_temp_raised, mdk_confine_temp_named;

/* Moves the directory `name` of `dir`, which lies too deep to enter from
 * here, to the top of the tree, where a later pass starts on it afresh. */
static void mdk_confine_temp_raise(int dir, const char *name, int top) {
  char fresh[40] = ".medaka-raised-";
  size_t at = strlen(fresh);
  for (long n = ++mdk_confine_temp_named; n > 0 && at + 1 < sizeof fresh; n /= 10)
    fresh[at++] = (char)('0' + n % 10);
  fresh[at] = '\0';
  if (renameat(dir, name, top, fresh) == 0) mdk_confine_temp_raised++;
}

/* Removes what the directory open as `dir` holds, `depth` levels under the
 * one open as `top`.  A program the run left behind can go on writing there,
 * so the work ends at `until`. */
static void mdk_confine_temp_empty(int dir, int depth, int top, time_t until) {
  _Alignas(8) char entries[2048];
  for (;;) {
    int removed = 0;
    long raised = mdk_confine_temp_raised;
    /* A directory left without the right to write it. */
    fchmod(dir, 0700);
    if (lseek(dir, 0, SEEK_SET) < 0) return;
    long n;
    while ((n = syscall(SYS_getdents64, dir, entries, sizeof entries)) > 0) {
      for (long at = 0; at < n;) {
        struct mdk_confine_dirent *entry = (struct mdk_confine_dirent *)(entries + at);
        const char *name = entry->name;
        at += entry->reclen;
        if (!strcmp(name, ".") || !strcmp(name, "..")) continue;
        struct timespec now;
        if (clock_gettime(CLOCK_MONOTONIC, &now) || now.tv_sec >= until) return;
        if (unlinkat(dir, name, 0) == 0) {
          removed = 1;
          continue;
        }
        if (errno != EISDIR && errno != EPERM) continue;
        if (depth >= MDK_CONFINE_TEMP_DEPTH) {
          mdk_confine_temp_raise(dir, name, top);
          continue;
        }
        /* One left without the right to list it. */
        fchmodat(dir, name, 0700, AT_SYMLINK_NOFOLLOW);
        int inner = openat(dir, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (inner >= 0) {
          mdk_confine_temp_empty(inner, depth + 1, top, until);
          close(inner);
        }
        if (unlinkat(dir, name, AT_REMOVEDIR) == 0) removed = 1;
      }
    }
    if (!removed && raised == mdk_confine_temp_raised) return;
  }
}

/* The keeper: waits for the process `run` names to end, then removes the
 * directory open as `dir`, which is `name` in the directory open as `base`. */
static noreturn void mdk_confine_temp_keep(int run, int dir, int base, const char *name) {
  /* Out of the run's session, so a signal for the run's group is not one for
   * the keeper; and none of the handlers or blocked signals the run had. */
  setsid();
  for (int sig = 1; sig < NSIG; sig++) signal(sig, SIG_DFL);
  sigset_t none;
  sigemptyset(&none);
  sigprocmask(SIG_SETMASK, &none, NULL);
  /* Under its own name, in the process list and in its command line: whoever
   * stops the run by the command it was started with means the run. */
  static const char called[] = "medaka-run-temp";
  prctl(PR_SET_NAME, called, 0, 0, 0);
  if (mdk_argc > 0) {
    char *line = mdk_argv[0], *end = mdk_argv[mdk_argc - 1];
    end += strlen(end);
    if (end > line) {
      /* The byte that ends the last argument stays a NUL. */
      size_t room = (size_t)(end - line), n = sizeof called - 1;
      memset(line, 0, room);
      memcpy(line, called, n < room ? n : room);
    }
  }
  /* The run's other descriptors are let go, or a reader of its output would
   * wait for the keeper. */
  int kept[3] = {run, dir, base};
  for (int i = 0; i < 3; i++)
    for (int j = i + 1; j < 3; j++)
      if (kept[j] < kept[i]) {
        int low = kept[j];
        kept[j] = kept[i];
        kept[i] = low;
      }
  unsigned from = 0;
  for (int i = 0; i < 3; i++) {
    if ((unsigned)kept[i] > from) syscall(SYS_close_range, from, (unsigned)kept[i] - 1, 0U);
    from = (unsigned)kept[i] + 1;
  }
  syscall(SYS_close_range, from, ~0U, 0U);
  struct pollfd ended = {.fd = run, .events = POLLIN};
  while (poll(&ended, 1, -1) < 0 && errno == EINTR) {}
  struct timespec now;
  if (clock_gettime(CLOCK_MONOTONIC, &now) == 0) {
    mdk_confine_temp_empty(dir, 0, dir, now.tv_sec + MDK_CONFINE_TEMP_SECONDS);
    unlinkat(base, name, AT_REMOVEDIR);
  }
  _exit(0);
}

/* Makes the directory and its keeper; "" when both are there, else what
 * failed. */
static const char *mdk_confine_temp_make(void) {
  if (mdk_confine_temp[0]) return "";
  const char *named = getenv("TMPDIR");
  if (!named || !*named) named = "/tmp";
  char holder[PATH_MAX], temp[PATH_MAX];
  if (!realpath(named, holder)) return mdk_confine_failed(named);
  int fits = snprintf(temp, sizeof temp, "%s/medaka-run-XXXXXX", holder[1] ? holder : "");
  if (fits < 0 || (size_t)fits >= sizeof temp) {
    errno = ENAMETOOLONG;
    return mdk_confine_failed(named);
  }
  if (!mkdtemp(temp)) return mdk_confine_failed(temp);
  const char *name = strrchr(temp, '/') + 1;
  /* The directory is opened as the entry of that name, and has to be the one
   * just made: this user's, and open to no one else. */
  int failure = 0;
  int run = (int)syscall(SYS_pidfd_open, getpid(), 0U);
  int base = open(holder, O_PATH | O_DIRECTORY | O_CLOEXEC);
  int dir = base < 0 ? -1 : openat(base, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
  struct stat made;
  if (run < 0 || dir < 0 || fstat(dir, &made)) failure = errno;
  else if (made.st_uid != geteuid() || (made.st_mode & 07777) != 0700) failure = EPERM;
  int kept = 0;
  if (!failure) {
    /* Under an inherited SIG_IGN the kernel reaps the child itself. */
    struct sigaction chld;
    mdk_cmd_sigchld_default(&chld);
    pid_t first = fork();
    if (first == 0) {
      /* The keeper is a child of this one, which ends at once, so that the
       * run has no child it did not start. */
      pid_t keeper = fork();
      if (keeper == 0) mdk_confine_temp_keep(run, dir, base, name);
      _exit(keeper < 0);
    }
    failure = errno;
    if (first > 0) {
      int status = 0;
      pid_t ended;
      while ((ended = waitpid(first, &status, 0)) < 0 && errno == EINTR) {}
      kept = ended == first && WIFEXITED(status) && WEXITSTATUS(status) == 0;
      if (!kept) failure = ended < 0 ? errno : EAGAIN;
    }
    mdk_cmd_sigchld_restore(&chld);
  }
  if (run >= 0) close(run);
  if (base >= 0) close(base);
  if (!kept) {
    if (dir >= 0) close(dir);
    rmdir(temp);
    errno = failure;
    return mdk_confine_failed(temp);
  }
  mdk_confine_temp_held = dir;
  memcpy(mdk_confine_temp, temp, strlen(temp) + 1);
  return "";
}

/* Whether valgrind is running this program.  This is valgrind's own request
 * for the question (RUNNING_ON_VALGRIND of its valgrind.h, request 0x1001):
 * instructions that do nothing on a real processor, where the answer stays 0,
 * and that valgrind's machine answers in the result register.  Asked this way
 * because the answer is needed before any call valgrind would report. */
static int mdk_on_valgrind(void) {
  volatile unsigned long request[6] = {0x1001, 0, 0, 0, 0, 0};
  volatile unsigned long answer = 0;
#if defined(__x86_64__)
  __asm__ volatile("rolq $3, %%rdi ; rolq $13, %%rdi\n\t"
                   "rolq $61, %%rdi ; rolq $51, %%rdi\n\t"
                   "xchgq %%rbx, %%rbx"
                   : "=d"(answer)
                   : "a"(&request[0]), "0"(0UL)
                   : "cc", "memory");
#elif defined(__aarch64__)
  __asm__ volatile("mov x3, %1\n\t"
                   "mov x4, %2\n\t"
                   "ror x12, x12, #3 ; ror x12, x12, #13\n\t"
                   "ror x12, x12, #51 ; ror x12, x12, #61\n\t"
                   "orr x10, x10, x10\n\t"
                   "mov %0, x3"
                   : "=r"(answer)
                   : "r"(0UL), "r"(&request[0])
                   : "cc", "memory", "x3", "x4");
#endif
  return answer != 0;
}

/* Why this system cannot hold a run, or NULL when it can, with the Landlock
 * version in `version`.  Asked before anything is installed: the system call
 * filter is half of the hold and goes in after the file rules, so a system
 * that takes the rules and not the filter is one that cannot hold the run. */
static const char *mdk_confine_unable(int *version) {
  /* valgrind runs the program on a machine of its own that passes on no call
   * that installs a filter. */
  if (mdk_on_valgrind()) return "filter";
  int abi = (int)syscall(MDK_LL_SYS_CREATE_RULESET, NULL, 0, MDK_LL_CREATE_VERSION);
  if (abi < 1) return "none";
#if !defined(__x86_64__) && !defined(__aarch64__)
  /* The system call filter is written for those two, and Landlock without it
   * leaves a started program the calls the filter refuses. */
  return "processor";
#endif
  /* Before version 3 a file outside every grant can be emptied. */
  if (abi < 3) return "old";
  /* A kernel that installs filters faults on the missing one; one built
   * without them, or a sandbox that hides the call, says so. */
  if (syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_TSYNC, NULL) != 0 &&
      (errno == ENOSYS || errno == EINVAL))
    return "filter";
  *version = abi;
  return NULL;
}

const char *medakaConfineTemp(void) {
  /* A system that cannot hold the run gives it no directory: the profile
   * says why when the driver asks for it. */
  int abi = 0;
  if (mdk_confine_unable(&abi)) return "";
  return mdk_confine_temp_make();
}

/* Landlock holds the thread that asks, and the threads and processes that
 * thread makes afterwards.  The process runtime's launch thread is made at
 * start-up, so it is retired before the profile and made again after it
 * (runtime/medaka_process.c). */
extern void mdk_process_launch_thread_retire(void) __attribute__((weak));
extern int mdk_process_launch_thread_make(void) __attribute__((weak));
static void mdk_pool_retire(void);

/* `temp` is whether the process gets a temporary directory of its own: 0 for
 * none, 1 for one it does not run without, 2 for one when it can be made. */
static const char *mdk_confine_install(const char *profile, int temp) {
  int abi = 0;
  const char *unable = mdk_confine_unable(&abi);
  if (unable) return unable;
  long errata = syscall(MDK_LL_SYS_CREATE_RULESET, NULL, 0, MDK_LL_CREATE_ERRATA);
  mdk_confine_profile = profile;
  struct mdk_ll_ruleset attr = {0};
  size_t attr_size = sizeof attr.handled_access_fs;
  mdk_confine_handled = MDK_LL_ALL;
  if (abi < 5) mdk_confine_handled &= ~MDK_LL_IOCTL_DEV;
  attr.handled_access_fs = mdk_confine_handled;
  int net = 0, links = 0, exec = 0;
  for (const char *line = profile; line && *line; line = strchr(line, '\n'), line += !!line) {
    if (line[0] == 'N') net = 1;
    if (line[0] == 'L') links = 1;
    if (line[0] == 'X' || line[0] == 'x') exec = 1;
  }
  if (abi >= 4) {
    attr_size = sizeof attr.handled_access_fs + sizeof attr.handled_access_net;
    if (!net) attr.handled_access_net = MDK_LL_NET_BIND_TCP | MDK_LL_NET_CONNECT_TCP;
  }
  if (abi >= 6) {
    attr_size = sizeof attr;
    attr.scoped = MDK_LL_SCOPE_ABSTRACT_SOCKET;
    if (errata > 0 && (errata & MDK_LL_ERRATUM_THREAD_SIGNAL)) attr.scoped |= MDK_LL_SCOPE_SIGNAL;
  }
  mdk_confine_ruleset = (int)syscall(MDK_LL_SYS_CREATE_RULESET, &attr, attr_size, 0);
  if (mdk_confine_ruleset < 0) return mdk_confine_failed("landlock_create_ruleset");
  fcntl(mdk_confine_ruleset, F_SETFD, FD_CLOEXEC);
  /* Flushing a directory opens it, which the kernel counts as reading it, so
   * a write rule lets its directories be listed. */
  uint64_t write = MDK_LL_WRITE | MDK_LL_READ_DIR | (links ? MDK_LL_MAKE_SYM : 0);
  int added = mdk_confine_baseline(exec);
  char element[PATH_MAX];
  for (const char *line = profile; added && line && *line;) {
    const char *end = strchr(line, '\n');
    size_t n = end ? (size_t)(end - line) : strlen(line);
    if (n > PATH_MAX) {
      errno = ENAMETOOLONG;
      added = 0;
    } else if (n > 0) {
      memcpy(element, line + 1, n - 1);
      element[n - 1] = '\0';
      switch (line[0]) {
      case 'R': added = mdk_confine_rule("/", MDK_LL_READ); break;
      case 'W': added = mdk_confine_write_root("", write); break;
      case 'X': added = mdk_confine_rule("/", MDK_LL_READ_FILE | MDK_LL_EXECUTE); break;
      case 'r': added = mdk_confine_element(element, MDK_LL_READ, 'r'); break;
      case 'w': added = mdk_confine_element(element, write, 'w'); break;
      case 'x': added = mdk_confine_program(element); break;
      case 'P': mdk_confine_starts.policy = strdup(element); break;
      default: break;
      }
    }
    line = end ? end + 1 : 0;
  }
  if (!added) return mdk_confine_failed("landlock_add_rule");
  char former[PATH_MAX];
  const char *was = temp ? getenv("TMPDIR") : 0;
  int had = was && strlen(was) < sizeof former;
  if (had) memcpy(former, was, strlen(was) + 1);
  if (temp && *mdk_confine_temp_make()) {
    if (temp == 1) return mdk_confine_failure;
    temp = 0;
  }
  if (temp) {
    if (!mdk_confine_rule_held(mdk_confine_temp_held, MDK_LL_READ | write))
      return mdk_confine_failed("landlock_add_rule");
    close(mdk_confine_temp_held);
    mdk_confine_temp_held = -1;
    if (setenv("TMPDIR", mdk_confine_temp, 1)) return mdk_confine_failed("TMPDIR");
  }
  /* The runtime's own log is opened by its path on first use. */
  (void)mdk_performed_on();
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)) return mdk_confine_failed("no_new_privs");
  if (mdk_process_launch_thread_retire) mdk_process_launch_thread_retire();
  mdk_pool_retire();
  int stacked = syscall(MDK_LL_SYS_RESTRICT_SELF, mdk_confine_ruleset, 0) == 0;
  int failure = errno;
  close(mdk_confine_ruleset);
  mdk_confine_ruleset = -1;
  mdk_confine_profile = 0;
  /* The kernel stacks sixteen profiles and this process is inside that many.
   * They stay, and nothing of this one is in place: the filter comes after,
   * and the directory made for it is no longer where temporary files go. */
  int deep = !stacked && failure == E2BIG;
  if (deep && temp) {
    if (had) setenv("TMPDIR", former, 1);
    else unsetenv("TMPDIR");
  }
  if (!stacked && !deep) {
    errno = failure;
    return mdk_confine_failed("landlock_restrict_self");
  }
  if (stacked) {
    if (!mdk_confine_filter(net, mdk_profile_has(profile, 'R')))
      return mdk_confine_failed("seccomp");
    mdk_confined = 1;
  }
  if (mdk_process_launch_thread_make && (errno = mdk_process_launch_thread_make()))
    return mdk_confine_failed("the launch thread");
  return deep ? "deep" : "";
}

/* Whether the system would start the file `path`, canonical, but for the
 * profile, which has no rule on it or on a directory above it. */
static int mdk_confine_start_unruled(const char *path) {
  char at[PATH_MAX];
  struct stat st;
  struct statvfs on;
  if (stat(path, &st) != 0 || !S_ISREG(st.st_mode) || faccessat(AT_FDCWD, path, X_OK, AT_EACCESS) != 0
      || statvfs(path, &on) != 0 || (on.f_flag & ST_NOEXEC)) return 0;
  strcpy(at, path);
  for (;;) {
    if (stat(at, &st) != 0) return 0;
    for (size_t i = 0; i < mdk_confine_starts.count; i++)
      if (mdk_confine_starts.at[i].dev == st.st_dev && mdk_confine_starts.at[i].ino == st.st_ino)
        return 0;
    if (!strcmp(at, "/")) return 1;
    mdk_confine_holder(at);
  }
}

/* Whether a start of `file` that failed with EACCES was refused by this
 * process's profile, and what to say of it, into `why`.  The profile refuses
 * the file itself or the interpreter its first line names; where both are
 * ruled, or the system has a reason of its own, the answer is 0.  It may be asked
 * between fork and exec.
 *
 * A program may start a file it may not read, through a link it may not read.
 * So neither the file the link leads to is named nor the interpreter, whatever
 * the program may read: `called` is the call's own text, or NULL where the
 * message follows it. */
int mdk_start_refused(const char *file, const char *called, char *why, size_t size) {
  char path[PATH_MAX], named[PATH_MAX], head[256];
  struct stat st;
  if (!mdk_confined || mdk_confine_starts.lost || !realpath(file, path)) return 0;
  int interpreter = 0;
  if (!mdk_confine_start_unruled(path)) {
    /* To open a pipe or a device can wait, or act on it. */
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) return 0;
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    ssize_t got = fd < 0 ? -1 : read(fd, head, sizeof head - 1);
    if (fd >= 0) close(fd);
    if (got < 3 || head[0] != '#' || head[1] != '!') return 0;
    head[got] = '\0';
    char *name = head + 2 + strspn(head + 2, " \t");
    name[strcspn(name, " \t\n")] = '\0';
    if (name[0] != '/' || !realpath(name, named) || !mdk_confine_start_unruled(named)) return 0;
    interpreter = 1;
  }
  const char *policy = mdk_confine_starts.policy;
  snprintf(why, size, "the kernel profile of %s%s%s does not let %s%s be started; "
                      "see `medaka docs effects-9-kernel-backstop`",
           policy ? "`" : "", policy ? policy : "this program's own row", policy ? "`" : "",
           !interpreter ? "" : called ? "the interpreter of " : "its interpreter",
           called ? called : interpreter ? "" : "it");
  return 1;
}

const char *medakaConfineRun(const char *profile) {
  if (mdk_confined) return "a profile already holds this run";
  return mdk_confine_install(profile, 1);
}

/* A file no path names, for what the runtime stages for itself where it can
 * make no temporary file: a run or a program started by one may be held by a
 * profile that grants no directory for them. */
static int mdk_scratch_file(const char *name) {
  return (int)syscall(SYS_memfd_create, name, MFD_CLOEXEC);
}
#else
int mdk_start_refused(const char *file, const char *called, char *why, size_t size) {
  (void)file; (void)called; (void)why; (void)size;
  return 0;
}
const char *medakaConfineTemp(void) { return ""; }
const char *medakaConfineRun(const char *profile) {
  (void)profile;
  return "elsewhere";
}
static int mdk_scratch_file(const char *name) {
  (void)name;
  return -1;
}
#endif

/* A file the runtime stages in: a temporary file at `path`, a template that
 * ends `XXXXXX`, else a file no path names, with `path` empty.
 *
 * A profile may let a process make a file in the temporary directory and not
 * read it back.  The kernel judges the open after it has made the name, so
 * the open is refused and the empty file stays.  The name is this call's:
 * one that was there already answers that it exists.  So a refused name is
 * removed, which `mkstemp` cannot do, since not every C library says which
 * name it tried. */
static int mdk_temp_file(char *path, const char *name) {
  static const char letters[] = "abcdefghijklmnopqrstuvwxyz0123456789";
  static unsigned long drawn;
  char *suffix = path + strlen(path) - 6;
  for (int tries = 0; tries < 64; tries++) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    unsigned long seed = (unsigned long)now.tv_nsec ^ ((unsigned long)now.tv_sec << 20) ^
                         ((unsigned long)getpid() << 8) ^ (drawn += 0x9e3779b97f4a7c15UL);
    for (int i = 0; i < 6; i++) {
      seed = seed * 6364136223846793005UL + 1442695040888963407UL;
      suffix[i] = letters[(seed >> 33) % (sizeof letters - 1)];
    }
    int fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd >= 0) return fd;
    if (errno == EEXIST) continue;
    int refused = errno;
    if (refused == EACCES) unlink(path);
    errno = refused;
    break;
  }
  path[0] = '\0';
  return mdk_scratch_file(name);
}

int mdk_file_bound_push(struct mdk_file_bound *storage, int kind, long long grant) {
  if (mdk_file_bound_active(kind, grant)) return 0;
  *storage = (struct mdk_file_bound){kind, grant, mdk_file_bounds,
                                     mdk_bound_forms(kind, grant)};
  mdk_gc_wb_private(storage);
  mdk_file_bounds = storage;
  return 1;
}

/* Whether a bound, as fixed, admits the canonical path `canon`. */
static int mdk_file_bound_admits(const struct mdk_file_bound *b, const char *canon,
                                 int entry) {
  for (const struct mdk_fixed_element *f = b->fixed; f->kind >= 0; f++) {
    if (mdk_form_admits(f->kind, f->followed, f->named, canon, entry)) return 1;
    /* A read is admitted at the place an element that led to nothing through a
     * link pointed at when it was fixed. */
    if (b->kind != MDK_BOUND_READ || !f->pointed) continue;
    if (f->kind == 2) {
      if (!entry && strcmp(canon, f->pointed) == 0) return 1;
    } else if (f->kind == 1) {
      const char *rest = mdk_text_beneath(canon, f->pointed);
      if (rest && strncmp(rest, f->stem, strlen(f->stem)) == 0) return 1;
    }
  }
  return 0;
}

void mdk_file_bound_restore(struct mdk_file_bound *checkpoint) {
  mdk_file_bounds = checkpoint;
}

void mdk_recover_enter(struct mdk_recover_scope *scope) {
  scope->previous = mdk_active_recover;
  scope->site_files = active_site_files;
  scope->call_scope = active_call_scope;
  scope->abort_scope = mdk_active_abort_scope;
  scope->arguments = mdk_active_args;
  scope->file_bounds = mdk_file_bounds;
  scope->unwind = NULL;
  scope->unwind_to = NULL;
  scope->size = 0;
  mdk_active_recover = scope;
}

void mdk_recover_leave(struct mdk_recover_scope *scope) {
  active_site_files = scope->site_files;
  active_call_scope = scope->call_scope;
  mdk_active_abort_scope = scope->abort_scope;
  mdk_active_args = scope->arguments;
  mdk_file_bounds = scope->file_bounds;
  mdk_recover_taking = 0;
  mdk_active_recover = scope->previous;
}

long long mdk_with_file_bound(long long kind, long long grant, long long thunk) {
  struct mdk_file_bound frame;
  if (!mdk_file_bound_push(&frame, (int)kind, grant))
    return __mdk_apply(thunk, 1, &mdk_file_bound_unit);
  long long result = __mdk_apply(thunk, 1, &mdk_file_bound_unit);
  mdk_file_bound_restore(frame.parent);
  return result;
}

/* Whether a call is held to anything of the `kind`: its grant names
 * elements, or a bound of the kind is in force. */
static int mdk_file_bounded(long long grant, int kind) {
  if (grant != mdk_nil()) return 1;
  for (struct mdk_file_bound *b = mdk_file_bounds; b; b = b->parent)
    if (b->kind == kind) return 1;
  return 0;
}

/* The check by canonical form, for a path the walk below does not judge: 0
 * when the call's grant and every bound in force admit the path's canonical
 * form, else the refusal.
 *
 * The refusal is the outermost one and has one text, whether or not the path
 * has a canonical form: that, and which of the inner authorities refuse, say
 * what stands at a place no outer authority may admit. */
static long long mdk_confine_form(long long path, long long grant, const char *canon,
                                  int entry, int write);
static long long mdk_confine_canonical(long long path, long long grant, int entry, int write) {
  if (!mdk_file_bounded(grant, write)) return 0;
  char canon[PATH_MAX];
  int formed = mdk_canon_path((const char *)path + 24, entry, canon);
  return mdk_confine_form(path, grant, formed ? canon : 0, entry, write);
}

/* mdk_confine_canonical for a path whose canonical form is read already, 0 when
 * it has none. */
static long long mdk_confine_form(long long path, long long grant, const char *canon,
                                  int entry, int write) {
  int refused = grant != mdk_nil() && (!canon || !mdk_grant_admits(grant, canon, entry));
  long long refusing = grant;
  for (struct mdk_file_bound *b = mdk_file_bounds; b; b = b->parent) {
    if (b->kind != write || (canon && mdk_file_bound_admits(b, canon, entry))) continue;
    refused = 1;
    refusing = b->grant;
  }
  if (!refused) return 0;
  mdk_performed_line("refused\n", 8);
  return mdk_refusal(path, refusing, 1);
}

/* A file call's place (docs/design/HOST-AUTHORITY-DESIGN.md section 14).
 *
 * A path is judged against an element by its text, as the checker reads it,
 * and then walked beneath the element's directory one name at a time, each
 * name looked up in the descriptor of the directory before it.  Nothing is
 * looked up by a name the walk did not itself read, so what a name leads to
 * cannot change between the judging and the call: the call is made on the
 * last name, in the directory the walk holds.
 *
 * The element's directory is opened from the root by its canonical path with
 * no link followed.  That path was read when the element was fixed, so a link
 * put on it since is a refusal and not another directory.  No descriptor
 * outlives the call. */

/* How a directory is opened to be walked through: for search alone where the
 * system has such an open, else for reading. */
#if defined(O_PATH)
#define MDK_DIR_FLAGS (O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
#elif defined(O_SEARCH)
#define MDK_DIR_FLAGS (O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
#else
#define MDK_DIR_FLAGS (O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
#endif

/* The links one walk follows, and the directories it holds at once: a path
 * deeper than that beneath its element's directory is ENAMETOOLONG. */
#define MDK_WALK_LINKS 40
#define MDK_WALK_DEPTH 128

/* Where a call acts: a name in a directory this process holds open, or the
 * directory itself when `name` is empty.  `as_dir` says the path's text asked
 * for a directory, and how (mdk_text_names_directory). */
struct mdk_place {
  int dir;
  int as_dir;
  char name[NAME_MAX + 1];
};

enum mdk_walk {
  MDK_WALK_OK,
  MDK_WALK_OUTSIDE,   /* the element does not admit the path, by its text or by what lies in it */
  MDK_WALK_STRAYED,   /* nor by where the element's own links led when it was fixed or lead now */
  MDK_WALK_DANGLING,  /* the path ends at a link, inside, whose target is absent */
  MDK_WALK_CANONICAL, /* the element is one mdk_text_special names: the canonical form judges */
  MDK_WALK_FAILED     /* the system's reason is in errno */
};

/* Opens the directory `name` in `at` with no link followed.  A link there is
 * ELOOP: Linux says ENOTDIR of one when a directory is asked for. */
static int mdk_open_dir_at(int at, const char *name) {
  int fd = openat(at, name, MDK_DIR_FLAGS);
  if (fd < 0 && (errno == ENOTDIR || errno == EMLINK)) {
    int kept = errno;
    struct stat st;
    errno = kept == EMLINK
                || (fstatat(at, name, &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISLNK(st.st_mode))
            ? ELOOP : kept;
  }
  return fd;
}

/* The directory the absolute path `canon` names, every name on it required to
 * be a directory that is no link.  A descriptor, or -1: errno is ELOOP when a
 * name on the path is a link, and the system's reason otherwise.  A launch
 * opens its child's working directory with it (runtime/medaka_process.c). */
int mdk_open_plain_dir(const char *canon) {
  if (canon[0] != '/') { errno = EINVAL; return -1; }
#if defined(SYS_openat2) && defined(MDK_HAVE_OPENAT2)
  struct open_how how = {.flags = O_PATH | O_DIRECTORY | O_CLOEXEC,
                         .resolve = RESOLVE_NO_SYMLINKS | RESOLVE_NO_MAGICLINKS};
  int held = (int)syscall(SYS_openat2, AT_FDCWD, canon, &how, sizeof how);
  /* A kernel before 5.6, or a filter that knows no such call, is asked one
   * name at a time. */
  if (held >= 0 || (errno != ENOSYS && errno != EPERM && errno != E2BIG)) return held;
#endif
  int at = open("/", MDK_DIR_FLAGS);
  const char *from = canon;
  while (at >= 0) {
    while (*from == '/') from++;
    if (*from == '\0') break;
    size_t n = strcspn(from, "/");
    char name[NAME_MAX + 1];
    struct stat st;
    int next = -1, error = 0;
    if (n > NAME_MAX) error = ENAMETOOLONG;
    else {
      memcpy(name, from, n);
      name[n] = '\0';
      if (strcmp(name, "..") == 0) error = EINVAL;
      else if (strcmp(name, ".") == 0) { from += n; continue; }
      else if (fstatat(at, name, &st, AT_SYMLINK_NOFOLLOW) != 0) error = errno;
      else if (S_ISLNK(st.st_mode)) error = ELOOP;
      else if (!S_ISDIR(st.st_mode)) error = ENOTDIR;
      else if ((next = mdk_open_dir_at(at, name)) < 0) error = errno;
    }
    close(at);
    at = next;
    from += n;
    if (at < 0) errno = error;
  }
  return at;
}

/* Walks `rest`, a relative path, beneath the directory `root`, which the
 * caller keeps.  The descriptors of the directories entered are kept on a
 * stack: a `..` pops it, and at the bottom is MDK_WALK_STRAYED with nothing
 * looked up.  A link is read and its target walked in its place, from the
 * directory the link is in; a target that is an absolute path is
 * MDK_WALK_STRAYED.  With `entry` the last name is not looked up.  Otherwise
 * a link at the last name is followed too, and one whose target is absent is
 * MDK_WALK_DANGLING.  On MDK_WALK_OK `*place` holds a descriptor the caller
 * closes. */
static enum mdk_walk mdk_walk_beneath(int root, const char *rest, int entry,
                                      struct mdk_place *place) {
  char pending[PATH_MAX + 1], target[PATH_MAX];
  int stack[MDK_WALK_DEPTH];
  int depth = 0, links = 0, tail_from_link = 0, error = 0;
  enum mdk_walk result = MDK_WALK_FAILED;
  size_t rl = strlen(rest);
  if (rl >= PATH_MAX) { errno = ENAMETOOLONG; return MDK_WALK_FAILED; }
  memcpy(pending, rest, rl + 1);
  stack[0] = root;
  place->dir = -1;
  place->as_dir = 0;
  place->name[0] = '\0';
  char *at = pending;
  for (;;) {
    while (*at == '/') at++;
    if (*at == '\0') break;
    char *end = at + strcspn(at, "/");
    /* A name is the last when only `/` and `.` follow it, which a link's
     * target can end in. */
    char *after = end;
    while (*after == '/' || (*after == '.' && (after[1] == '/' || after[1] == '\0') && after > end))
      after++;
    int last = *after == '\0';
    size_t nl = (size_t)(end - at);
    char name[NAME_MAX + 1];
    if (nl > NAME_MAX) { error = ENAMETOOLONG; goto done; }
    memcpy(name, at, nl);
    name[nl] = '\0';
    at = *end ? end + 1 : end;
    if (strcmp(name, ".") == 0) continue;
    if (strcmp(name, "..") == 0) {
      if (depth == 0) { result = MDK_WALK_STRAYED; goto done; }
      close(stack[depth--]);
      continue;
    }
    if (last && entry && !place->as_dir) {
      strcpy(place->name, name);
      break;
    }
    struct stat st;
    if (fstatat(stack[depth], name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
      if (errno != ENOENT || !last) { error = errno; goto done; }
      if (tail_from_link) { result = MDK_WALK_DANGLING; goto done; }
      strcpy(place->name, name);
      break;
    }
    if (S_ISLNK(st.st_mode)) {
      if (++links > MDK_WALK_LINKS) { error = ELOOP; goto done; }
      ssize_t tl = readlinkat(stack[depth], name, target, sizeof target - 1);
      /* No link any more: the name changed under the walk. */
      if (tl < 0) { error = errno == EINVAL ? EAGAIN : errno; goto done; }
      if (tl == 0) { error = ENOENT; goto done; }
      target[tl] = '\0';
      if (target[0] == '/') { result = MDK_WALK_STRAYED; goto done; }
      /* A target that ends in `/` or `.` names a directory, as a path does.
       * The first such spelling the system comes to is the one it answers
       * for, so a later link's does not replace it. */
      if (last && !place->as_dir) place->as_dir = mdk_text_names_directory(target);
      size_t left = strlen(at);
      if ((size_t)tl + 1 + left >= sizeof pending) { error = ENAMETOOLONG; goto done; }
      /* The target takes the link's place, before what is left of the path. */
      memmove(pending + tl + 1, at, left + 1);
      memcpy(pending, target, (size_t)tl);
      pending[tl] = '/';
      at = pending;
      if (last) tail_from_link = 1;
      continue;
    }
    if (last) {
      strcpy(place->name, name);
      break;
    }
    if (!S_ISDIR(st.st_mode)) { error = ENOTDIR; goto done; }
    if (depth + 1 >= MDK_WALK_DEPTH) { error = ENAMETOOLONG; goto done; }
    int next = mdk_open_dir_at(stack[depth], name);
    /* The name was a directory a moment ago.  One that is a link by now is
     * not followed. */
    if (next < 0) { error = errno == ELOOP ? EAGAIN : errno; goto done; }
    stack[++depth] = next;
  }
#ifdef F_DUPFD_CLOEXEC
  place->dir = depth == 0 ? fcntl(root, F_DUPFD_CLOEXEC, 0) : stack[depth];
#else
  place->dir = depth == 0 ? dup(root) : stack[depth];
#endif
  if (place->dir < 0) { error = errno; goto done; }
  if (depth > 0) depth--;
  result = MDK_WALK_OK;
done:
  while (depth > 0) close(stack[depth--]);
  errno = error;
  return result;
}

/* Whether the path `text` names the entry `place` is (`mdk_text_names`). */
static int mdk_same_entry(const char *text, const struct mdk_place *place) {
  struct stat held;
  return fstat(place->dir, &held) == 0 && mdk_text_names(text, place->name, &held);
}

/* The place `name` in the directory the absolute path `canon` names, by
 * mdk_open_plain_dir; the directory `/` itself for `canon` "/". */
static enum mdk_walk mdk_place_named(const char *canon, struct mdk_place *place) {
  char dir[PATH_MAX];
  const char *slash = strrchr(canon, '/');
  size_t dl = slash == canon ? 1 : (size_t)(slash - canon);
  if (strlen(slash + 1) > NAME_MAX) { errno = ENAMETOOLONG; return MDK_WALK_FAILED; }
  memcpy(dir, canon, dl);
  dir[dl] = '\0';
  int at = mdk_open_plain_dir(dir);
  if (at < 0) return errno == ELOOP ? MDK_WALK_STRAYED : MDK_WALK_FAILED;
  place->dir = at;
  strcpy(place->name, slash + 1);
  return MDK_WALK_OK;
}

static void mdk_place_drop(struct mdk_place *place) {
  int kept = errno;
  if (place->dir >= 0) close(place->dir);
  place->dir = -1;
  errno = kept;
}

/* Where a path that goes through a link with no target points: the canonical
 * form of the place it names once each such link's target stands in the
 * link's place, into `out` (PATH_MAX bytes).  The links are read one at a
 * time, each target taken from its link's directory as the system takes it,
 * and the names after the link follow the target.  A path, or a target, that
 * names a directory by its spelling (`link/`, `link/.`) asks of the name
 * before.  With `entry` the last name is not followed: the place is that name
 * in the directory the rest points at.  0 when the path leads to a file, when
 * no link is on its way to nothing, and when it leads to nothing for another
 * reason than an absent name. */
static int mdk_pointed_place(const char *p, int entry, char *out) {
  char at[PATH_MAX], names[PATH_MAX], probe[PATH_MAX], target[PATH_MAX];
  char *comps[PATH_MAX / 2 + 1];
  size_t n = strlen(p);
  if (n == 0 || n >= PATH_MAX) return 0;
  memcpy(at, p, n + 1);
  if (entry) {
    char *slash = strrchr(at, '/');
    const char *last = slash ? slash + 1 : at;
    if (!*last || !strcmp(last, ".") || !strcmp(last, "..")) return 0;
    strcpy(target, last);
    if (!slash) strcpy(at, ".");
    else slash[slash == at] = '\0';
    return mdk_pointed_place(at, 0, out) && mdk_path_append(out, target);
  }
  for (int links = 0; links <= MDK_WALK_LINKS; links++) {
    struct stat st;
    int absolute = at[0] == '/', count = mdk_path_components(at, names, comps), k = 0;
    /* The first name that leads to nothing. */
    do {
      if (++k > count || !mdk_path_join(absolute, comps, k, probe)) return 0;
    } while (stat(probe, &st) == 0);
    if (lstat(probe, &st) != 0) return links > 0 && errno == ENOENT && mdk_canon_path(at, 0, out);
    if (!S_ISLNK(st.st_mode)) return 0;
    ssize_t tl = readlink(probe, target, sizeof target - 1);
    if (tl <= 0) return 0;
    target[tl] = '\0';
    /* The path from here on: the link's directory unless the target is
     * absolute, the target, and the names after the link. */
    if (target[0] == '/') at[0] = '\0';
    else if (!mdk_path_join(absolute, comps, k - 1, at)) return 0;
    size_t len = strlen(at);
    for (int i = k - 1; i < count; i++) {
      const char *name = i == k - 1 ? target : comps[i];
      size_t nl = strlen(name);
      if (len + 1 + nl >= PATH_MAX) return 0;
      if (len > 0) at[len++] = '/';
      memcpy(at + len, name, nl + 1);
      len += nl;
    }
  }
  return 0;
}

/* Where `text` is under the exact element `e`: the element's own name in its
 * own directory, neither looked up through a link, since what the element
 * led to was read when it was fixed.  A call on an entry is at the element's
 * name as an entry; any other at what the element led to.  An element that
 * led to nothing through a link with no target is for a read at the place it
 * pointed at, and has no place for a write.  One that led to nothing for
 * another reason (a link to itself, a link through a file) has none for any
 * call.
 *
 * The element was fixed by what stood then on the way its links led, which
 * can be outside every bound around it.  So its refusals are one answer,
 * MDK_WALK_STRAYED, whatever it led to, which gives way to a refusal by an
 * authority around it (mdk_judge_text). */
static int mdk_names_now(const char *text, const char *canon, int entry);
static enum mdk_walk mdk_exact_place(const struct mdk_fixed_element *e, const char *text,
                                     int entry, int writing, struct mdk_place *place) {
  int by_written = e->written && strcmp(text, e->written) == 0;
  int by_named = e->named && strcmp(text, e->named) == 0;
  int by_followed = e->followed && strcmp(text, e->followed) == 0;
  if (!by_written && !by_named && !by_followed) return MDK_WALK_OUTSIDE;
  const char *canon = entry && (by_written || by_named) ? e->named : e->followed;
  if (!mdk_way_kept(e, canon ? canon : e->pointed, text, entry)) return MDK_WALK_STRAYED;
  if (!canon) {
    canon = e->pointed;
    if (!canon) return MDK_WALK_STRAYED;
    if (writing) return mdk_names_now(text, canon, entry) ? MDK_WALK_DANGLING : MDK_WALK_STRAYED;
  }
  if (mdk_text_special(canon))
    return mdk_names_now(text, canon, entry) ? MDK_WALK_CANONICAL : MDK_WALK_STRAYED;
  int by_own_text = strcmp(text, canon) == 0;
  enum mdk_walk placed = mdk_place_named(canon, place);
  if (placed != MDK_WALK_OK) {
    /* The place cannot be walked to.  That is the element's answer only
     * while the path still names the place: one that has come to name
     * another place, or a file, is not this element's to answer for. */
    if (placed == MDK_WALK_FAILED && !by_own_text) {
      int error = errno;
      if (!mdk_names_now(text, canon, entry)) return MDK_WALK_STRAYED;
      errno = error;
    }
    return placed;
  }
  if (entry && by_own_text) return MDK_WALK_OK;
  struct stat there;
  int present = place->name[0] == '\0'
                    ? fstat(place->dir, &there) == 0
                    : fstatat(place->dir, place->name, &there, AT_SYMLINK_NOFOLLOW) == 0;
  int unseen = present ? 0 : errno;
  /* What the element led to is no link, so a link at its place was put there
   * since the element was fixed. */
  if (!entry && present && S_ISLNK(there.st_mode)) {
    mdk_place_drop(place);
    return MDK_WALK_STRAYED;
  }
  if (by_own_text) return MDK_WALK_OK;
  /* The path is the element by another text than the place's own.  That text
   * must still lead there: an element fixed through a link that has been
   * pointed elsewhere since does not answer for the link's new target. */
  int same_entry = mdk_same_entry(text, place);
  if (entry) {
    if (same_entry) return MDK_WALK_OK;
  } else if (present) {
    if (mdk_leads_to(text, &there)) return MDK_WALK_OK;
  } else if (unseen != ENOENT) {
    /* The name cannot be looked at, in a directory that may not be searched:
     * the system's reason, by the rule of a place that cannot be walked to. */
    mdk_place_drop(place);
    if (!mdk_names_now(text, canon, 0)) return MDK_WALK_STRAYED;
    errno = unseen;
    return MDK_WALK_FAILED;
  } else {
    /* Nothing is at the place yet.  The text names it when it is the same
     * name in the same directory; any other text is a link with no target. */
    if (same_entry) return MDK_WALK_OK;
    mdk_place_drop(place);
    /* The text is a link.  It is one with no target only while it still
     * points at the place: a link pointed elsewhere since is not this
     * element's to answer for. */
    return mdk_names_now(text, canon, 0) ? MDK_WALK_DANGLING : MDK_WALK_STRAYED;
  }
  mdk_place_drop(place);
  return MDK_WALK_STRAYED;
}

/* Whether the path `text` names the place `canon` as it is read now: by its
 * canonical form, an entry's when `entry`, or, where it goes through a link
 * with no target, by where it points. */
static int mdk_names_now(const char *text, const char *canon, int entry) {
  char now[PATH_MAX];
  if (!mdk_canon_path(text, entry, now) && !mdk_pointed_place(text, entry, now)) return 0;
  return strcmp(now, canon) == 0;
}

/* Where `text` is under the pattern `e`, whose directory is `root` in the
 * text (the element's written directory or its canonical one).  A directory
 * that was not there through a link with no target is for a read the place it
 * pointed at, and a write has none, as under an exact element; so are the
 * refusals that are not by text alone. */
static enum mdk_walk mdk_pattern_place_from(const struct mdk_fixed_element *e, const char *root,
                                            const char *text, int entry, int writing,
                                            struct mdk_place *place) {
  const char *rest = mdk_text_beneath(text, root);
  if (!rest) return MDK_WALK_OUTSIDE;
  size_t sl = strlen(e->stem);
  if (rest[0] == '\0' ? sl != 0 : strncmp(rest, e->stem, sl) != 0) return MDK_WALK_OUTSIDE;
  /* The checker reads a `..` as removing the name before it, and a path that
   * climbs above its element's directory so, or out of the name a stem
   * admits, as outside the element.  So is it here, with nothing looked up. */
  int depth = 0, floor = sl != 0;
  for (const char *at = rest; *at;) {
    size_t n = strcspn(at, "/");
    if (n == 2 && at[0] == '.' && at[1] == '.') {
      if (--depth < floor) return MDK_WALK_OUTSIDE;
    } else depth++;
    at += n;
    while (*at == '/') at++;
  }
  const char *dir = e->dir ? e->dir : writing ? 0 : e->pointed;
  if (!dir) return MDK_WALK_STRAYED;
  if (mdk_text_special(dir))
    return mdk_names_now(root, dir, 0) ? MDK_WALK_CANONICAL : MDK_WALK_STRAYED;
  int by_other_text = strcmp(root, dir) != 0;
  if (by_other_text && !mdk_way_kept(e, dir, root, rest[0] == '\0' && entry))
    return MDK_WALK_STRAYED;
  int held = rest[0] == '\0' && entry ? -1 : mdk_open_plain_dir(dir);
  if (rest[0] == '\0' && (entry || (held < 0 && (errno == ENOENT || errno == ENOTDIR)))) {
    /* The pattern's own directory as an entry, or where no directory is, is
     * its name in the directory that holds it.  The written text names that
     * entry when a link led to the directory above it, and not when its own
     * last name is the link: then it is a link with no target to a read, as
     * long as it points at the directory's place and nothing is there. */
    enum mdk_walk placed = mdk_place_named(dir, place);
    /* The directory that holds the entry cannot be walked to.  That is the
     * element's answer only while the written text still names the entry. */
    if (placed == MDK_WALK_FAILED && by_other_text) {
      int error = errno;
      if (!mdk_names_now(root, dir, entry || writing)) return MDK_WALK_STRAYED;
      errno = error;
    }
    if (placed != MDK_WALK_OK || !by_other_text || mdk_same_entry(root, place)) return placed;
    struct stat there;
    int absent = place->name[0] != '\0'
                 && fstatat(place->dir, place->name, &there, AT_SYMLINK_NOFOLLOW) != 0
                 && errno == ENOENT;
    mdk_place_drop(place);
    return !entry && !writing && absent && mdk_names_now(root, dir, 0) ? MDK_WALK_DANGLING
                                                                       : MDK_WALK_STRAYED;
  }
  if (held < 0) {
    if (errno == ELOOP) return MDK_WALK_STRAYED;
    /* The directory cannot be opened.  That is the element's answer only
     * while the written text still names it: a link pointed at another
     * directory since, or replaced by one, is not this element's to answer
     * for. */
    if (by_other_text) {
      int error = errno;
      if (!mdk_names_now(root, dir, 0)) return MDK_WALK_STRAYED;
      errno = error;
    }
    return MDK_WALK_FAILED;
  }
  /* An element fixed through a link names where the link led then.  A path
   * that matches by the element's written text is admitted only while that
   * text still leads there. */
  struct stat st;
  if (by_other_text && !(fstat(held, &st) == 0 && mdk_leads_to(root, &st))) {
    close(held);
    return MDK_WALK_STRAYED;
  }
  enum mdk_walk result;
  const char *slash = sl != 0 ? strchr(rest, '/') : 0;
  if (sl == 0) {
    result = mdk_walk_beneath(held, rest, entry, place);
  } else if (!slash) {
    /* Under a stem the first name is the last here, and is no link: the walk
     * leaves it unread, so it is read now. */
    result = mdk_walk_beneath(held, rest, 1, place);
    if (result == MDK_WALK_OK && !entry
        && fstatat(place->dir, place->name, &st, AT_SYMLINK_NOFOLLOW) == 0
        && S_ISLNK(st.st_mode)) {
      mdk_place_drop(place);
      result = MDK_WALK_STRAYED;
    }
  } else {
    /* Under a stem the first name is entered with no link followed, and the
     * rest is held to it. */
    char first[NAME_MAX + 1];
    size_t fl = (size_t)(slash - rest);
    int inner = -1, error = 0;
    if (fl > NAME_MAX) error = ENAMETOOLONG;
    else {
      memcpy(first, rest, fl);
      first[fl] = '\0';
      if (fstatat(held, first, &st, AT_SYMLINK_NOFOLLOW) != 0) error = errno;
      else if (S_ISLNK(st.st_mode)) error = ELOOP;
      else if (!S_ISDIR(st.st_mode)) error = ENOTDIR;
      else if ((inner = mdk_open_dir_at(held, first)) < 0) error = errno;
    }
    if (inner < 0) {
      close(held);
      errno = error;
      return error == ELOOP ? MDK_WALK_STRAYED : MDK_WALK_FAILED;
    }
    result = mdk_walk_beneath(inner, slash + 1, entry, place);
    int kept = errno;
    close(inner);
    errno = kept;
  }
  int kept = errno;
  close(held);
  errno = kept;
  return result;
}

/* Where the path `text` (from mdk_path_text) is under the element `e`, which
 * is no `*` alone.  `as_dir` says the path as written named a directory
 * (mdk_text_names_directory). */
static enum mdk_walk mdk_element_place(const struct mdk_fixed_element *e, const char *text,
                                       int entry, int as_dir, int writing,
                                       struct mdk_place *place) {
  place->dir = -1;
  place->as_dir = 0;
  place->name[0] = '\0';
  if (as_dir) entry = 0;
  enum mdk_walk result = MDK_WALK_OUTSIDE;
  if (e->kind == 2) result = mdk_exact_place(e, text, entry, writing, place);
  else if (e->stem) {
    if (e->written) result = mdk_pattern_place_from(e, e->written, text, entry, writing, place);
    if ((result == MDK_WALK_OUTSIDE || result == MDK_WALK_STRAYED) && e->dir
        && !(e->written && strcmp(e->written, e->dir) == 0)) {
      struct mdk_place by_dir = {-1, 0, {0}};
      enum mdk_walk walked = mdk_pattern_place_from(e, e->dir, text, entry, writing, &by_dir);
      if (walked != MDK_WALK_OUTSIDE) { result = walked; *place = by_dir; }
    }
  }
  /* An element with no link of its own lies where its text says, so what it
   * refuses rests on nothing outside an authority that admits that text. */
  const char *led = e->kind == 2 ? e->followed : e->dir;
  if (result == MDK_WALK_STRAYED && e->written && led && strcmp(e->written, led) == 0)
    result = MDK_WALK_OUTSIDE;
  if (result == MDK_WALK_OK && as_dir) place->as_dir = as_dir;
  return result;
}

/* Whether two places are one: the same name in the same directory, or, where
 * one names a directory by itself and the other by its entry, the same file. */
static int mdk_same_place(const struct mdk_place *a, const struct mdk_place *b) {
  struct stat sa, sb;
  if (fstat(a->dir, &sa) != 0 || fstat(b->dir, &sb) != 0) return 0;
  if (sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino) return strcmp(a->name, b->name) == 0;
  if (a->name[0] != '\0' && b->name[0] != '\0') return 0;
  if (a->name[0] != '\0' && fstatat(a->dir, a->name, &sa, AT_SYMLINK_NOFOLLOW) != 0) return 0;
  if (b->name[0] != '\0' && fstatat(b->dir, b->name, &sb, AT_SYMLINK_NOFOLLOW) != 0) return 0;
  return sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino;
}

/* What one authority says of a path: the best its elements say, a place
 * before a failure of the system, that before a link with no target, that
 * before MDK_WALK_STRAYED, and that before MDK_WALK_OUTSIDE.  `any`
 * says an element admits every path, or is the path's own text, and so
 * names no place. */
struct mdk_authority_said {
  enum mdk_walk best;
  int any, error;
  struct mdk_place place;
};

/* Takes one element's answer; 1 when no other element need be asked. */
static int mdk_said_take(struct mdk_authority_said *said, enum mdk_walk walked,
                         const struct mdk_place *place) {
  if (walked == MDK_WALK_OK) { said->best = walked; said->place = *place; return 1; }
  if (walked == MDK_WALK_CANONICAL) { said->best = walked; return 1; }
  if (walked == MDK_WALK_FAILED && said->best != MDK_WALK_FAILED) {
    said->best = walked;
    said->error = errno ? errno : EIO;
  }
  if (walked == MDK_WALK_DANGLING
      && (said->best == MDK_WALK_OUTSIDE || said->best == MDK_WALK_STRAYED))
    said->best = walked;
  if (walked == MDK_WALK_STRAYED && said->best == MDK_WALK_OUTSIDE) said->best = walked;
  return 0;
}

/* What a bound, as fixed, says. */
static void mdk_bound_said(const struct mdk_file_bound *b, const char *text, int entry,
                           int as_dir, int writing, struct mdk_authority_said *said) {
  *said = (struct mdk_authority_said){MDK_WALK_OUTSIDE, 0, 0, {-1, 0, {0}}};
  for (const struct mdk_fixed_element *f = b->fixed; f->kind >= 0; f++)
    if (f->kind == 0) { said->any = 1; return; }
  for (const struct mdk_fixed_element *f = b->fixed; f->kind >= 0; f++) {
    struct mdk_place place;
    if (mdk_said_take(said, mdk_element_place(f, text, entry, as_dir, writing, &place), &place))
      return;
  }
}

/* Whether a walk that failed for the reason `error` stopped at a name the
 * system stops at too, so that the path, resolved by the system, goes no
 * further than the walk did.  Any other reason is the walk's own (the
 * directories or the descriptors it may hold), and the system could go on
 * from there, out of the bound. */
static int mdk_walk_stopped(int error) {
  return error == ENOENT || error == ENOTDIR || error == ELOOP || error == EACCES;
}

/* Whether a bound of `kind` in force refuses the path `text`, or cannot tell. */
static int mdk_bounds_refuse(int kind, const char *text, int entry) {
  struct mdk_authority_said said;
  for (struct mdk_file_bound *b = mdk_file_bounds; b; b = b->parent) {
    if (b->kind != kind) continue;
    mdk_bound_said(b, text, entry, 0, kind, &said);
    if (said.any) continue;
    if (said.best == MDK_WALK_OK) mdk_place_drop(&said.place);
    if (said.best == MDK_WALK_OUTSIDE || said.best == MDK_WALK_STRAYED
        || (said.best == MDK_WALK_FAILED && !mdk_walk_stopped(said.error)))
      return 1;
  }
  return 0;
}

/* Takes from the elements of a bound being entered the forms read on a way the
 * bounds around it refuse.  The canonical form passes over that way: a link
 * that leaves the bound around it and comes back has one or none by what
 * stands outside.  An element with no such form names no place.  The bounds
 * judge the element's text by their own walk, as they judge a call's path, so
 * a link on their own spelling leads where they were fixed.  An element that
 * is its own canonical form has no link on its way, and is not walked. */
static void mdk_fixed_leave(struct mdk_fixed_element *fixed, int kind) {
  int within = 0;
  for (struct mdk_file_bound *b = mdk_file_bounds; b && !within; b = b->parent)
    within = b->kind == kind;
  if (!within) return;
  for (struct mdk_fixed_element *f = fixed; f->kind >= 0; f++) {
    if (f->kind == 0 || (f->written && mdk_text_special(f->written))) continue;
    const char *led = f->kind == 2 ? f->followed : f->dir;
    if (f->written && led && strcmp(f->written, led) == 0) continue;
    char text[PATH_MAX + NAME_MAX + 3];
    int stemmed = f->kind == 1 && f->stem[0] != '\0';
    /* A stem is judged as a name it begins: `.` and `..` are none. */
    if (f->written)
      snprintf(text, sizeof text, stemmed ? "%s/%s%s" : "%s", f->written, stemmed ? f->stem : "",
               stemmed && f->stem[strspn(f->stem, ".")] == '\0' ? "x" : "");
    int leaves = !f->written || mdk_bounds_refuse(kind, text, stemmed);
    if (f->kind == 1 && leaves) f->named = f->dir = 0;
    /* An exact element taken as an entry has a way of its own, its last name
     * not followed. */
    if (f->kind == 2 && f->named
        && (f->followed && strcmp(f->named, f->followed) == 0
                ? leaves
                : !f->written || (strcmp(f->named, f->written) != 0
                                  && mdk_bounds_refuse(kind, text, 1))))
      f->named = 0;
    if (leaves) f->followed = f->pointed = 0;
  }
}

/* What the grant made at the call says, its elements read now.  An exact
 * element that is the path's own text checks nothing: the path is what it
 * names, whatever that leads to. */
static void mdk_grant_said(long long grant, const char *cwd, const char *path, const char *text,
                           int entry, int as_dir, int writing,
                           struct mdk_authority_said *said) {
  *said = (struct mdk_authority_said){MDK_WALK_OUTSIDE, 0, 0, {-1, 0, {0}}};
  struct mdk_element_form form;
  char written[PATH_MAX];
  for (long long g = grant; g != mdk_nil(); g = ((const long long *)g)[2]) {
    long long s = ((const long long *)g)[1];
    mdk_element_parse((const char *)s + 24, ((const long long *)s)[1], &form);
    if (form.kind == 0
        || (form.kind == 2 && form.text[0] != '\0' && (cwd || form.text[0] == '/')
            && !mdk_text_names_directory(form.text) == !mdk_text_names_directory(path)
            && mdk_path_text(cwd, form.text, written) && strcmp(written, text) == 0)) {
      said->any = 1;
      return;
    }
  }
  for (long long g = grant; g != mdk_nil(); g = ((const long long *)g)[2]) {
    long long s = ((const long long *)g)[1];
    mdk_element_resolve((const char *)s + 24, ((const long long *)s)[1], 1, &form);
    int has_written = form.text[0] != '\0' && (cwd || form.text[0] == '/')
                      && mdk_path_text(cwd, form.text, written);
    struct mdk_fixed_element fixed = {form.kind, form.has_followed ? form.followed : 0,
                                      form.has_named ? form.named : 0, has_written ? written : 0,
                                      form.has_dir ? form.dir : 0, form.stem,
                                      form.has_pointed ? form.pointed : 0};
    struct mdk_place place;
    if (mdk_said_take(said, mdk_element_place(&fixed, text, entry, as_dir, writing, &place),
                      &place))
      return;
  }
}

enum mdk_judged {
  MDK_JUDGED_PLAIN,    /* nothing holds the call to a place: it is made by its name */
  MDK_JUDGED_PLACED,   /* every authority admits the call, at the place given */
  MDK_JUDGED_REFUSED,
  MDK_JUDGED_FAILED,   /* the system's reason is in errno, and no line is in the log */
  MDK_JUDGED_CANONICAL /* a path mdk_text_special names: mdk_confine_canonical judges it */
};

/* Judges a file call: the grant made at the call first, then the bounds of
 * the kind from the innermost out.  Each authority that names a place must
 * name the same one.
 *
 * The first authority that says MDK_WALK_OUTSIDE is the one the refusal
 * names.  Where none does, it is the outermost of those that refuse.  An
 * inner authority's answer otherwise can rest on what stands at a place an
 * outer one does not admit, so it is not given when an outer one refuses.
 * `p` is the path judged, and `path` the one a refusal names: the call's
 * own, of which `p` can be a part. */
static enum mdk_judged mdk_judge_text(long long path, const char *p, long long grant, int entry,
                                      int writing, struct mdk_place *place,
                                      long long *refused) {
  if (!mdk_file_bounded(grant, writing)) return MDK_JUDGED_PLAIN;
  char cwd_text[PATH_MAX], text[PATH_MAX];
  const char *cwd = getcwd(cwd_text, sizeof cwd_text) ? cwd_text : 0;
  long long refusing = grant;
  int resolved = 0, have = 0, failed = 0, canonical = 0, strayed = 0;
  int as_dir = mdk_text_names_directory(p);
  struct mdk_place held = {-1, 0, {0}};
  struct mdk_authority_said said;
  struct mdk_file_bound *b = mdk_file_bounds;
  if (refusing == mdk_nil())
    for (struct mdk_file_bound *first = b; first; first = first->parent)
      if (first->kind == writing) { refusing = first->grant; break; }
  if (p[0] == '\0' || (!cwd && p[0] != '/') || !mdk_path_text(cwd, p, text)) goto refuse;
  if (mdk_text_special(text)) return MDK_JUDGED_CANONICAL;
  for (int asked_grant = 0;; asked_grant = 1) {
    long long authority;
    if (!asked_grant) {
      if (grant == mdk_nil()) continue;
      authority = grant;
      mdk_grant_said(grant, cwd, p, text, entry, as_dir, writing, &said);
    } else {
      while (b && b->kind != writing) b = b->parent;
      if (!b) break;
      authority = b->grant;
      mdk_bound_said(b, text, entry, as_dir, writing, &said);
      b = b->parent;
    }
    if (said.any) continue;
    if (said.best == MDK_WALK_CANONICAL) {
      canonical = 1;
      continue;
    }
    if (said.best == MDK_WALK_FAILED) {
      if (!failed) failed = said.error;
      continue;
    }
    /* A read at a link that leads to no file, inside what the authority
     * admits, finds none: the system's answer for an absent file.  A write
     * there is refused, since it would make the file through the link. */
    if (said.best == MDK_WALK_DANGLING && !writing) {
      if (!failed) failed = ENOENT;
      continue;
    }
    if (said.best == MDK_WALK_OK && !have) {
      held = said.place;
      have = 1;
      continue;
    }
    if (said.best == MDK_WALK_OK) {
      int same = mdk_same_place(&held, &said.place);
      mdk_place_drop(&said.place);
      if (same) continue;
    }
    refusing = authority;
    resolved = said.best != MDK_WALK_DANGLING;
    if (said.best == MDK_WALK_OUTSIDE) goto refuse;
    strayed = 1;
  }
  if (strayed) goto refuse;
  if (canonical) {
    mdk_place_drop(&held);
    return MDK_JUDGED_CANONICAL;
  }
  if (failed) {
    mdk_place_drop(&held);
    errno = failed;
    return MDK_JUDGED_FAILED;
  }
  if (!have) return MDK_JUDGED_PLAIN;
  *place = held;
  return MDK_JUDGED_PLACED;
refuse:
  mdk_place_drop(&held);
  mdk_performed_line("refused\n", 8);
  *refused = mdk_refusal(path, refusing, resolved);
  return MDK_JUDGED_REFUSED;
}

static enum mdk_judged mdk_judge(long long path, long long grant, int entry, int writing,
                                 struct mdk_place *place, long long *refused) {
  return mdk_judge_text(path, (const char *)path + 24, grant, entry, writing, place, refused);
}

/* Whether the system would read none of a call's path, once the authorities
 * have placed it: it reads no path of PATH_MAX bytes, however short the
 * place it names when its `.` and empty names are dropped.  It is asked
 * last, as a call made by path would ask it, so a refusal and a failure of
 * the walk come first.  1 with the place let go, the log's line written and
 * errno set. */
static int mdk_place_unread(long long path, struct mdk_place *place) {
  if (strlen((const char *)path + 24) < PATH_MAX) return 0;
  mdk_place_drop(place);
  mdk_performed_line("refused\n", 8);
  errno = ENAMETOOLONG;
  return 1;
}

/* Whether a program's name is spelled as a directory: its last name is empty
 * or `.`. */
static int mdk_spelled_as_directory(const char *name) {
  size_t length = strlen(name);
  if (length > 0 && name[length - 1] == '/') return 1;
  return length > 1 && name[length - 1] == '.' && name[length - 2] == '/';
}

/* Why the system starts nothing by a name spelled as a directory: it names a
 * directory, or a file that is none. */
static int mdk_slashed_program_error(const char *name) {
  struct stat st;
  if (stat(name, &st) != 0) return errno;
  return S_ISDIR(st.st_mode) ? EACCES : ENOTDIR;
}

/* Whether `..` is one of the names of the path `t`. */
static int mdk_text_has_dotdot(const char *t) {
  for (const char *at = t; *at;) {
    if (*at == '/') { at++; continue; }
    size_t n = strcspn(at, "/");
    if (n == 2 && at[0] == '.' && at[1] == '.') return 1;
    at += n;
  }
  return 0;
}

/* Whether a `..` is left in the program path `name` when it is read by its
 * text, as a file path is (mdk_path_text): one that removes no name of the
 * working directory's own.  The system would pass through whatever is at
 * the names before such a `..`, so the canonical form of the path tells
 * whether they are there.  `text` takes the text, or is empty when the path
 * has none, and then any `..` in the path as written is one left. */
static int mdk_program_climbs(const char *name, const char *cwd, char *text) {
  if ((cwd || name[0] == '/') && mdk_path_text(cwd ? cwd : "", name, text))
    return mdk_text_has_dotdot(text);
  text[0] = '\0';
  return mdk_text_has_dotdot(name);
}

/* Whether the authority `grant` leaves the path `name`, which climbs
 * (mdk_program_climbs) and has the text `text`, to its canonical form.  It
 * does when an element is `*`, which admits every program, or when the path
 * leads into an element by that element's own spelling, so that every `..`
 * of the path is one the element is written with: an exact element of the
 * same text, or a pattern whose directory as written the text begins with,
 * where no `..` follows the directory.  The path then passes the names the
 * element passes.  A name's element has no spelling as a path, and an
 * element mdk_fix_programs takes no form of is none here either. */
static int mdk_program_text_own(long long grant, const char *cwd, const char *name,
                                const char *text) {
  struct mdk_element_form form;
  char written[PATH_MAX];
  size_t named = strlen(name);
  for (long long g = grant; g != mdk_nil(); g = ((const long long *)g)[2]) {
    long long cell = ((const long long *)g)[1];
    const char *elem = (const char *)cell + 24;
    long long length = ((const long long *)cell)[1];
    if (length == 1 && elem[0] == '*') return 1;
    if (length <= 0 || length >= PATH_MAX - 1 || memchr(elem, 0, (size_t)length)
        || !memchr(elem, '/', (size_t)length))
      continue;
    /* The same bytes are the same text, also where the text fits no buffer. */
    if (elem[length - 1] != '*' && (size_t)length == named && memcmp(elem, name, named) == 0)
      return 1;
    if (text[0] == '\0' || !(cwd || elem[0] == '/')) continue;
    mdk_element_parse(elem, length, &form);
    if (form.kind == 0 || form.text[0] == '\0'
        || !mdk_path_text(cwd ? cwd : "", form.text, written))
      continue;
    if (form.kind == 2) {
      if (strcmp(written, text) == 0) return 1;
      continue;
    }
    const char *rest = mdk_text_beneath(text, written);
    if (rest && !mdk_text_has_dotdot(rest) && strncmp(rest, form.stem, strlen(form.stem)) == 0)
      return 1;
  }
  return 0;
}

/* A program is judged by the real file that would run, as a path is by its
 * canonical form: a name with a `/` is a path, and one without is the file PATH
 * gives for it.  The caller executes `file`, not the name, so that a second
 * lookup cannot find another.  A name that ends in a `/` or in `/.` is judged
 * as the path it is and then starts nothing, as it starts nothing where no
 * bound is in force: its canonical form has lost that ending and would name a
 * program.
 *
 * A path that climbs is refused before its canonical form is asked for, by
 * the first authority that does not leave it to that form, so the answer is
 * one whatever lies at the names the `..` passes.
 *
 * Any other refusal names the outermost authority that refuses, and says the
 * path cannot be resolved only where that authority admits the place the path
 * stops at, or is fixed to that very path: an inner authority's answer, or a
 * second wording, would tell whether a place outside it is there.  For the
 * same reason a link that leaves the authority and comes back is spoken of only
 * where its text alone says that it does. */
enum mdk_program_verdict mdk_program_judge(long long program, long long grant, char *file,
                                           int *error, long long *refusal) {
  if (!mdk_file_bounded(grant, MDK_BOUND_EXEC)) return MDK_PROGRAM_OPEN;
  const char *name = (const char *)program + 24;
  char found[PATH_MAX], text[PATH_MAX];
  int resolved = 1, missing = 0;
  text[0] = '\0';
  if (strchr(name, '/')) {
    char cwd_text[PATH_MAX];
    const char *cwd = getcwd(cwd_text, sizeof cwd_text) ? cwd_text : 0;
    if (mdk_program_climbs(name, cwd, text)) {
      long long climbed = 0;
      if (grant != mdk_nil() && !mdk_program_text_own(grant, cwd, name, text)) climbed = grant;
      for (struct mdk_file_bound *b = mdk_file_bounds; !climbed && b; b = b->parent)
        if (b->kind == MDK_BOUND_EXEC && !mdk_program_text_own(b->grant, cwd, name, text))
          climbed = b->grant;
      if (climbed) {
        mdk_performed_line("refused\n", 8);
        *refusal = mdk_refusal(program, climbed, 1);
        return MDK_PROGRAM_REFUSED;
      }
    }
  }
  if (strchr(name, '/')) resolved = mdk_canon_path(name, 0, file);
  else if (mdk_find_program(name, found)) {
    resolved = mdk_canon_path(found, 0, file);
    mdk_program_placed(found);
    if (found[0] == '/') strcpy(text, found);
  } else { missing = 1; *error = errno; }
  /* A program is a file that has a name.  One held on a descriptor with no
   * name any more, or made in memory, is started under no bound. */
  int unnamed = !missing && resolved && mdk_own_fd_link(file);
  if (unnamed) resolved = 0;
  const char *canon = missing ? 0 : file;
  struct mdk_way way = {0};
  if (!missing && text[0] && !(resolved && strcmp(text, file) == 0))
    mdk_program_way(text, 0, 0, 0, &way);
  long long refused = 0;
  int unresolved = 0, left = 0;
  struct mdk_file_bound *b = mdk_file_bounds;
  for (int asked_grant = 0;; asked_grant = 1) {
    const struct mdk_fixed_element *forms;
    long long authority = grant;
    if (!asked_grant) {
      if (grant == mdk_nil()) continue;
      forms = mdk_fix_programs(grant, 0);
    } else {
      while (b && b->kind != MDK_BOUND_EXEC) b = b->parent;
      if (!b) break;
      forms = b->fixed;
      authority = b->grant;
      b = b->parent;
    }
    int leaves = 0, strays = way.returns && mdk_program_strays(forms, text, &leaves);
    if (resolved && !strays && mdk_program_admits(forms, canon, name)) continue;
    refused = authority;
    left = leaves;
    unresolved = !resolved && !strays && !leaves;
    if (unresolved && !unnamed && way.at[0] && !mdk_program_admits(forms, way.at, name)) {
      const struct mdk_fixed_element *own = forms;
      while (own->kind >= 0 && !(own->kind == 2 && !own->followed && own->written
                                 && strcmp(own->written, text) == 0)) own++;
      unresolved = own->kind >= 0;
    }
  }
  if (refused) {
    mdk_performed_line("refused\n", 8);
    *refusal = mdk_refusal(program, refused, !unresolved);
    if (left)
      *refusal = mdk_string_append(*refusal, mdk_str_cstr(
          ": a link on its way enters a directory that authority does not name and leaves it by `..`"));
    return MDK_PROGRAM_REFUSED;
  }
  if (!missing && mdk_spelled_as_directory(name)) {
    missing = 1;
    *error = mdk_slashed_program_error(name);
  }
  return missing ? MDK_PROGRAM_MISSING : MDK_PROGRAM_JUDGED;
}

static long long mdk_err_token(const char *token, long long message);

/* 0 when the call's grant and the `Net` bounds in force admit the host, else the
 * Err of the refusal.  Judged before the name is looked up.  The empty listen
 * address is every interface, so `*` alone admits it. */
static long long mdk_confine_host(long long host, long long grant) {
  if (!mdk_file_bounded(grant, MDK_BOUND_NET)) return 0;
  const char *name =
      mdk_host_normal((const char *)host + 24, (size_t)((const long long *)host)[1], 1);
  long long refused = 0;
  if (grant != mdk_nil() && !mdk_program_admits(mdk_bound_forms(MDK_BOUND_NET, grant), 0, name))
    refused = grant;
  for (struct mdk_file_bound *b = mdk_file_bounds; !refused && b; b = b->parent)
    if (b->kind == MDK_BOUND_NET && !mdk_program_admits(b->fixed, 0, name)) refused = b->grant;
  if (!refused) return 0;
  mdk_performed_line("refused\n", 8);
  long long named = name[0] ? host : mdk_str_cstr("the empty host");
  return mdk_err_token("ENOTCAPABLE", mdk_refusal(named, refused, 1));
}

/* An Err text read from the host begins with a token: "TOKEN: message".  The
 * token is a POSIX errno symbol, an EAI_* getaddrinfo code, ENOTCAPABLE for a
 * refusal by the granted authority, or EUNKNOWN where no portable name exists.
 * Aliased values (EWOULDBLOCK, EOPNOTSUPP, EDEADLOCK) take the first name, and
 * every case is guarded so the table builds where a symbol is absent. */
#define MDK_ERRNO_NAME(sym) case sym: return #sym;
static const char *mdk_errno_name(int e) {
  switch (e) {
#ifdef E2BIG
    MDK_ERRNO_NAME(E2BIG)
#endif
#ifdef EACCES
    MDK_ERRNO_NAME(EACCES)
#endif
#ifdef EADDRINUSE
    MDK_ERRNO_NAME(EADDRINUSE)
#endif
#ifdef EADDRNOTAVAIL
    MDK_ERRNO_NAME(EADDRNOTAVAIL)
#endif
#ifdef EAFNOSUPPORT
    MDK_ERRNO_NAME(EAFNOSUPPORT)
#endif
#ifdef EAGAIN
    MDK_ERRNO_NAME(EAGAIN)
#endif
#if defined(EWOULDBLOCK) && (!defined(EAGAIN) || EWOULDBLOCK != EAGAIN)
    MDK_ERRNO_NAME(EWOULDBLOCK)
#endif
#ifdef EALREADY
    MDK_ERRNO_NAME(EALREADY)
#endif
#ifdef EBADF
    MDK_ERRNO_NAME(EBADF)
#endif
#ifdef EBADMSG
    MDK_ERRNO_NAME(EBADMSG)
#endif
#ifdef EBUSY
    MDK_ERRNO_NAME(EBUSY)
#endif
#ifdef ECANCELED
    MDK_ERRNO_NAME(ECANCELED)
#endif
#ifdef ECHILD
    MDK_ERRNO_NAME(ECHILD)
#endif
#ifdef ECONNABORTED
    MDK_ERRNO_NAME(ECONNABORTED)
#endif
#ifdef ECONNREFUSED
    MDK_ERRNO_NAME(ECONNREFUSED)
#endif
#ifdef ECONNRESET
    MDK_ERRNO_NAME(ECONNRESET)
#endif
#ifdef EDEADLK
    MDK_ERRNO_NAME(EDEADLK)
#endif
#if defined(EDEADLOCK) && (!defined(EDEADLK) || EDEADLOCK != EDEADLK)
    MDK_ERRNO_NAME(EDEADLOCK)
#endif
#ifdef EDESTADDRREQ
    MDK_ERRNO_NAME(EDESTADDRREQ)
#endif
#ifdef EDOM
    MDK_ERRNO_NAME(EDOM)
#endif
#ifdef EDQUOT
    MDK_ERRNO_NAME(EDQUOT)
#endif
#ifdef EEXIST
    MDK_ERRNO_NAME(EEXIST)
#endif
#ifdef EFAULT
    MDK_ERRNO_NAME(EFAULT)
#endif
#ifdef EFBIG
    MDK_ERRNO_NAME(EFBIG)
#endif
#ifdef EHOSTDOWN
    MDK_ERRNO_NAME(EHOSTDOWN)
#endif
#ifdef EHOSTUNREACH
    MDK_ERRNO_NAME(EHOSTUNREACH)
#endif
#ifdef EIDRM
    MDK_ERRNO_NAME(EIDRM)
#endif
#ifdef EILSEQ
    MDK_ERRNO_NAME(EILSEQ)
#endif
#ifdef EINPROGRESS
    MDK_ERRNO_NAME(EINPROGRESS)
#endif
#ifdef EINTR
    MDK_ERRNO_NAME(EINTR)
#endif
#ifdef EINVAL
    MDK_ERRNO_NAME(EINVAL)
#endif
#ifdef EIO
    MDK_ERRNO_NAME(EIO)
#endif
#ifdef EISCONN
    MDK_ERRNO_NAME(EISCONN)
#endif
#ifdef EISDIR
    MDK_ERRNO_NAME(EISDIR)
#endif
#ifdef ELOOP
    MDK_ERRNO_NAME(ELOOP)
#endif
#ifdef EMFILE
    MDK_ERRNO_NAME(EMFILE)
#endif
#ifdef EMLINK
    MDK_ERRNO_NAME(EMLINK)
#endif
#ifdef EMSGSIZE
    MDK_ERRNO_NAME(EMSGSIZE)
#endif
#ifdef ENAMETOOLONG
    MDK_ERRNO_NAME(ENAMETOOLONG)
#endif
#ifdef ENETDOWN
    MDK_ERRNO_NAME(ENETDOWN)
#endif
#ifdef ENETRESET
    MDK_ERRNO_NAME(ENETRESET)
#endif
#ifdef ENETUNREACH
    MDK_ERRNO_NAME(ENETUNREACH)
#endif
#ifdef ENFILE
    MDK_ERRNO_NAME(ENFILE)
#endif
#ifdef ENOBUFS
    MDK_ERRNO_NAME(ENOBUFS)
#endif
#ifdef ENODEV
    MDK_ERRNO_NAME(ENODEV)
#endif
#ifdef ENOENT
    MDK_ERRNO_NAME(ENOENT)
#endif
#ifdef ENOEXEC
    MDK_ERRNO_NAME(ENOEXEC)
#endif
#ifdef ENOLCK
    MDK_ERRNO_NAME(ENOLCK)
#endif
#ifdef ENOMEM
    MDK_ERRNO_NAME(ENOMEM)
#endif
#ifdef ENOPROTOOPT
    MDK_ERRNO_NAME(ENOPROTOOPT)
#endif
#ifdef ENOSPC
    MDK_ERRNO_NAME(ENOSPC)
#endif
#ifdef ENOSYS
    MDK_ERRNO_NAME(ENOSYS)
#endif
#ifdef ENOTCONN
    MDK_ERRNO_NAME(ENOTCONN)
#endif
#ifdef ENOTDIR
    MDK_ERRNO_NAME(ENOTDIR)
#endif
#ifdef ENOTEMPTY
    MDK_ERRNO_NAME(ENOTEMPTY)
#endif
#ifdef ENOTSOCK
    MDK_ERRNO_NAME(ENOTSOCK)
#endif
#ifdef ENOTSUP
    MDK_ERRNO_NAME(ENOTSUP)
#endif
#if defined(EOPNOTSUPP) && (!defined(ENOTSUP) || EOPNOTSUPP != ENOTSUP)
    MDK_ERRNO_NAME(EOPNOTSUPP)
#endif
#ifdef ENOTTY
    MDK_ERRNO_NAME(ENOTTY)
#endif
#ifdef ENXIO
    MDK_ERRNO_NAME(ENXIO)
#endif
#ifdef EOVERFLOW
    MDK_ERRNO_NAME(EOVERFLOW)
#endif
#ifdef EPERM
    MDK_ERRNO_NAME(EPERM)
#endif
#ifdef EPIPE
    MDK_ERRNO_NAME(EPIPE)
#endif
#ifdef EPROTO
    MDK_ERRNO_NAME(EPROTO)
#endif
#ifdef EPROTONOSUPPORT
    MDK_ERRNO_NAME(EPROTONOSUPPORT)
#endif
#ifdef EPROTOTYPE
    MDK_ERRNO_NAME(EPROTOTYPE)
#endif
#ifdef ERANGE
    MDK_ERRNO_NAME(ERANGE)
#endif
#ifdef EROFS
    MDK_ERRNO_NAME(EROFS)
#endif
#ifdef ESPIPE
    MDK_ERRNO_NAME(ESPIPE)
#endif
#ifdef ESRCH
    MDK_ERRNO_NAME(ESRCH)
#endif
#ifdef ESTALE
    MDK_ERRNO_NAME(ESTALE)
#endif
#ifdef ETIMEDOUT
    MDK_ERRNO_NAME(ETIMEDOUT)
#endif
#ifdef ETXTBSY
    MDK_ERRNO_NAME(ETXTBSY)
#endif
#ifdef EXDEV
    MDK_ERRNO_NAME(EXDEV)
#endif
    default: return "EUNKNOWN";
  }
}
#undef MDK_ERRNO_NAME

#define MDK_EAI_NAME(sym) case sym: return #sym;
static const char *mdk_gai_name(int g) {
  switch (g) {
#ifdef EAI_ADDRFAMILY
    MDK_EAI_NAME(EAI_ADDRFAMILY)
#endif
#ifdef EAI_AGAIN
    MDK_EAI_NAME(EAI_AGAIN)
#endif
#ifdef EAI_BADFLAGS
    MDK_EAI_NAME(EAI_BADFLAGS)
#endif
#ifdef EAI_FAIL
    MDK_EAI_NAME(EAI_FAIL)
#endif
#ifdef EAI_FAMILY
    MDK_EAI_NAME(EAI_FAMILY)
#endif
#ifdef EAI_MEMORY
    MDK_EAI_NAME(EAI_MEMORY)
#endif
#ifdef EAI_NODATA
    MDK_EAI_NAME(EAI_NODATA)
#endif
#ifdef EAI_NONAME
    MDK_EAI_NAME(EAI_NONAME)
#endif
#ifdef EAI_OVERFLOW
    MDK_EAI_NAME(EAI_OVERFLOW)
#endif
#ifdef EAI_SERVICE
    MDK_EAI_NAME(EAI_SERVICE)
#endif
#ifdef EAI_SOCKTYPE
    MDK_EAI_NAME(EAI_SOCKTYPE)
#endif
    default: return "EUNKNOWN";
  }
}
#undef MDK_EAI_NAME

/* Err "TOKEN: message" from a message already held as a String cell. */
static long long mdk_err_token(const char *token, long long message) {
  long long head = mdk_string_append(mdk_str_cstr(token), mdk_str_cstr(": "));
  return mdk_err(mdk_string_append(head, message));
}

/* Err "TOKEN: strerror(e)".  The caller passes the errno value it saved. */
static long long mdk_err_errno(int e) {
  const char *token = mdk_errno_name(e);
  return mdk_err_token(token, mdk_str_cstr(strerror(e)));
}

/* Err "TOKEN: path: strerror(e)" for an operation that failed on the file system
 * entry `path` (a String cell).  The token stays first, so a program that
 * branches on it reads the same token as for mdk_err_errno. */
static long long mdk_err_errno_path(int e, long long path) {
  long long head = mdk_string_append(mdk_str_cstr(mdk_errno_name(e)),
                                     mdk_str_cstr(": "));
  head = mdk_string_append(head, path);
  head = mdk_string_append(head, mdk_str_cstr(": "));
  return mdk_err(mdk_string_append(head, mdk_str_cstr(strerror(e))));
}

/* A failed getaddrinfo: EAI_SYSTEM reports the errno it left behind. */
static long long mdk_err_gai(int gai) {
#ifdef EAI_SYSTEM
  if (gai == EAI_SYSTEM) return mdk_err_errno(errno);
#endif
  return mdk_err_token(mdk_gai_name(gai), mdk_str_cstr(gai_strerror(gai)));
}

/* A name holding a NUL (a path, a host, a program, an argument, a variable)
 * is one string to the checker, which judged the whole of it, and another to
 * the system call, which stops at the NUL.  So every extern that hands the host
 * a name refuses one holding a NUL before it judges a grant or makes the call,
 * and the performed log says that the call it last named was refused. */
static int mdk_name_has_nul(long long name) {
  long long length = ((const long long *)name)[1];
  if (length >= 0 && !memchr((const char *)name + 24, 0, (size_t)length)) return 0;
  mdk_performed_line("refused\n", 8);
  return 1;
}

/* What judging an open file by its own path found. */
enum mdk_held_verdict {
  MDK_HELD_ADMITTED,
  MDK_HELD_OUTSIDE, /* the authority does not admit where the file is */
  MDK_HELD_MOVED,   /* the name stopped leading to the file while it was opened */
  MDK_HELD_FAILED   /* the system call that failed is in errno */
};

/* Whether `path`, walked from the root with no link followed, reaches the
 * file `held` describes.  openat2 answers that in one call.  Where it cannot
 * be asked (a kernel before 5.6, a system call filter, no descriptor left),
 * the path must be its own canonical form and name the file, which says the
 * same with the links read one at a time. */
#ifdef __linux__
static int mdk_path_is_file(const char *path, const struct stat *held) {
  struct stat named;
#if defined(SYS_openat2) && defined(MDK_HAVE_OPENAT2)
  struct open_how how = {.flags = O_PATH | O_CLOEXEC | O_NOFOLLOW,
                         .resolve = RESOLVE_NO_SYMLINKS | RESOLVE_NO_MAGICLINKS};
  int at = (int)syscall(SYS_openat2, AT_FDCWD, path, &how, sizeof how);
  if (at >= 0) {
    int same = fstat(at, &named) == 0 && named.st_dev == held->st_dev
               && named.st_ino == held->st_ino;
    close(at);
    return same;
  }
  if (errno == ELOOP || errno == ENOENT || errno == ENOTDIR) return 0;
#endif
  char real[PATH_MAX];
  return mdk_realpath(path, real) && strcmp(real, path) == 0 && lstat(path, &named) == 0
         && named.st_dev == held->st_dev && named.st_ino == held->st_ino;
}
#endif

/* The path of the file `fd` holds, into `out` (PATH_MAX bytes): where the
 * kernel says the open file is, with no name looked up again.  The text is
 * believed only when it leads back to the file with no link on the way: a
 * file reached through another process's root has a path that means another
 * file here, and one whose name was removed or replaced has none.
 * 1 with the path; 0 when the system gives no path for a descriptor (no
 * /proc, or a file with no place in the file system, such as a pipe); -1
 * when it gives one that does not lead to the file. */
static int mdk_descriptor_path(int fd, const struct stat *held, char *out) {
#ifdef __linux__
  char link[40];
  snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
  ssize_t n = readlink(link, out, PATH_MAX - 1);
  if (n <= 0 || n >= PATH_MAX - 1 || out[0] != '/') return 0;
  out[n] = '\0';
  return mdk_path_is_file(out, held) ? 1 : -1;
#else
  (void)fd; (void)held; (void)out;
  return 0;
#endif
}

/* The outermost authority that does not admit the canonical path, or 0 when
 * the call's grant and every bound in force of the kind do. */
static long long mdk_held_refusing(const char *canonical, long long grant, int writing,
                                   int entry) {
  long long refusing = mdk_grant_admits(grant, canonical, entry) ? 0 : grant;
  for (struct mdk_file_bound *b = mdk_file_bounds; b; b = b->parent)
    if (b->kind == writing && !mdk_file_bound_admits(b, canonical, entry)) refusing = b->grant;
  return refusing;
}

/* Judges the file `fd` holds, which the name `name` opened, by the authority
 * that admitted the name.  A name is judged before it is opened, and what it
 * leads to can change before the open; the file a descriptor holds cannot.
 * `canonical` (PATH_MAX bytes) gets the file's path and `*refusing` the
 * authority that does not admit it.  Where the system gives no path for a
 * descriptor, the name is read again and must still lead to the file held,
 * which a name changed twice can pass. */
static enum mdk_held_verdict mdk_descriptor_place(int fd, const char *name, char *canonical);
static enum mdk_held_verdict mdk_descriptor_judged(int fd, const char *name, long long grant,
                                                   int writing, char *canonical,
                                                   long long *refusing) {
  enum mdk_held_verdict placed = mdk_descriptor_place(fd, name, canonical);
  if (placed != MDK_HELD_ADMITTED) return placed;
  *refusing = mdk_held_refusing(canonical, grant, writing, 0);
  return *refusing ? MDK_HELD_OUTSIDE : MDK_HELD_ADMITTED;
}

/* Where the file `fd` holds is, into `canonical`: MDK_HELD_ADMITTED with the
 * path, and never MDK_HELD_OUTSIDE. */
static enum mdk_held_verdict mdk_descriptor_place(int fd, const char *name, char *canonical) {
  struct stat held, named;
  if (fstat(fd, &held) < 0) return MDK_HELD_FAILED;
  int pathed = mdk_descriptor_path(fd, &held, canonical);
  if (pathed < 0) {
    /* The name of a descriptor this process holds on a file that has no
     * name any more, `/dev/stdin` with such a file on it, is that file. */
    if (!mdk_canon_fd_link(name, canonical) || stat(canonical, &named) < 0
        || held.st_dev != named.st_dev || held.st_ino != named.st_ino)
      return MDK_HELD_MOVED;
    return MDK_HELD_ADMITTED;
  }
  if (!pathed) {
    errno = 0;
    if (!mdk_canon_path(name, 0, canonical) || stat(canonical, &named) < 0) {
      if (!errno) errno = EIO;
      return MDK_HELD_FAILED;
    }
    if (held.st_dev != named.st_dev || held.st_ino != named.st_ino) return MDK_HELD_MOVED;
  }
  return MDK_HELD_ADMITTED;
}

static void mdk_held_refusal(enum mdk_held_verdict verdict, long long path,
                             long long refusing, int entry, long long *refused);

/* open(2) for a primitive that reads or writes the file `path` names, a path
 * mdk_text_special names that mdk_confine_canonical admitted by its name.  With
 * a grant or a bound in force the file
 * is opened without O_TRUNC, judged by `mdk_descriptor_judged`, and cut to
 * nothing only then, so a name that came to lead elsewhere after it was
 * judged has nothing read from it and nothing written to it.  A file that
 * was renamed over or removed while it was opened is opened again, as if the
 * call had come a moment later.  -1 on failure: `*refused` holds the refusal
 * when the authority does not admit the file, and errno the reason
 * otherwise.  A file O_CREAT made at such a name stays, empty. */
static int mdk_open_held(long long path, long long grant, int writing, int flags,
                         mode_t mode, long long *refused) {
  const char *p = (const char *)path + 24;
#ifdef O_CLOEXEC
  flags |= O_CLOEXEC;
#endif
  if (!mdk_file_bounded(grant, writing)) return open(p, flags, mode);
  int cut = flags & O_TRUNC;
  int attempts = 4;
  enum mdk_held_verdict verdict = MDK_HELD_MOVED;
  char canonical[PATH_MAX];
  long long refusing = 0;
  int error = 0;
  while (verdict == MDK_HELD_MOVED && attempts-- > 0) {
    int fd = open(p, flags & ~cut, mode);
    if (fd < 0) return -1;
    struct stat held;
    verdict = mdk_descriptor_judged(fd, p, grant, writing, canonical, &refusing);
    if (verdict == MDK_HELD_ADMITTED && cut && fstat(fd, &held) == 0
        && S_ISREG(held.st_mode) && ftruncate(fd, 0) < 0)
      verdict = MDK_HELD_FAILED;
    if (verdict == MDK_HELD_ADMITTED) return fd;
    error = errno;
    close(fd);
  }
  mdk_held_refusal(verdict, path, refusing, 0, refused);
  errno = error;
  return -1;
}

/* The place a primitive that reads or writes a file's contents, or lists a
 * directory, was judged to act at. */
struct mdk_taken_place {
  enum mdk_judged how;
  struct mdk_place place;
};

/* The log's line for a call that is not made because its walk failed; errno is
 * kept. */
static void mdk_walk_unmade(void) {
  int kept = errno;
  mdk_performed_line("refused\n", 8);
  errno = kept;
}

/* Judges the call, as one on an entry when `entry`, and keeps its place.  0,
 * or -1 with `*refused` the refusal when an authority does not admit the
 * path, and errno the reason otherwise.  The path's length is not asked
 * about: mdk_place_take_as does that. */
static int mdk_place_take_unmeasured(long long path, long long grant, int entry, int writing,
                                     struct mdk_taken_place *taken, long long *refused) {
  taken->how = mdk_judge(path, grant, entry, writing, &taken->place, refused);
  if (taken->how == MDK_JUDGED_CANONICAL) {
    *refused = mdk_confine_canonical(path, grant, entry, writing);
    if (*refused) taken->how = MDK_JUDGED_REFUSED;
  }
  if (taken->how == MDK_JUDGED_FAILED) mdk_walk_unmade();
  return taken->how == MDK_JUDGED_REFUSED || taken->how == MDK_JUDGED_FAILED ? -1 : 0;
}

/* mdk_place_take_unmeasured, and then the question of the path's length. */
static int mdk_place_take_as(long long path, long long grant, int entry, int writing,
                             struct mdk_taken_place *taken, long long *refused) {
  if (mdk_place_take_unmeasured(path, grant, entry, writing, taken, refused) < 0) return -1;
  if (taken->how == MDK_JUDGED_PLACED && mdk_place_unread(path, &taken->place)) {
    taken->how = MDK_JUDGED_FAILED;
    return -1;
  }
  return 0;
}

static int mdk_place_take(long long path, long long grant, int writing,
                          struct mdk_taken_place *taken, long long *refused) {
  return mdk_place_take_as(path, grant, 0, writing, taken, refused);
}

static int mdk_place_open_at(const struct mdk_taken_place *taken, const char *text, int flags,
                             mode_t mode);
static void mdk_place_moved(long long path, long long *refused);

/* open(2) at a place taken: the last name in the directory held, with no
 * link followed, so nothing is created, cut or read anywhere else.  A name
 * the walk read as no link and the open finds to be one changed in between,
 * and is refused.  -1 on failure, as mdk_place_take. */
static int mdk_place_open(const struct mdk_taken_place *taken, long long path, long long grant,
                          int writing, int flags, mode_t mode, long long *refused) {
  if (taken->how == MDK_JUDGED_CANONICAL)
    return mdk_open_held(path, grant, writing, flags, mode, refused);
  int fd = mdk_place_open_at(taken, (const char *)path + 24, flags, mode);
  if (fd < 0 && taken->how == MDK_JUDGED_PLACED) mdk_place_moved(path, refused);
  return fd;
}

/* The refusal of an open that mdk_place_open_at failed at a place taken,
 * when errno says the name had become a link. */
static void mdk_place_moved(long long path, long long *refused) {
  if (errno != ELOOP && errno != EMLINK) return;
  int kept = errno;
  mdk_held_refusal(MDK_HELD_MOVED, path, 0, 0, refused);
  errno = kept;
}

/* The system calls of mdk_place_open at a place judged plain or placed, with
 * the path's bytes in `text`.  They read no authority, allocate nothing and
 * build no value, so a thread of the pool may make them.  -1 with errno on
 * failure. */
static int mdk_place_open_at(const struct mdk_taken_place *taken, const char *text, int flags,
                             mode_t mode) {
#ifdef O_CLOEXEC
  flags |= O_CLOEXEC;
#endif
  if (taken->how == MDK_JUDGED_PLAIN) return open(text, flags, mode);
  const struct mdk_place *place = &taken->place;
  const char *name = place->name[0] ? place->name : ".";
  int creating = 0;
  flags |= O_NOFOLLOW;
  if (place->as_dir) {
    /* A path that names a directory is opened as one and never made: beside
     * O_DIRECTORY, O_CREAT is EINVAL, and a kernel before 6.4 made a regular
     * file and then failed.  Where nothing is there, or a file is, the
     * system's answer to making a file by a path that ends in `/` is
     * EISDIR; one that ends in `.` gets the answer the lookup gives. */
    creating = place->as_dir == 1 && (flags & O_CREAT);
    flags = (flags & ~(O_CREAT | O_EXCL | O_TRUNC)) | O_DIRECTORY;
  }
  int fd = openat(place->dir, name, flags, mode);
  if (fd < 0 && (flags & O_DIRECTORY) && errno == ENOTDIR) {
    /* Linux says ENOTDIR of a link where a directory is asked for. */
    struct stat st;
    errno = fstatat(place->dir, name, &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISLNK(st.st_mode)
                ? ELOOP : ENOTDIR;
  }
  if (fd < 0 && creating && (errno == ENOENT || errno == ENOTDIR)) errno = EISDIR;
  return fd;
}

static void mdk_place_release(struct mdk_taken_place *taken) {
  if (taken->how == MDK_JUDGED_PLACED) mdk_place_drop(&taken->place);
}

/* One open at the place the call is judged to act at. */
static int mdk_open_placed(long long path, long long grant, int writing, int flags,
                           mode_t mode, long long *refused) {
  struct mdk_taken_place taken;
  if (mdk_place_take(path, grant, writing, &taken, refused) < 0) return -1;
  int fd = mdk_place_open(&taken, path, grant, writing, flags, mode, refused);
  mdk_place_release(&taken);
  return fd;
}

/* `fd` from mdk_open_placed, or the Err of its failure returned to the
 * caller. */
#define MDK_OPEN_PLACED(fd, path, grant, writing, flags, mode)                  \
  if (mdk_name_has_nul(path)) return mdk_err_errno(EINVAL);                     \
  long long placed_refused_ = 0;                                                \
  int fd = mdk_open_placed((path), (grant), (writing), (flags), (mode), &placed_refused_); \
  if (fd < 0)                                                                   \
    return placed_refused_ ? mdk_err_token("ENOTCAPABLE", placed_refused_)      \
                           : mdk_err_errno_path(errno, (path))

/* What a refused hold says, into `*refused`: that the path is outside the
 * authority, or that the name did not stay put while the file, or for an
 * `entry` its directory, was opened.  What was opened is somewhere the
 * authority does not admit, and the refusal names the path as the program
 * wrote it and never that place. */
static void mdk_held_refusal(enum mdk_held_verdict verdict, long long path,
                             long long refusing, int entry, long long *refused) {
  if (verdict == MDK_HELD_FAILED) return;
  mdk_performed_line("refused\n", 8);
  *refused = verdict == MDK_HELD_OUTSIDE
                 ? mdk_refusal(path, refusing, 1)
                 : mdk_string_append(path, mdk_str_cstr(
                       entry ? " is in a directory that did not stay one directory while it"
                               " was opened, so the granted authority cannot admit it"
                             : " did not stay one file while it was opened, so the granted"
                               " authority cannot admit it"));
}

/* How a path spells its last name, which is what the system reads to decide
 * whether a call on the path is one on an entry.  Its trailing `/` aside, a
 * path ends in a name, in `.` or in `..`, or has no component at all. */
enum mdk_spelt {
  MDK_SPELT_NAME,   /* a name ends the path: the call is on that entry */
  MDK_SPELT_SLASH,  /* a name and then only `/`: that entry, which must be a directory */
  MDK_SPELT_DOT,    /* `.` is last: the directory the path leads to, by itself */
  MDK_SPELT_DOTDOT, /* `..` is last: the same */
  MDK_SPELT_ROOT    /* no component: `/`, or no text */
};

/* `*stem` gets the length of `p` without its trailing `/`. */
static enum mdk_spelt mdk_path_spelt(const char *p, size_t *stem) {
  const char *end = p + strlen(p), *last = end;
  while (last > p && last[-1] == '/') last--;
  *stem = (size_t)(last - p);
  if (last == p) return MDK_SPELT_ROOT;
  const char *leaf = last;
  while (leaf > p && leaf[-1] != '/') leaf--;
  size_t n = (size_t)(last - leaf);
  if (n == 1 && leaf[0] == '.') return MDK_SPELT_DOT;
  if (n == 2 && leaf[0] == '.' && leaf[1] == '.') return MDK_SPELT_DOTDOT;
  return last == end ? MDK_SPELT_NAME : MDK_SPELT_SLASH;
}

/* Whether the system resolves the last name of `p`, links included, when it
 * looks the path up: any spelling but a name at the end.  A primitive that
 * inspects an entry, or sets its mode, then acts on what the path leads to
 * (mdk_place_object). */
static int mdk_path_resolves_last(const char *p) {
  size_t stem;
  return mdk_path_spelt(p, &stem) != MDK_SPELT_NAME;
}

/* An entry a primitive makes, removes, moves or inspects, as the name its
 * call is made on (`leaf`) in a directory (`dir`): unlinkat, mkdirat,
 * renameat and the like.
 *
 * A call an authority holds to a place is made on one name in the directory
 * the walk holds, and the system is handed no `/` to read: `leaf` is the
 * entry's name, or `.` for a directory by itself, and `spelt` is how the path
 * spelt it.  What the system would have read off the spelling, the primitive
 * answers for.
 *
 * A call nothing holds to a place is made by its path as written: `dir` is
 * AT_FDCWD, `leaf` the path and `spelt` MDK_SPELT_NAME, since the system
 * reads the spelling itself.  So it is after mdk_entry_hold, whose `leaf`
 * keeps the slashes written after the name. */
struct mdk_entry_at {
  int dir;
  const char *leaf;
  enum mdk_spelt spelt;
  int placed; /* the walk gave a place, whether or not the call could then be made there */
  int leads_to_dir; /* a path that ends in `/` after a name: a directory is what it leads to */
  char name[NAME_MAX + 1];
};

/* Holds the directory of the entry `path` names, for a path its canonical
 * form judges (mdk_text_special) and that form admitted: the directory is
 * opened by name, its own path read from the descriptor, and the entry
 * judged there.  The call's own grant is resolved anew for that, as it was
 * for the name: a grant names what its elements lead to when the call is
 * made, and what keeps an element naming one place is a bound around the
 * call, whose forms were fixed when it was entered.  0 with `at` set; -1 on
 * failure, with `*refused` the refusal when the authority does not admit
 * where the entry is, and errno the reason otherwise.
 *
 * A path whose last name is `.` or `..`, or that has none, is left to the
 * path as written, and so is every path on a system that cannot hold a
 * directory without reading it. */
static int mdk_entry_hold(long long path, long long grant, int writing,
                          struct mdk_entry_at *at, long long *refused) {
  const char *p = (const char *)path + 24;
  at->dir = AT_FDCWD;
  at->leaf = p;
  at->spelt = MDK_SPELT_NAME;
#ifdef O_PATH
  if (!mdk_file_bounded(grant, writing)) return 0;
  const char *end = p + strlen(p);
  while (end > p && end[-1] == '/') end--;
  const char *leaf = end;
  while (leaf > p && leaf[-1] != '/') leaf--;
  size_t named = (size_t)(end - leaf);
  if (named == 0 || (named == 1 && leaf[0] == '.')
      || (named == 2 && leaf[0] == '.' && leaf[1] == '.'))
    return 0;
  char above[PATH_MAX], canonical[PATH_MAX], name[NAME_MAX + 1];
  size_t n = (size_t)(leaf - p);
  if (n >= sizeof above || named >= sizeof name) {
    errno = ENAMETOOLONG;
    return -1;
  }
  memcpy(above, p, n);
  while (n > 1 && above[n - 1] == '/') n--;
  above[n] = '\0';
  if (n == 0) strcpy(above, ".");
  memcpy(name, leaf, named);
  name[named] = '\0';
  enum mdk_held_verdict verdict = MDK_HELD_MOVED;
  long long refusing = 0;
  int error = 0;
  for (int attempts = 4; verdict == MDK_HELD_MOVED && attempts > 0; attempts--) {
    int fd = open(above, O_PATH | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return -1;
    verdict = mdk_descriptor_place(fd, above, canonical);
    if (verdict == MDK_HELD_ADMITTED && !mdk_path_append(canonical, name)) {
      errno = ENAMETOOLONG;
      verdict = MDK_HELD_FAILED;
    }
    if (verdict == MDK_HELD_ADMITTED) {
      refusing = mdk_held_refusing(canonical, grant, writing, 1);
      if (!refusing) {
        at->dir = fd;
        at->leaf = leaf;
        return 0;
      }
      verdict = MDK_HELD_OUTSIDE;
    }
    error = errno;
    close(fd);
  }
  mdk_held_refusal(verdict, path, refusing, 1, refused);
  errno = error;
  return -1;
#else
  (void)grant; (void)writing; (void)refused;
  return 0;
#endif
}

/* Judges a call on an entry and takes the entry at its place.
 *
 * A path that ends in a name is judged as an entry, and the entry is that
 * name in the directory the walk held.
 *
 * One that ends in `/` after a name is judged twice.  As written it is
 * judged by what it leads to, which is where a system that follows a link
 * before a `/` would act.  The call itself is on the entry, as Linux makes
 * it, so the path without its `/` is judged as an entry too, and the entry
 * is taken there.  A first judging that fails is the call's failure: the
 * walk giving up on a link does not show that the system would.
 *
 * Any other names a directory by itself: it is judged by what it leads to,
 * that directory is held, and the call is made on `.` in it.
 *
 * 0 with `at` set; -1 on failure, with `*refused` the refusal when an
 * authority does not admit the path, and errno the reason otherwise. */
static int mdk_entry_take(long long path, long long grant, int writing,
                          struct mdk_entry_at *at, long long *refused) {
  const char *p = (const char *)path + 24;
  size_t stem;
  enum mdk_spelt spelt = mdk_path_spelt(p, &stem);
  int names_entry = spelt == MDK_SPELT_NAME || spelt == MDK_SPELT_SLASH;
  struct mdk_place place;
  at->dir = AT_FDCWD;
  at->leaf = p;
  at->spelt = MDK_SPELT_NAME;
  at->placed = 0;
  at->leads_to_dir = 0;
  at->name[0] = '\0';
  enum mdk_judged how = mdk_judge(path, grant, names_entry, writing, &place, refused);
  if (how == MDK_JUDGED_PLACED && spelt == MDK_SPELT_SLASH) {
    /* What the path leads to is looked at where the walk placed it, with
     * no link followed.  The path without its `/` can be longer than the
     * system reads. */
    struct stat led;
    at->leads_to_dir = fstatat(place.dir, place.name[0] ? place.name : ".", &led,
                               AT_SYMLINK_NOFOLLOW) == 0 && S_ISDIR(led.st_mode);
    char *named = (char *)malloc(stem + 1);
    mdk_place_drop(&place);
    if (!named) {
      mdk_performed_line("refused\n", 8);
      errno = ENOMEM;
      return -1;
    }
    memcpy(named, p, stem);
    named[stem] = '\0';
    how = mdk_judge_text(path, named, grant, 1, writing, &place, refused);
    int kept = errno;
    free(named);
    errno = kept;
  }
  switch (how) {
  case MDK_JUDGED_PLAIN: return 0;
  case MDK_JUDGED_PLACED: break;
  case MDK_JUDGED_CANONICAL:
    *refused = mdk_confine_canonical(path, grant, 1, writing);
    return *refused ? -1 : mdk_entry_hold(path, grant, writing, at, refused);
  case MDK_JUDGED_FAILED: mdk_walk_unmade(); return -1;
  case MDK_JUDGED_REFUSED: return -1;
  }
  at->placed = 1;
  if (mdk_place_unread(path, &place)) return -1;
  if (!names_entry && place.name[0]) {
    /* The walk left the directory as a name it read as no link. */
    int dir = mdk_open_dir_at(place.dir, place.name);
    if (dir < 0) {
      int kept = errno;
      if (kept == ELOOP) mdk_held_refusal(MDK_HELD_MOVED, path, 0, 0, refused);
      mdk_place_drop(&place);
      errno = kept;
      return -1;
    }
    close(place.dir);
    place.dir = dir;
    place.name[0] = '\0';
  }
  at->dir = place.dir;
  strcpy(at->name, place.name);
  at->leaf = at->name[0] ? at->name : ".";
  at->spelt = spelt;
  return 0;
}

/* Lets go of a taken entry's directory; errno stays as the call left it. */
static void mdk_entry_release(struct mdk_entry_at *at) {
  if (at->dir == AT_FDCWD) return;
  int kept = errno;
  close(at->dir);
  errno = kept;
}

/* `at` from mdk_entry_take, or the Err of its failure returned to the caller. */
#define MDK_TAKE_ENTRY(at, path, grant, writing)                                \
  struct mdk_entry_at at;                                                       \
  do {                                                                          \
    long long entry_refused_ = 0;                                               \
    if (mdk_name_has_nul(path)) return mdk_err_errno(EINVAL);                   \
    if (mdk_entry_take((path), (grant), (writing), &at, &entry_refused_) < 0)   \
      return entry_refused_ ? mdk_err_token("ENOTCAPABLE", entry_refused_)      \
                            : mdk_err_errno_path(errno, (path));                \
  } while (0)

/* Ok () when the call on a taken entry returned 0, else the Err of its errno;
 * the entry is let go either way. */
static long long mdk_entry_result(struct mdk_entry_at *at, int returned, long long path) {
  mdk_entry_release(at);
  return returned == 0 ? mdk_ok(1) : mdk_err_errno_path(errno, path);
}

/* What is at a taken entry, no link followed. */
static int mdk_entry_look(const struct mdk_entry_at *at, struct stat *st) {
  return fstatat(at->dir, at->leaf, st, AT_SYMLINK_NOFOLLOW);
}

/* Holds the file `path` leads to, links followed, for a path its canonical
 * form judges (mdk_text_special): the file is opened by name without the
 * right to read or write it and judged by its own path, which `canonical`
 * (PATH_MAX bytes) gets.  The descriptor; -2 when nothing is judged or the
 * system has no such open, and the caller uses the name; -1 on failure, as
 * mdk_entry_hold. */
static int mdk_object_hold(long long path, long long grant, int writing, char *canonical,
                           long long *refused) {
#ifdef O_PATH
  const char *p = (const char *)path + 24;
  if (!mdk_file_bounded(grant, writing)) return -2;
  enum mdk_held_verdict verdict = MDK_HELD_MOVED;
  long long refusing = 0;
  int error = 0;
  for (int attempts = 4; verdict == MDK_HELD_MOVED && attempts > 0; attempts--) {
    int fd = open(p, O_PATH | O_CLOEXEC);
    if (fd < 0) return -1;
    verdict = mdk_descriptor_judged(fd, p, grant, writing, canonical, &refusing);
    if (verdict == MDK_HELD_ADMITTED) return fd;
    error = errno;
    close(fd);
  }
  mdk_held_refusal(verdict, path, refusing, 0, refused);
  errno = error;
  return -1;
#else
  (void)path; (void)grant; (void)writing; (void)canonical; (void)refused;
  return -2;
#endif
}

/* The file a path leads to, links followed, for a primitive that reads or
 * changes what the file is and not what it holds: its mode, its times,
 * whether it is there.  It is had in one of three ways:
 *  - `fd`, the file itself, opened without the right to read or write it;
 *  - where the system has no such open, `leaf` in `dir`: the name the walk
 *    read as no link, asked with no link followed, and an empty `leaf` for
 *    the directory `dir` itself;
 *  - `leaf` the path as written and `dir` AT_FDCWD, when nothing holds the
 *    call to a place.
 * `st` is the file's, read as it was taken, in the first two. */
struct mdk_object_at {
  int fd, dir;
  const char *leaf;
  struct stat st;
  char name[NAME_MAX + 1];
};

static void mdk_object_release(struct mdk_object_at *obj) {
  int kept = errno;
  if (obj->fd >= 0) close(obj->fd);
  if (obj->dir != AT_FDCWD) close(obj->dir);
  obj->fd = -1;
  obj->dir = AT_FDCWD;
  errno = kept;
}

/* The file at a place taken (mdk_place_take), which this lets go.  The walk
 * followed the last name, so the place's name was read as no link: a link
 * found there now was put there since, and is refused.  A path that names a
 * directory, by its spelling or by the last link's, must lead to one.  -1 on
 * failure, as mdk_place_take. */
static int mdk_place_object(struct mdk_taken_place *taken, long long path, long long grant,
                            int writing, struct mdk_object_at *obj, long long *refused) {
  obj->fd = -1;
  obj->dir = AT_FDCWD;
  obj->leaf = (const char *)path + 24;
  if (taken->how == MDK_JUDGED_PLAIN) return 0;
  if (taken->how == MDK_JUDGED_CANONICAL) {
    char canonical[PATH_MAX];
    int fd = mdk_object_hold(path, grant, writing, canonical, refused);
    if (fd == -1) return -1;
    if (fd >= 0 && fstat(fd, &obj->st) != 0) {
      int kept = errno;
      close(fd);
      errno = kept;
      return -1;
    }
    if (fd >= 0) obj->fd = fd;
    return 0;
  }
  struct mdk_place *place = &taken->place;
  int as_dir = place->as_dir;
#ifdef O_PATH
  /* A directory by itself is the descriptor the walk holds. */
  int fd = place->dir;
  if (place->name[0]) {
    fd = openat(place->dir, place->name, O_PATH | O_NOFOLLOW | O_CLOEXEC);
    mdk_place_drop(place);
  }
  place->dir = -1;
  if (fd < 0) return -1;
  obj->fd = fd;
  if (fstat(fd, &obj->st) != 0) {
    mdk_object_release(obj);
    return -1;
  }
#else
  int found = place->name[0]
                  ? fstatat(place->dir, place->name, &obj->st, AT_SYMLINK_NOFOLLOW)
                  : fstat(place->dir, &obj->st);
  obj->dir = place->dir;
  place->dir = -1;
  strcpy(obj->name, place->name);
  obj->leaf = obj->name;
  if (found != 0) {
    mdk_object_release(obj);
    return -1;
  }
#endif
  if (S_ISLNK(obj->st.st_mode)) {
    mdk_object_release(obj);
    mdk_held_refusal(MDK_HELD_MOVED, path, 0, 0, refused);
    errno = ELOOP;
    return -1;
  }
  if (as_dir && !S_ISDIR(obj->st.st_mode)) {
    mdk_object_release(obj);
    errno = ENOTDIR;
    return -1;
  }
  return 0;
}

/* Judges a call on what a path leads to and takes the file at its place. */
static int mdk_object_take(long long path, long long grant, int writing,
                           struct mdk_object_at *obj, long long *refused) {
  struct mdk_taken_place taken;
  if (mdk_place_take(path, grant, writing, &taken, refused) < 0) return -1;
  return mdk_place_object(&taken, path, grant, writing, obj, refused);
}

/* `obj` from mdk_object_take, or the Err of its failure returned to the
 * caller. */
#define MDK_TAKE_OBJECT(obj, path, grant, writing)                              \
  struct mdk_object_at obj;                                                     \
  do {                                                                          \
    long long object_refused_ = 0;                                              \
    if (mdk_name_has_nul(path)) return mdk_err_errno(EINVAL);                   \
    if (mdk_object_take((path), (grant), (writing), &obj, &object_refused_) < 0) \
      return object_refused_ ? mdk_err_token("ENOTCAPABLE", object_refused_)    \
                             : mdk_err_errno_path(errno, (path));               \
  } while (0)

/* stat(2) of the file taken, which is let go: by the path when nothing holds
 * the call to a place. */
static int mdk_object_stat(struct mdk_object_at *obj, struct stat *st) {
  if (obj->fd < 0 && obj->dir == AT_FDCWD) return stat(obj->leaf, st);
  *st = obj->st;
  mdk_object_release(obj);
  return 0;
}

/* lstat(2) of the entry `path` names, for a primitive that inspects it: of
 * the name in the directory held, or of what the path leads to when the
 * system resolves its last name.  -1 on failure, as mdk_entry_take. */
static int mdk_entry_lstat(long long path, long long grant, struct stat *st,
                           long long *refused) {
  if (mdk_path_resolves_last((const char *)path + 24)) {
    struct mdk_object_at obj;
    if (mdk_object_take(path, grant, 0, &obj, refused) < 0) return -1;
    return mdk_object_stat(&obj, st);
  }
  struct mdk_entry_at at;
  if (mdk_entry_take(path, grant, 0, &at, refused) < 0) return -1;
  int found = mdk_entry_look(&at, st);
  mdk_entry_release(&at);
  return found;
}

#ifdef O_PATH
/* chmod(2) of what `fd` holds, opened without the right to read or write it,
 * and never of what a link leads to: a link held as itself is ENOTSUP, which
 * is what the system says of one.  The mode is set through the descriptor's
 * own entry, the one way a descriptor opened so takes it; with no /proc that
 * is ENOTSUP too.  The descriptor is let go. */
static int mdk_descriptor_chmod(int fd, mode_t bits) {
  struct stat st;
  char entry[40];
  int set = fstat(fd, &st);
  if (set == 0 && S_ISLNK(st.st_mode)) {
    errno = ENOTSUP;
    set = -1;
  } else if (set == 0) {
    snprintf(entry, sizeof entry, "/proc/self/fd/%d", fd);
    set = chmod(entry, bits);
    if (set != 0 && errno == ENOENT) errno = ENOTSUP;
  }
  int kept = errno;
  close(fd);
  errno = kept;
  return set;
}
#endif

/* The stream of a descriptor a primitive holds; the descriptor is closed when
 * there is none. */
static FILE *mdk_held_stream(int fd, const char *mode) {
  FILE *f = fdopen(fd, mode);
  if (!f) { int saved = errno; close(fd); errno = saved; }
  return f;
}

/* Whether the descriptor a read primitive holds is a directory's. */
static int mdk_held_directory(int fd) {
  struct stat st;
  return fstat(fd, &st) == 0 && S_ISDIR(st.st_mode);
}

/* ── A whole file, read in parts ─────────────────────────────────────────────
 * A read of a whole file is cut where it can wait without limit, so that a
 * thread of the pool can do the waiting ("The pool", below) and the blocking
 * primitive is the same parts run in a row: whatever decides a result is
 * written once.
 *
 *   begin   the program's thread: judges the call and takes its place
 *   open    any thread: opens the file, lets the place go, asks its size
 *   room    the program's thread: allocates the cell the file is read into
 *   fill    any thread: reads to the end of the file, and closes it
 *   land    the program's thread: joins what the cell had no room for
 *
 * and then a builder, on the program's thread, makes the result.  `open` and
 * `fill` read no authority, allocate nothing from the collector and build no
 * value; the only collected memory they touch is the bytes of the cell, which
 * holds no pointer.
 *
 * A directory can be opened for reading, and then reports an absurd size and
 * reads as nothing, so it is refused by what was opened and not by its name,
 * which can lead elsewhere a moment later.  The size a file reports is a
 * first guess and nothing more: a procfs or sysfs file reports 0, a pipe or a
 * terminal has no size, and a regular file can grow while it is read.  A file
 * that is as long as it says is read into a cell of exactly that size, and
 * one that is longer is copied once, when it lands. */
enum mdk_read_kind {
  MDK_READ_TEXT,   /* a String: the bytes are counted as UTF-8 */
  MDK_READ_BLOCK,  /* a ByteBlock */
  MDK_READ_BYTES   /* bytes alone, for a primitive that builds something else of them */
};

enum mdk_read_step { MDK_READ_FINE, MDK_READ_OPEN, MDK_READ_DIRECTORY, MDK_READ_FILL };

struct mdk_read {
  enum mdk_read_kind kind;
  struct mdk_taken_place taken;
  const char *text;          /* the path's bytes, for a place judged plain */
  int fd;                    /* -1 unless the file is open */
  enum mdk_read_step step;   /* the part that failed */
  int failure;               /* and its errno */
  size_t hint;               /* the size the file reported */
  char *cell;                /* the file's bytes begin mdk_read_head(kind) in */
  size_t room, got;          /* what the cell has room for, and what it holds */
  char *tail;                /* malloc'd: what came once the cell was full */
  size_t tail_room, tail_got;
  long long cps;             /* of a String: its code points, or -1 when it is not UTF-8 */
};

static size_t mdk_read_head(enum mdk_read_kind kind) {
  return kind == MDK_READ_TEXT ? 24 : kind == MDK_READ_BLOCK ? 16 : 0;
}

/* The size of a cell that holds `n` bytes of a file: a String ends in a NUL,
 * and a ByteBlock in whole words. */
static long long mdk_read_cell_size(enum mdk_read_kind kind, size_t n) {
  return (long long)(mdk_read_head(kind) +
                     (kind == MDK_READ_BLOCK ? (n + 7) & ~(size_t)7 : n + 1));
}

/* 0, or the Err the primitive answers: the path holds a NUL, an authority
 * refuses it, or the walk to its place failed.  A path mdk_text_special names
 * is judged by what it opens, so it is opened here. */
static long long mdk_read_begin(struct mdk_read *r, enum mdk_read_kind kind, long long path,
                                long long grant) {
  memset(r, 0, sizeof *r);
  r->kind = kind;
  r->fd = -1;
  r->text = (const char *)path + 24;
  if (mdk_name_has_nul(path)) return mdk_err_errno(EINVAL);
  long long refused = 0;
  int failed = mdk_place_take(path, grant, 0, &r->taken, &refused) < 0;
  if (!failed && r->taken.how == MDK_JUDGED_CANONICAL) {
    r->fd = mdk_open_held(path, grant, 0, O_RDONLY, 0, &refused);
    failed = r->fd < 0;
  }
  if (!failed) return 0;
  return refused ? mdk_err_token("ENOTCAPABLE", refused) : mdk_err_errno_path(errno, path);
}

static void mdk_read_open(struct mdk_read *r) {
  if (r->fd < 0) {
    r->fd = mdk_place_open_at(&r->taken, r->text, O_RDONLY, 0);
    if (r->fd < 0) { r->failure = errno; r->step = MDK_READ_OPEN; }
  }
  mdk_place_release(&r->taken);
  if (r->fd < 0) return;
  struct stat st;
  if (fstat(r->fd, &st) != 0) return;
  if (S_ISDIR(st.st_mode)) {
    close(r->fd);
    r->fd = -1;
    r->failure = EISDIR;
    r->step = MDK_READ_DIRECTORY;
  } else if (S_ISREG(st.st_mode) && st.st_size > 0) {
    r->hint = (size_t)st.st_size;
  }
}

/* One byte more than the file says it holds: a file as long as it says
 * leaves it unread, which is how the end is known without a second cell. */
static void mdk_read_room(struct mdk_read *r) {
  r->room = r->hint + 1;
  r->cell = (char *)mdk_alloc_atomic(mdk_read_cell_size(r->kind, r->room));
}

static void mdk_read_fill(struct mdk_read *r) {
  size_t head = mdk_read_head(r->kind);
  for (;;) {
    int in_cell = r->got < r->room;
    if (!in_cell && r->tail_got == r->tail_room) {
      size_t wider = r->tail_room ? 2 * r->tail_room : r->room < 2048 ? 4096 : r->room;
      char *next = (char *)realloc(r->tail, wider);
      if (!next) { r->failure = ENOMEM; r->step = MDK_READ_FILL; break; }
      r->tail = next;
      r->tail_room = wider;
    }
    ssize_t n = in_cell ? read(r->fd, r->cell + head + r->got, r->room - r->got)
                        : read(r->fd, r->tail + r->tail_got, r->tail_room - r->tail_got);
    if (n < 0 && errno == EINTR) continue;
    if (n < 0) { r->failure = errno; r->step = MDK_READ_FILL; break; }
    if (n == 0) break;
    if (in_cell) r->got += (size_t)n;
    else r->tail_got += (size_t)n;
  }
  close(r->fd);
  r->fd = -1;
  if (r->step == MDK_READ_FINE && r->kind == MDK_READ_TEXT && !r->tail_got)
    r->cps = mdk_utf8_valid_count(r->cell + head, r->got);
}

static void mdk_read_land(struct mdk_read *r) {
  if (r->step == MDK_READ_FINE && r->tail_got) {
    size_t head = mdk_read_head(r->kind), all = r->got + r->tail_got;
    char *whole = (char *)mdk_alloc_atomic(mdk_read_cell_size(r->kind, all));
    memcpy(whole + head, r->cell + head, r->got);
    memcpy(whole + head + r->got, r->tail, r->tail_got);
    r->cell = whole;
    r->got = r->room = all;
    if (r->kind == MDK_READ_TEXT) r->cps = mdk_utf8_valid_count(whole + head, all);
  }
  free(r->tail);
  r->tail = NULL;
  r->tail_room = r->tail_got = 0;
}

/* The Err of a read that failed after it began, which names the path.  A name
 * the walk read as no link and the open found to be one changed in between:
 * that open is refused. */
static long long mdk_read_failed(const struct mdk_read *r, long long path) {
  long long refused = 0;
  if (r->step == MDK_READ_OPEN && r->taken.how == MDK_JUDGED_PLACED) {
    errno = r->failure;
    mdk_place_moved(path, &refused);
  }
  return refused ? mdk_err_token("ENOTCAPABLE", refused) : mdk_err_errno_path(r->failure, path);
}

/* The String of a read that landed.  Bytes that are not well-formed UTF-8 are
 * an Err naming the path, never a String: a file is where raw bytes most
 * often come from, and a U+FFFD here would lose data the caller never saw. */
static long long mdk_read_text(struct mdk_read *r, long long path) {
  if (r->step != MDK_READ_FINE) return mdk_read_failed(r, path);
  if (r->cps < 0) {
    static const char msg[] =
      ": not valid UTF-8 (use readFileBytes for raw bytes)";
    return mdk_err_token("EILSEQ", mdk_string_append(
      path, mdk_str_lit(msg, (long long)(sizeof msg - 1))));
  }
  long long *cell = (long long *)r->cell;
  cell[0] = MDK_STR_TAG;
  cell[1] = (long long)r->got;
  cell[2] = r->cps;
  r->cell[24 + r->got] = '\0';
  return mdk_ok((long long)cell);
}

/* The ByteBlock of a read that landed. */
static long long mdk_read_block(struct mdk_read *r, long long path) {
  if (r->step != MDK_READ_FINE) return mdk_read_failed(r, path);
  long long *cell = (long long *)r->cell;
  cell[0] = MDK_BYTEBLOCK_TAG;
  cell[1] = (long long)r->got;
  memset(r->cell + 16 + r->got, 0, (((r->got + 7) & ~(size_t)7) - r->got));
  return mdk_ok((long long)cell);
}

/* The parts in a row, on one thread. */
static void mdk_read_through(struct mdk_read *r) {
  mdk_read_open(r);
  if (r->step != MDK_READ_FINE) return;
  mdk_read_room(r);
  mdk_read_fill(r);
  mdk_read_land(r);
}

/* readFile : String -> Result String String — Ok content / Err msg. */
long long mdk_read_file(long long path, long long grant) {
  mdk_performed_extern("readFile", 1, path);
  struct mdk_read r;
  long long refused = mdk_read_begin(&r, MDK_READ_TEXT, path, grant);
  if (refused) return refused;
  mdk_read_through(&r);
  return mdk_read_text(&r, path);
}

/* hashFile / hashStringHex: a 64-bit word-wide digest rendered as 16 lowercase
 * hex characters.  Wyhash-shaped: each little-endian 8-byte word w folds into
 * the state by a 128-bit multiply, h = lo(x*y) ^ hi(x*y) with x = w ^ K1 and
 * y = h ^ K2; the 0-7 trailing bytes are packed into one zero-padded word, and
 * the total byte length is mixed in last so inputs that differ only by trailing
 * zero bytes differ.  About one instruction per byte; the cell bytes and a
 * file's bytes hash identically, and the digest is not a cryptographic one. */
#define MDK_DG_K1 0xa0761d6478bd642fULL
#define MDK_DG_K2 0xe7037ed1a0b428dbULL
#define MDK_DG_K3 0x8ebc6af09c88c6e3ULL

static inline unsigned long long mdk_dg_mix(unsigned long long x,
                                            unsigned long long y) {
  __uint128_t m = (__uint128_t)x * (__uint128_t)y;
  return (unsigned long long)m ^ (unsigned long long)(m >> 64);
}

/* Folds `n8` whole 8-byte words from `p` into `h`. */
static unsigned long long mdk_dg_words(unsigned long long h,
                                       const unsigned char *p, size_t n8) {
  for (size_t i = 0; i < n8; i++) {
    unsigned long long w;
    memcpy(&w, p + 8 * i, 8);
    h = mdk_dg_mix(w ^ MDK_DG_K1, h ^ MDK_DG_K2);
  }
  return h;
}

/* Folds the `tail_n` (< 8) trailing bytes and the total length, then renders. */
static long long mdk_dg_finish(unsigned long long h, const unsigned char *tail,
                               size_t tail_n, unsigned long long total) {
  unsigned long long w = 0;
  for (size_t i = 0; i < tail_n; i++) w |= (unsigned long long)tail[i] << (8 * i);
  h = mdk_dg_mix(w ^ MDK_DG_K3, h ^ MDK_DG_K2);
  h = mdk_dg_mix(h ^ MDK_DG_K1, total ^ MDK_DG_K3);
  static const char hex[] = "0123456789abcdef";
  char out[16];
  for (int i = 0; i < 16; i++) out[i] = hex[(h >> (60 - 4 * i)) & 15];
  return mdk_str_lit(out, 16);
}

/* hashStringHex : String -> String, over the cell's raw UTF-8 bytes. */
long long mdk_digest_string(long long w) {
  const char *cell = (const char *)w;
  size_t n = (size_t)((const long long *)cell)[1];
  const unsigned char *b = (const unsigned char *)(cell + 24);
  unsigned long long h = mdk_dg_words(MDK_DG_K1, b, n / 8);
  return mdk_dg_finish(h, b + (n & ~(size_t)7), n & 7, (unsigned long long)n);
}

/* hashFile : String -> Result String String.  Streams the file in 64 KiB
 * blocks (a fread of a regular file is short only at end of file), so a large
 * binary is hashed without being held whole.  Same directory guard and error
 * shape as mdk_read_file; bytes are hashed raw, so a non-UTF-8 file is fine. */
long long mdk_hash_file(long long path, long long grant) {
  mdk_performed_extern("hashFile", 1, path);
  MDK_OPEN_PLACED(fd, path, grant, 0, O_RDONLY, 0);
  if (mdk_held_directory(fd)) { close(fd); return mdk_err_errno_path(EISDIR, path); }
  FILE *f = mdk_held_stream(fd, "rb");
  if (!f) return mdk_err_errno_path(errno, path);
  enum { BLK = 65536 };
  unsigned char *buf = (unsigned char *)malloc(BLK);
  if (!buf) { fclose(f); return mdk_err_token("ENOMEM", mdk_str_cstr("out of memory")); }
  unsigned long long h = MDK_DG_K1, total = 0;
  for (;;) {
    size_t got = fread(buf, 1, BLK, f);
    total += got;
    h = mdk_dg_words(h, buf, got / 8);
    if (got < BLK) {
      int bad = ferror(f);
      int bad_errno = errno;
      fclose(f);
      long long r = mdk_dg_finish(h, buf + (got & ~(size_t)7), got & 7, total);
      free(buf);
      if (bad) return mdk_err_errno_path(bad_errno, path);
      return mdk_ok(r);
    }
  }
}

/* readFileBytes : String -> Result String (Array Int) — raw bytes, no decode.
 * Builds an Array cell [len, b0<<1|1, b1<<1|1, ...] of TAGGED int byte values
 * 0..255 (mirrors mdk_array_from_list element tagging).
 * Same directory guard as mdk_read_file — see comment there. */
long long mdk_read_file_bytes(long long path, long long grant) {
  mdk_performed_extern("readFileBytes", 1, path);
  struct mdk_read r;
  long long refused = mdk_read_begin(&r, MDK_READ_BYTES, path, grant);
  if (refused) return refused;
  mdk_read_through(&r);
  if (r.step != MDK_READ_FINE) return mdk_read_failed(&r, path);
  const unsigned char *buf = (const unsigned char *)r.cell;
  long long *cell = (long long *)mdk_alloc(8 * ((long long)r.got + 1));
  cell[0] = (long long)r.got;
  for (size_t i = 0; i < r.got; i++) cell[i + 1] = (((long long)buf[i]) << 1) | 1;
  return mdk_ok((long long)cell);
}

/* Stage all source bytes before opening the destination. This preserves the
 * existing read-before-write contract even when the two paths are aliases. */
long long mdk_copy_file(long long src, long long dst, long long src_grant,
                        long long dst_grant) {
  mdk_performed_extern("copyFileRaw", 2, src, dst);
  if (mdk_name_has_nul(dst)) return mdk_err_errno(EINVAL);
  MDK_OPEN_PLACED(source_fd, src, src_grant, 0, O_RDONLY, 0);
  /* The mode a new destination gets is that of the file read, not of what
   * the name leads to by now. */
  struct stat source_stat;
  int source_known = fstat(source_fd, &source_stat) == 0;
  if (mdk_held_directory(source_fd)) {
    close(source_fd);
    return mdk_err_errno_path(EISDIR, src);
  }
  FILE *source = mdk_held_stream(source_fd, "rb");
  if (!source) return mdk_err_errno_path(errno, src);
  char staging[] = "/tmp/mdk_copy_XXXXXX";
  int scratch = mdk_temp_file(staging, "mdk_copy");
  if (scratch >= 0 && staging[0]) unlink(staging);
  FILE *staged = scratch >= 0 ? fdopen(scratch, "w+b") : NULL;
  if (!staged && scratch >= 0) close(scratch);
  if (!staged) {
    int failure = errno ? errno : EIO;
    fclose(source);
    return mdk_err_errno_path(failure, src);
  }
  unsigned char buffer[65536];
  int failure = 0;
  for (;;) {
    size_t count = fread(buffer, 1, sizeof(buffer), source);
    if (count && fwrite(buffer, 1, count, staged) != count) {
      failure = errno ? errno : EIO;
      break;
    }
    if (count < sizeof(buffer)) {
      if (ferror(source)) failure = errno ? errno : EIO;
      break;
    }
  }
  if (fclose(source) != 0 && !failure) failure = errno ? errno : EIO;
  if (!failure && fflush(staged) != 0) failure = errno ? errno : EIO;
  if (!failure && fseek(staged, 0, SEEK_SET) != 0) failure = errno ? errno : EIO;
  if (failure) {
    fclose(staged);
    return mdk_err_errno_path(failure, src);
  }
  struct mdk_taken_place destination_place;
  long long destination_refused = 0;
  if (mdk_place_take(dst, dst_grant, 1, &destination_place, &destination_refused) < 0) {
    failure = errno;
    fclose(staged);
    return destination_refused ? mdk_err_token("ENOTCAPABLE", destination_refused)
                               : mdk_err_errno_path(failure, dst);
  }
  /* A destination this call creates takes the source's permission bits; one
     that exists keeps its own.  Opening it exclusively first is how the call
     knows which it is, with no window between a look and the open.  A path
     that exists, a link included, is then opened as "wb" opens it. */
  int created = 1;
  int destination_fd = mdk_place_open(&destination_place, dst, dst_grant, 1,
                                      O_WRONLY | O_CREAT | O_EXCL, 0666, &destination_refused);
  if (destination_fd < 0 && !destination_refused && errno == EEXIST) {
    created = 0;
    destination_fd = mdk_place_open(&destination_place, dst, dst_grant, 1,
                                    O_WRONLY | O_CREAT | O_TRUNC, 0666, &destination_refused);
  }
  mdk_place_release(&destination_place);
  if (destination_refused) {
    fclose(staged);
    return mdk_err_token("ENOTCAPABLE", destination_refused);
  }
  FILE *destination = destination_fd < 0 ? NULL : fdopen(destination_fd, "wb");
  if (!destination) {
    failure = errno ? errno : EIO;
    if (destination_fd >= 0) close(destination_fd);
    fclose(staged);
    return mdk_err_errno_path(failure, dst);
  }
  for (;;) {
    size_t count = fread(buffer, 1, sizeof(buffer), staged);
    if (count && fwrite(buffer, 1, count, destination) != count) {
      failure = errno ? errno : EIO;
      break;
    }
    if (count < sizeof(buffer)) {
      if (ferror(staged)) failure = errno ? errno : EIO;
      break;
    }
  }
  if (fclose(staged) != 0 && !failure) failure = errno ? errno : EIO;
  if (!failure && fflush(destination) != 0) failure = errno ? errno : EIO;
  if (!failure && created && source_known &&
      fchmod(destination_fd, source_stat.st_mode & 0777) != 0)
    failure = errno ? errno : EIO;
  if (fclose(destination) != 0 && !failure) failure = errno ? errno : EIO;
  if (failure) return mdk_err_errno_path(failure, dst);
  return mdk_ok(1);
}

/* Bitwise / shift primitives.  Args arrive UNTAGGED (emitter untagInts them)
 * and the result is retagged by the emitter (tagInt: (r<<1)|1, which discards
 * the top bit so bitNot matches OCaml lnot on the 63-bit rep).  shiftRight is
 * LOGICAL: >> on the untagged non-negative 63-bit value == OCaml lsr for the
 * non-negative (binary-decoding) case. */
long long mdk_bit_and(long long a, long long b)    { return a & b; }
long long mdk_bit_or(long long a, long long b)     { return a | b; }
long long mdk_bit_xor(long long a, long long b)    { return a ^ b; }
long long mdk_bit_not(long long a)                 { return ~a; }

/* Int shifts.  An amount of 63 or more shifts every bit out: `shiftLeft` gives
   0 and `shiftRight` gives 0 or, for a negative value, -1 (the sign fills).  A
   negative amount panics, as it does for the U types.  `shiftLeft` discards the
   bits shifted past bit 62 (the retag drops bit 63), so it never traps; the
   unsigned shift keeps C from calling a negative operand's shift undefined.
   `shiftRight` is arithmetic: the vacated bits copy the sign. */
static noreturn void mdk_negative_shift(const char *name, long long k) {
  mdk_flush_run_stdout_on_abort();
  struct mdk_abort_buf a = MDK_ABORT_BUF_INIT;
  mdk_abuf_str(&a, name);
  mdk_abuf_str(&a, ": negative shift ");
  mdk_abuf_int(&a, k);
  mdk_abort_coded(0, "E-PANIC", a.b, 0, 0, 0);
  exit(1);
}
long long mdk_shift_left(long long a, long long b) {
  if (b < 0) mdk_negative_shift("shiftLeft", b);
  return b >= 63 ? 0 : (long long)((unsigned long long)a << b);
}
long long mdk_shift_right(long long a, long long b) {
  if (b < 0) mdk_negative_shift("shiftRight", b);
  return a >> (b >= 63 ? 63 : b);
}

static long long mdk_write_impl(long long path, long long content, long long grant,
                                int append) {
  const char *c = (const char *)content + 24;
  long long cl = ((const long long *)content)[1];
  MDK_OPEN_PLACED(fd, path, grant, 1, O_WRONLY | O_CREAT | (append ? O_APPEND : O_TRUNC), 0666);
  FILE *f = mdk_held_stream(fd, append ? "ab" : "wb");
  if (!f) return mdk_err_errno_path(errno, path);
  int write_errno = 0;
  if (fwrite(c, 1, (size_t)cl, f) != (size_t)cl)
    write_errno = errno ? errno : EIO;
  if (fclose(f) != 0 && write_errno == 0)
    write_errno = errno ? errno : EIO;
  if (write_errno != 0) return mdk_err_errno_path(write_errno, path);
  return mdk_ok(1);  /* Ok () — Unit field, value irrelevant */
}

/* writeFile : String -> String -> Result String Unit — truncating write. */
long long mdk_write_file(long long path, long long content, long long grant) {
  mdk_performed_extern("writeFile", 1, path);
  return mdk_write_impl(path, content, grant, 0);
}
/* appendFile : String -> String -> Result String Unit — append (create if absent). */
long long mdk_append_file(long long path, long long content, long long grant) {
  mdk_performed_extern("appendFile", 1, path);
  return mdk_write_impl(path, content, grant, 1);
}

/* The descriptor of the program's own standard output. While medaka_stdio.c's
 * channel is open, descriptor 1 is standard error and this is its copy. */
int mdk_stdout_fd = STDOUT_FILENO;

/* The checked descriptor is also the write target: pathname replacement after
 * open cannot redirect telemetry onto stdout. Nonregular files are excluded so
 * device aliases and pipes cannot bypass the identity check or block the server. */
long long mdk_append_file_except_stdout(long long path, long long content,
                                       long long grant) {
  mdk_performed_extern("appendFileExceptStdout", 1, path);
  MDK_OPEN_PLACED(fd, path, grant, 1, O_WRONLY | O_CREAT | O_APPEND | O_NONBLOCK, 0666);
  struct stat target, output;
  int failure = 0;
  if (fstat(fd, &target) != 0 || fstat(mdk_stdout_fd, &output) != 0)
    failure = errno ? errno : EIO;
  else if (!S_ISREG(target.st_mode) ||
           (target.st_dev == output.st_dev && target.st_ino == output.st_ino))
    failure = EINVAL;
  const char *bytes = (const char *)content + 24;
  size_t remaining = (size_t)((const long long *)content)[1];
  while (!failure && remaining) {
    ssize_t written = write(fd, bytes, remaining);
    if (written < 0 && errno == EINTR) continue;
    if (written <= 0) {
      failure = errno ? errno : EIO;
      break;
    }
    bytes += written;
    remaining -= (size_t)written;
  }
  if (close(fd) != 0 && !failure) failure = errno ? errno : EIO;
  if (failure) return mdk_err_errno_path(failure, path);
  return mdk_ok(1);
}

/* writeFileBytes : String -> Array Int -> Result String Unit — write raw bytes.
 * arr[0] = length; arr[i+1] = tagged int byte ((byte << 1)|1) for i in 0..len-1.
 * Untag each element: (elem >> 1) & 0xFF.  Byte-clean write counterpart of
 * mdk_read_file_bytes. */
long long mdk_write_file_bytes(long long path, long long arr, long long grant) {
  mdk_performed_extern("writeFileBytes", 1, path);
  const long long *a = (const long long *)arr;
  long long n = a[0];
  MDK_OPEN_PLACED(fd, path, grant, 1, O_WRONLY | O_CREAT | O_TRUNC, 0666);
  FILE *f = mdk_held_stream(fd, "wb");
  if (!f) return mdk_err_errno_path(errno, path);
  int write_errno = 0;
  for (long long i = 0; i < n; i++) {
    unsigned char b = (unsigned char)((a[i + 1] >> 1) & 0xFF);
    if (fputc(b, f) == EOF) {
      write_errno = errno ? errno : EIO;
      break;
    }
  }
  if (fclose(f) != 0 && write_errno == 0)
    write_errno = errno ? errno : EIO;
  if (write_errno != 0) return mdk_err_errno_path(write_errno, path);
  return mdk_ok(1);  /* Ok () — Unit field, value irrelevant */
}

/* writeFileMode : String -> Int -> String -> Result String Unit.
 * Truncating write that leaves the file at exactly `mode`'s permission bits.
 * open(2)'s mode argument applies only when the file is CREATED, and umask
 * narrows it even then; an existing file keeps whatever mode it already had.
 * fchmod on the open descriptor settles both cases, and it runs BEFORE the
 * first byte is written, so the contents never exist at a wider mode. */
long long mdk_write_file_mode(long long path, long long mode_tagged, long long content,
                               long long grant) {
  mdk_performed_extern("writeFileMode", 1, path);
  const char *c = (const char *)content + 24;
  long long cl = ((const long long *)content)[1];
  mode_t mode = (mode_t)((mode_tagged >> 1) & 07777);
  MDK_OPEN_PLACED(fd, path, grant, 1, O_WRONLY | O_CREAT | O_TRUNC, mode);
  if (fchmod(fd, mode) != 0) {
    int saved = errno; close(fd);
    return mdk_err_errno_path(saved, path);
  }
  { long long off = 0;
    while (off < cl) {
      ssize_t w = write(fd, c + off, (size_t)(cl - off));
      if (w < 0) {
        int saved = errno; close(fd);
        return mdk_err_errno_path(saved, path);
      }
      off += (long long)w;
    } }
  if (close(fd) != 0) return mdk_err_errno_path(errno, path);
  return mdk_ok(1);  /* Ok () — Unit field, value irrelevant */
}

/* fileMode : String -> Result String Int — st_mode's permission bits (& 07777),
 * as a tagged Int inside Ok.  stat(2), so a symlink reports its target. */
long long mdk_file_mode(long long path, long long grant) {
  mdk_performed_extern("fileMode", 1, path);
  MDK_TAKE_OBJECT(obj, path, grant, 0);
  struct stat st;
  if (mdk_object_stat(&obj, &st) != 0) return mdk_err_errno_path(errno, path);
  return mdk_ok(((((long long)st.st_mode) & 07777) << 1) | 1);
}

/* A presence that could not be asked: the walk and the file taken need
 * descriptors, and with none left "absent" would be a guess a caller acts on. */
static void mdk_presence_unasked(long long path) {
  if (errno != EMFILE && errno != ENFILE && errno != ENOMEM) return;
  mdk_panic(mdk_string_append(path, mdk_string_append(mdk_str_cstr(": "),
                                                      mdk_str_cstr(strerror(errno)))));
}

static long long path_present(long long path, long long grant, int entry) {
  if (mdk_name_has_nul(path)) return 0;
  long long refused = 0;
  if (entry) {
    struct stat st;
    if (mdk_entry_lstat(path, grant, &st, &refused) == 0) return 1;
  } else {
    struct mdk_object_at obj;
    if (mdk_object_take(path, grant, 0, &obj, &refused) == 0) {
      int by_name = obj.fd < 0 && obj.dir == AT_FDCWD;
      mdk_object_release(&obj);
      return by_name ? access((const char *)path + 24, F_OK) == 0 : 1;
    }
  }
  if (refused) mdk_panic(refused);
  /* Nothing is found by a path the system could not walk. */
  mdk_presence_unasked(path);
  return 0;
}

long long mdk_file_exists(long long path, long long grant) {
  mdk_performed_extern("fileExists", 1, path);
  return path_present(path, grant, 0);
}

long long mdk_path_entry_exists(long long path, long long grant) {
  mdk_performed_extern("pathEntryExists", 1, path);
  return path_present(path, grant, 1);
}

/* canonicalizePath : String -> Result String String — Ok realpath(3) / Err
 * "ERRNO: msg" when realpath fails. */
long long mdk_canonicalize_path(long long path, long long grant) {
  mdk_performed_extern("canonicalizePath", 1, path);
  if (mdk_name_has_nul(path)) return mdk_err_errno(EINVAL);
  /* realpath(3) walks the names itself and the system is asked of the whole
   * path after, so a path longer than the system reads is answered for
   * what it leads to first: the length is asked about last. */
  struct mdk_taken_place taken;
  struct mdk_object_at obj;
  long long unadmitted = 0;
  if (mdk_place_take_unmeasured(path, grant, 0, 0, &taken, &unadmitted) < 0 ||
      mdk_place_object(&taken, path, grant, 0, &obj, &unadmitted) < 0)
    return unadmitted ? mdk_err_token("ENOTCAPABLE", unadmitted)
                      : mdk_err_errno_path(errno, path);
  const char *p = (const char *)path + 24;
  char canonical[PATH_MAX];
  if (obj.fd < 0 && obj.dir == AT_FDCWD) {
    if (mdk_realpath(p, canonical)) return mdk_ok(mdk_str_cstr(canonical));
    return mdk_err_errno_path(errno, path);
  }
  /* The file is there, so what is left to say of a path the system cannot
   * read is its length.  It is said before the file's path is asked for:
   * where the system gives none for a file it holds, the name is read
   * again by the path as written, which it cannot read. */
  if (strlen(p) >= PATH_MAX) {
    mdk_object_release(&obj);
    return mdk_err_errno_path(ENAMETOOLONG, path);
  }
  /* The answer is the path of the file taken, and it is text, so the
   * canonical check judges it: a file that left its bound while the call
   * walked to it has a path outside.  Where the system gives no path for a
   * file it holds, the name is read again and must lead to the file taken.
   * A pipe or a socket is judged by the name of its descriptor, which is no
   * path to answer with. */
  enum mdk_held_verdict verdict = MDK_HELD_ADMITTED;
  long long refusing = 0, refused = 0;
  int placed = 1, failure = 0;
  if (obj.fd >= 0) {
    verdict = mdk_descriptor_judged(obj.fd, p, grant, 0, canonical, &refusing);
    failure = errno;
#ifdef __linux__
    placed = verdict == MDK_HELD_ADMITTED && mdk_path_is_file(canonical, &obj.st);
#endif
  } else {
    struct stat named;
    errno = 0;
    if (!mdk_canon_path(p, 0, canonical) || stat(canonical, &named) < 0) {
      failure = errno ? errno : EIO;
      verdict = MDK_HELD_FAILED;
    } else if (named.st_dev != obj.st.st_dev || named.st_ino != obj.st.st_ino) {
      verdict = MDK_HELD_MOVED;
    } else if ((refusing = mdk_held_refusing(canonical, grant, 0, 0)) != 0) {
      verdict = MDK_HELD_OUTSIDE;
    }
  }
  mdk_object_release(&obj);
  if (verdict == MDK_HELD_FAILED) return mdk_err_errno_path(failure, path);
  if (verdict != MDK_HELD_ADMITTED) {
    mdk_held_refusal(verdict, path, refusing, 0, &refused);
    return mdk_err_token("ENOTCAPABLE", refused);
  }
  return placed ? mdk_ok(mdk_str_cstr(canonical)) : mdk_err_errno_path(ENOENT, path);
}

/* listDir : String -> Result String (List String).
 * OCaml Sys.readdir excludes "." and ".." — skip them for correctness. */
long long mdk_list_dir(long long path, long long grant) {
  mdk_performed_extern("listDir", 1, path);
  MDK_OPEN_PLACED(fd, path, grant, 0, O_RDONLY | O_DIRECTORY | O_NONBLOCK, 0);
  DIR *d = fdopendir(fd);
  if (!d) {
    int saved = errno;
    close(fd);
    return mdk_err_errno_path(saved, path);
  }
  long long acc = mdk_nil(); struct dirent *e;
  while ((e = readdir(d))) {
    if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
    acc = mdk_cons(mdk_str_cstr(e->d_name), acc);
  }
  closedir(d);
  return mdk_ok(acc);
}

/* Create exclusively with private permissions. EEXIST is a retryable collision. */
long long mdk_create_private_entry(long long path, long long directory, long long grant) {
  mdk_performed_extern("createPrivateEntryRaw", 1, path);
  MDK_TAKE_ENTRY(at, path, grant, 1);
  int made = 0;
  if (directory == 3) {
    made = mkdirat(at.dir, at.leaf, 0700) == 0;
  } else if (at.spelt == MDK_SPELT_SLASH) {
    /* A file is made by no path that ends in `/`, whatever is there. */
    errno = EISDIR;
  } else {
    int flags = O_WRONLY | O_CREAT | O_EXCL;
#ifdef O_CLOEXEC
    flags |= O_CLOEXEC;
#endif
    int fd = openat(at.dir, at.leaf, flags, 0600);
    made = fd >= 0;
    if (made && close(fd) != 0) {
      int failure = errno;
      (void)unlinkat(at.dir, at.leaf, 0);
      mdk_entry_release(&at);
      return mdk_err_errno_path(failure, path);
    }
  }
  mdk_entry_release(&at);
  if (made) return mdk_ok(3);
  if (errno == EEXIST) return mdk_ok(1);
  return mdk_err_errno_path(errno, path);
}

/* makeDir : String -> Result String Unit — mkdir 0755. */
long long mdk_make_dir(long long path, long long grant) {
  mdk_performed_extern("makeDir", 1, path);
  MDK_TAKE_ENTRY(at, path, grant, 1);
  return mdk_entry_result(&at, mkdirat(at.dir, at.leaf, 0755), path);
}

/* What unlink(2) says of a directory. */
#ifdef __linux__
#define MDK_UNLINK_DIR EISDIR
#else
#define MDK_UNLINK_DIR EPERM
#endif

/* removeFile : String -> Result String Unit — unlink(2). */
long long mdk_remove_file(long long path, long long grant) {
  mdk_performed_extern("removeFile", 1, path);
  MDK_TAKE_ENTRY(at, path, grant, 1);
  if (at.spelt == MDK_SPELT_SLASH) {
    /* The `/` asks for a directory, and unlink(2) removes none: the answer
     * is the system's for what is there, and the call is never made, so
     * nothing put at the name after the look is removed. */
    struct stat st;
    if (mdk_entry_look(&at, &st) == 0) errno = S_ISDIR(st.st_mode) ? MDK_UNLINK_DIR : ENOTDIR;
    return mdk_entry_result(&at, -1, path);
  }
  return mdk_entry_result(&at, unlinkat(at.dir, at.leaf, 0), path);
}

/* rename(2) old new, for an entry that is a symbolic link (`link` 1) or one
 * that is not (`link` 0).  Moving a link changes what a name resolves to, so
 * it is a separate extern with a label of its own (`FileLink`), and each of the
 * two refuses the other's entries.  A destination that holds a link is
 * replaced like any other entry: that removes a link and moves none. */
static long long mdk_rename_entry(long long oldp, long long newp, long long grant_src,
                                  long long grant_dst, int link) {
  if (mdk_name_has_nul(oldp) || mdk_name_has_nul(newp)) return mdk_err_errno(EINVAL);
  /* Both paths are judged, the source's and then the destination's, before
   * either is answered for.  A path the walk placed and where the call then
   * could not be made (its directory was none, or the path is longer than
   * the system reads) is one the move itself would have failed on, so its
   * answer waits: the source's comes first, and then the destination's
   * after the look at the source, as where nothing holds the call. */
  struct mdk_entry_at from, to;
  long long refused = 0;
  int from_unheld = 0, unheld = 0;
  if (mdk_entry_take(oldp, grant_src, 1, &from, &refused) < 0) {
    if (refused) return mdk_err_token("ENOTCAPABLE", refused);
    if (!from.placed) return mdk_err_errno_path(errno, oldp);
    from_unheld = errno;
  }
  if (mdk_entry_take(newp, grant_dst, 1, &to, &refused) < 0) {
    unheld = !refused && to.placed ? errno : 0;
    if (!unheld) {
      mdk_entry_release(&from);
      return refused ? mdk_err_token("ENOTCAPABLE", refused) : mdk_err_errno_path(errno, newp);
    }
  }
  if (from_unheld) {
    mdk_entry_release(&to);
    return mdk_err_errno_path(from_unheld, oldp);
  }
  /* The source is looked at before the move, to tell a link from another
   * entry, so an absent source is ENOENT whatever else the system would
   * have said first.  A source that names a directory by its spelling leads
   * to no link; one that ends in `/` must be a directory, and so must what
   * is moved to a path that ends in `/`.  Of a link that leads to a
   * directory the system says the first of these last, after its answers
   * for the destination, so that one waits; of anything else that is no
   * directory it says so when the source is looked at. */
  struct stat st;
  long long wrong = 0;
  int slashed = 0;
  if (link && mdk_path_resolves_last((const char *)oldp + 24)) {
    struct mdk_object_at led;
    int found = mdk_object_take(oldp, grant_src, 1, &led, &refused);
    if (found == 0) found = mdk_object_stat(&led, &st);
    wrong = refused ? mdk_err_token("ENOTCAPABLE", refused)
                    : mdk_err_errno_path(found == 0 ? EINVAL : errno, oldp);
  } else if (mdk_entry_look(&from, &st) != 0)
    wrong = mdk_err_errno_path(errno, oldp);
  else if (from.spelt == MDK_SPELT_SLASH && !S_ISDIR(st.st_mode)) {
    if (from.leads_to_dir) slashed = 1;
    else wrong = mdk_err_errno_path(ENOTDIR, oldp);
  } else if (S_ISLNK(st.st_mode) && !link)
    wrong = mdk_err_token("ENOTCAPABLE",
        mdk_string_append(oldp, mdk_str_cstr(" is a symbolic link, which rename does not move; renameLink moves one")));
  else if (!S_ISLNK(st.st_mode) && link)
    wrong = mdk_err_errno_path(EINVAL, oldp);
  else if (to.spelt == MDK_SPELT_SLASH && !S_ISDIR(st.st_mode))
    wrong = mdk_err_errno_path(ENOTDIR, oldp);
  if (!wrong && unheld) wrong = mdk_err_errno_path(unheld, oldp);
  if (!wrong && slashed) {
    /* A destination that names a directory by itself is the system's to
     * answer for first: no move onto `.` is made by any system, so the
     * call below returns that answer and moves nothing. */
    size_t unused;
    enum mdk_spelt onto = mdk_path_spelt((const char *)newp + 24, &unused);
    if (onto == MDK_SPELT_NAME || onto == MDK_SPELT_SLASH)
      wrong = mdk_err_errno_path(ENOTDIR, oldp);
  }
  if (wrong) {
    mdk_entry_release(&to);
    mdk_entry_release(&from);
    return wrong;
  }
  int moved = renameat(from.dir, from.leaf, to.dir, to.leaf);
  mdk_entry_release(&to);
  return mdk_entry_result(&from, moved, oldp);
}

/* rename : String -> String -> Result String Unit — rename(2) old new, for an
 * entry that is not a symbolic link. */
long long mdk_rename(long long oldp, long long newp, long long grant_src,
                     long long grant_dst) {
  mdk_performed_extern("rename", 2, oldp, newp);
  return mdk_rename_entry(oldp, newp, grant_src, grant_dst, 0);
}

/* renameLink : String -> String -> Result String Unit — rename(2) old new, for
 * an entry that is a symbolic link.  The link's text is not read or changed. */
long long mdk_rename_link(long long oldp, long long newp, long long grant_src,
                          long long grant_dst) {
  mdk_performed_extern("renameLink", 2, oldp, newp);
  return mdk_rename_entry(oldp, newp, grant_src, grant_dst, 1);
}

/* removeDir : String -> Result String Unit — rmdir(2); empty dir only. */
long long mdk_remove_dir(long long path, long long grant) {
  mdk_performed_extern("removeDir", 1, path);
  MDK_TAKE_ENTRY(at, path, grant, 1);
  int removed = unlinkat(at.dir, at.leaf, AT_REMOVEDIR);
  /* A directory by itself is removed by no spelling, and the system says
   * which it was given: here it was given `.` each time. */
  if (removed != 0 && errno == EINVAL && at.spelt == MDK_SPELT_DOTDOT) errno = ENOTEMPTY;
  if (removed != 0 && errno == EINVAL && at.spelt == MDK_SPELT_ROOT) errno = EBUSY;
  return mdk_entry_result(&at, removed, path);
}

/* isSymlink : String -> Result String Bool — lstat(2): whether the entry
 * itself is a symbolic link.  A dangling link is Ok True; the path is judged
 * as an entry, so a link's own location is what the grant must admit. */
long long mdk_is_symlink(long long path, long long grant) {
  mdk_performed_extern("isSymlink", 1, path);
  if (mdk_name_has_nul(path)) return mdk_err_errno(EINVAL);
  struct stat st;
  long long refused = 0;
  if (mdk_entry_lstat(path, grant, &st, &refused) != 0)
    return refused ? mdk_err_token("ENOTCAPABLE", refused) : mdk_err_errno_path(errno, path);
  return mdk_ok(S_ISLNK(st.st_mode) ? 3 : 1);  /* Bool: True=3, False=1 */
}

/* chmod(2) of the entry `leaf` in `dir`.  fchmodat with AT_SYMLINK_NOFOLLOW
 * never follows a final link: on Linux it refuses a link (EOPNOTSUPP) and on
 * macOS it changes the link's own mode.  A libc whose fchmodat refuses the
 * flag for every path gets the entry opened as itself and its mode set
 * through the descriptor.  Where no such open exists the refusal stands: a
 * chmod made after a look would follow a link put there in between. */
static int mdk_chmod_at(int dir, const char *leaf, mode_t bits) {
  int set = fchmodat(dir, leaf, bits, AT_SYMLINK_NOFOLLOW);
  int failure = errno;
#if defined(ENOTSUP) && defined(O_PATH)
  if (set != 0 && (failure == ENOTSUP || failure == EOPNOTSUPP)) {
    int fd = openat(dir, leaf, O_PATH | O_NOFOLLOW | O_CLOEXEC);
    if (fd >= 0) {
      set = mdk_descriptor_chmod(fd, bits);
      failure = errno;
    }
  }
#endif
  errno = failure;
  return set;
}

/* chmod(2) of the file taken, which is let go. */
static int mdk_object_chmod(struct mdk_object_at *obj, mode_t bits) {
#ifdef O_PATH
  if (obj->fd >= 0) {
    int fd = obj->fd;
    obj->fd = -1;
    return mdk_descriptor_chmod(fd, bits);
  }
#endif
  int set = obj->dir != AT_FDCWD && !obj->leaf[0] ? fchmod(obj->dir, bits)
                                                  : mdk_chmod_at(obj->dir, obj->leaf, bits);
  mdk_object_release(obj);
  return set;
}

/* setFileMode : String -> Int -> Result String Unit — chmod(2) on the entry
 * itself. */
long long mdk_set_file_mode(long long path, long long mode_tagged, long long grant) {
  mdk_performed_extern("setFileMode", 1, path);
  if (mdk_name_has_nul(path)) return mdk_err_errno(EINVAL);
  long long bits = mode_tagged >> 1, refused = 0;
  int valid = bits >= 0 && bits <= 07777;
  if (mdk_path_resolves_last((const char *)path + 24)) {
    /* The system resolves the last name, so the mode is set on what the
     * path leads to. */
    struct mdk_taken_place taken;
    struct mdk_object_at obj;
    if (mdk_place_take(path, grant, 1, &taken, &refused) < 0)
      return refused ? mdk_err_token("ENOTCAPABLE", refused) : mdk_err_errno_path(errno, path);
    if (!valid) {
      mdk_place_release(&taken);
      return mdk_err_errno_path(EINVAL, path);
    }
    if (mdk_place_object(&taken, path, grant, 1, &obj, &refused) < 0)
      return refused ? mdk_err_token("ENOTCAPABLE", refused) : mdk_err_errno_path(errno, path);
    return mdk_object_chmod(&obj, (mode_t)bits) == 0 ? mdk_ok(1)
                                                     : mdk_err_errno_path(errno, path);
  }
  struct mdk_entry_at at;
  if (mdk_entry_take(path, grant, 1, &at, &refused) < 0)
    return refused ? mdk_err_token("ENOTCAPABLE", refused) : mdk_err_errno_path(errno, path);
  if (!valid) {
    mdk_entry_release(&at);
    return mdk_err_errno_path(EINVAL, path);
  }
  return mdk_entry_result(&at, mdk_chmod_at(at.dir, at.leaf, (mode_t)bits), path);
}

/* makeTempDir : String -> Result String String — mkdtemp(3) under $TMPDIR, or
 * /tmp when it is unset or empty, named `prefix` followed by six random
 * characters, mode 0700.  Ok the absolute path.  A prefix holding a `/` or a
 * NUL is refused, so the directory is always a direct child of the base.  The
 * variable is read with getenv here, as `getEnv` reads it, so the extern
 * carries no `Env` effect: it is where the directory goes, never a value the
 * program receives other than inside the new path. */
long long mdk_make_temp_dir(long long prefix) {
  mdk_performed_extern("makeTempDir", 0);
  if (mdk_name_has_nul(prefix)) return mdk_err_errno(EINVAL);
  const char *pre = (const char *)prefix + 24;
  size_t pre_len = (size_t)((const long long *)prefix)[1];
  if (memchr(pre, '/', pre_len) != NULL) return mdk_err_errno_path(EINVAL, prefix);
  const char *base = getenv("TMPDIR");
  if (base == NULL || *base == '\0') base = "/tmp";
  size_t base_len = strlen(base);
  while (base_len > 1 && base[base_len - 1] == '/') base_len--;
  char cwd[PATH_MAX];
  size_t cwd_len = 0;
  if (base[0] != '/') {
    if (getcwd(cwd, sizeof cwd) == NULL) return mdk_err_errno(errno);
    cwd_len = strlen(cwd);
  }
  size_t cap = cwd_len + base_len + pre_len + 16;
  char *name = (char *)malloc(cap);
  if (!name) mdk_gc_oom(cap);
  size_t at = 0;
  if (cwd_len > 0) {
    memcpy(name, cwd, cwd_len);
    at = cwd_len;
    name[at++] = '/';
  }
  memcpy(name + at, base, base_len);
  at += base_len;
  if (name[at - 1] != '/') name[at++] = '/';
  memcpy(name + at, pre, pre_len);
  at += pre_len;
  memcpy(name + at, "XXXXXX", 7);
  if (mkdtemp(name) == NULL) {
    int failure = errno;
    long long template_path = mdk_str_cstr(name);
    free(name);
    return mdk_err_errno_path(failure, template_path);
  }
  long long made = mdk_str_cstr(name);
  free(name);
  return mdk_ok(made);
}

/* readLink : String -> Result String String — readlink(2): the text the link
 * at the path holds, as stored.  The buffer doubles until the target fits, so
 * a target of any length comes back whole.  The path is judged as an entry. */
long long mdk_read_link(long long path, long long grant) {
  mdk_performed_extern("readLink", 1, path);
  if (mdk_name_has_nul(path)) return mdk_err_errno(EINVAL);
  if (mdk_path_resolves_last((const char *)path + 24)) {
    /* What the system resolves such a path to is no link. */
    struct stat st;
    long long refused = 0;
    if (mdk_entry_lstat(path, grant, &st, &refused) != 0)
      return refused ? mdk_err_token("ENOTCAPABLE", refused) : mdk_err_errno_path(errno, path);
    return mdk_err_errno_path(EINVAL, path);
  }
  MDK_TAKE_ENTRY(at, path, grant, 0);
  size_t cap = 256;
  for (;;) {
    char *buf = (char *)malloc(cap);
    if (!buf) mdk_gc_oom(cap);
    ssize_t n = readlinkat(at.dir, at.leaf, buf, cap);
    if (n < 0) {
      int failure = errno;
      free(buf);
      mdk_entry_release(&at);
      return mdk_err_errno_path(failure, path);
    }
    if ((size_t)n < cap) {
      long long text = mdk_str_lossy(buf, (long long)n);
      free(buf);
      mdk_entry_release(&at);
      return mdk_ok(text);
    }
    free(buf);
    cap *= 2;
  }
}

/* createSymlink : String -> String -> Result String Unit — symlink(2): makes
 * the path a link holding the target text.  The target need not exist and is
 * never resolved; an existing path is EEXIST.  Only the path is an authority. */
long long mdk_create_symlink(long long target, long long path, long long grant) {
  mdk_performed_extern("createSymlink", 1, path);
  if (mdk_name_has_nul(target) || mdk_name_has_nul(path)) return mdk_err_errno(EINVAL);
  const char *t = (const char *)target + 24;
  /* The system reads the target's text before it looks the path up, so a
   * target it takes none of is its answer wherever the walk found a place,
   * whether or not the directory there could then be held. */
  int unread = t[0] == '\0' ? ENOENT : strlen(t) >= PATH_MAX ? ENAMETOOLONG : 0;
  struct mdk_entry_at at;
  long long refused = 0;
  if (mdk_entry_take(path, grant, 1, &at, &refused) < 0) {
    if (refused) return mdk_err_token("ENOTCAPABLE", refused);
    return mdk_err_errno_path(unread && at.placed ? unread : errno, path);
  }
  if (unread) {
    errno = unread;
    return mdk_entry_result(&at, -1, path);
  }
  if (at.spelt == MDK_SPELT_SLASH) {
    /* No link is made by a path that ends in `/`: the system says whether
     * an entry is there. */
    struct stat st;
    if (mdk_entry_look(&at, &st) == 0) errno = EEXIST;
    return mdk_entry_result(&at, -1, path);
  }
  return mdk_entry_result(&at, symlinkat(t, at.dir, at.leaf), path);
}

/* setModifiedTime : String -> Float -> Result String Unit — utimensat(2) with
 * the access and the modification time both set to the instant, seconds since
 * the epoch with their fraction.  It follows a link, as statFile does.  A time
 * that is not finite, is negative or does not fit a time_t is EINVAL. */
long long mdk_set_modified_time(long long path, double seconds, long long grant) {
  mdk_performed_extern("setModifiedTime", 1, path);
  if (mdk_name_has_nul(path)) return mdk_err_errno(EINVAL);
  struct mdk_taken_place taken;
  struct mdk_object_at obj;
  long long refused = 0;
  if (mdk_place_take(path, grant, 1, &taken, &refused) < 0)
    return refused ? mdk_err_token("ENOTCAPABLE", refused) : mdk_err_errno_path(errno, path);
  if (!isfinite(seconds) || seconds < 0.0 || seconds >= 9.0e18) {
    mdk_place_release(&taken);
    return mdk_err_token("EINVAL", mdk_string_append(path,
      mdk_str_cstr(": modification time must be a finite, non-negative number of seconds")));
  }
  double whole = floor(seconds);
  long nanos = (long)((seconds - whole) * 1e9 + 0.5);
  if (nanos >= 1000000000L) { whole += 1.0; nanos -= 1000000000L; }
  struct timespec times[2];
  times[0].tv_sec = (time_t)whole;
  times[0].tv_nsec = nanos;
  times[1] = times[0];
  if (mdk_place_object(&taken, path, grant, 1, &obj, &refused) < 0)
    return refused ? mdk_err_token("ENOTCAPABLE", refused) : mdk_err_errno_path(errno, path);
  int set = -1;
  if (obj.fd < 0 && obj.dir == AT_FDCWD) set = utimensat(AT_FDCWD, obj.leaf, times, 0);
  else if (obj.fd < 0)
    set = obj.leaf[0] ? utimensat(obj.dir, obj.leaf, times, AT_SYMLINK_NOFOLLOW)
                      : futimens(obj.dir, times);
#ifdef O_PATH
  else {
    /* On the file held.  A kernel before 5.8 has no such call on a
     * descriptor, and is asked through the descriptor's own entry. */
    set = utimensat(obj.fd, "", times, AT_EMPTY_PATH);
    if (set != 0 && (errno == EINVAL || errno == ENOENT)) {
      char entry[40];
      snprintf(entry, sizeof entry, "/proc/self/fd/%d", obj.fd);
      set = utimensat(AT_FDCWD, entry, times, 0);
    }
  }
#endif
  mdk_object_release(&obj);
  if (set == 0) return mdk_ok(1);  /* Ok () */
  return mdk_err_errno_path(errno, path);
}

/* fsync : String -> Result String Unit — open(O_RDONLY)+fsync(2)+close.
 * O_RDONLY opens both a regular file and a directory, since the durability
 * of a rename is a property of the containing directory, not either file.
 * Under a kernel profile the open of a directory rests on the write rule's
 * right to list it (mdk_confine_install). */
long long mdk_fsync(long long path, long long grant) {
  mdk_performed_extern("fsync", 1, path);
  if (mdk_name_has_nul(path)) return mdk_err_errno(EINVAL);
  struct mdk_taken_place place;
  long long refused = 0;
  if (mdk_place_take(path, grant, 1, &place, &refused) < 0)
    return refused ? mdk_err_token("ENOTCAPABLE", refused) : mdk_err_errno_path(errno, path);
  int fd = mdk_place_open(&place, path, grant, 1, O_RDONLY, 0, &refused);
  /* A file the program may write and not read, by its mode or by a profile
   * that grants FileWrite alone, is flushed through a descriptor to write it. */
  if (fd < 0 && !refused && errno == EACCES) {
    fd = mdk_place_open(&place, path, grant, 1, O_WRONLY, 0, &refused);
    /* A directory is not opened to write: what refused it is the first open. */
    if (fd < 0 && !refused && errno == EISDIR) errno = EACCES;
  }
  mdk_place_release(&place);
  if (fd < 0)
    return refused ? mdk_err_token("ENOTCAPABLE", refused) : mdk_err_errno_path(errno, path);
  if (fsync(fd) != 0) {
    int saved_errno = errno;
    close(fd);
    return mdk_err_errno_path(saved_errno, path);
  }
  close(fd);
  return mdk_ok(1);  /* Ok () */
}

/* runCommand : String -> List String -> Result (Int, String, String) String.
 * Spawns prog with args, captures stdout+stderr via temp files.
 * Ok (exitCode, stdout, stderr) once the child ran; Err osError when no file
 * can be made for its output or fork fails.  A program that cannot be executed is Ok (127, "", strerror).
 * Tuple cell layout: [header=TUPLE_TAG, tagged_exitcode, stdout_str, stderr_str].
 * TUPLE_TAG = hashName("$tuple") = djb2 of "$tuple" = 6950939912435. */


static long long mdk_read_temp(const char *path) {
  FILE *f = fopen(path, "rb");
  if (!f) return mdk_str_cstr("");
  fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
  char *buf = (char *)mdk_alloc_private((size_t)(n + 1));
  size_t got = fread(buf, 1, (size_t)n, f); fclose(f);
  return mdk_str_lossy(buf, (long long)got);
}

/* Whether any String of a Medaka List String holds a NUL. */
static int mdk_names_have_nul(long long list) {
  for (long long cur = list; !(cur & 1) && ((long long *)cur)[0] == MDK_TAG_CONS;
       cur = ((long long *)cur)[2])
    if (mdk_name_has_nul(((long long *)cur)[1])) return 1;
  return 0;
}

/* Convert a Medaka List String (linked Cons/Nil cells) into a NULL-terminated
 * C argv array.  The first slot is reserved for prog (filled by caller). */
static char **mdk_list_to_argv(long long list, int *argc_out) {
  /* Count elements first. */
  int n = 0; long long cur = list;
  while (!(cur & 1)) {  /* not an immediate (Nil is immediate) */
    long long tag = ((long long *)cur)[0];
    if (tag == MDK_TAG_CONS) { n++; cur = ((long long *)cur)[2]; } else break;
  }
  /* Allocate argv: prog + n args + NULL. */
  char **argv = (char **)malloc((size_t)(n + 2) * sizeof(char *));
  argv[0] = NULL; /* filled by caller */
  cur = list;
  for (int i = 0; i < n; i++) {
    long long cell = (long long)cur;
    long long str  = ((long long *)cell)[1];
    argv[i + 1] = (char *)str + 24;  /* UTF-8 bytes start at offset 24 */
    cur = ((long long *)cell)[2];
  }
  argv[n + 1] = NULL;
  if (argc_out) *argc_out = n + 1;
  return argv;
}

/* One spawned child of runCommand or runCommandBatch: its pid and the temp
 * files its stdout and stderr are captured to.  Capturing to files rather than
 * pipes means a child that writes a lot never blocks on a reader, so any
 * number of them can run at once without draining.  Where no temporary file
 * can be made, a stream's file is one no path names: its path is empty and
 * its descriptor is held open in out_fd or err_fd, which is -1 otherwise. */
typedef struct {
  pid_t pid;
  char out_path[sizeof "/tmp/mdk_cmd_out_XXXXXX"];
  char err_path[sizeof "/tmp/mdk_cmd_err_XXXXXX"];
  int out_fd, err_fd;
} mdk_cmd_child;

/* A file for one stream of a child: a temporary file at `path`, else one no
 * path names, with `path` empty. */
static int mdk_cmd_capture(char *path, const char *name) { return mdk_temp_file(path, name); }

/* Lets go of one capture file, opened as `fd` when it is still open. */
static void mdk_cmd_capture_drop(const char *path, int fd) {
  if (fd >= 0) close(fd);
  if (path[0]) unlink(path);
}

/* All of a capture file held open, read from its start. */
static long long mdk_read_capture(int fd) {
  struct stat st;
  if (fstat(fd, &st) != 0 || lseek(fd, 0, SEEK_SET) != 0) return mdk_str_cstr("");
  char *buf = (char *)mdk_alloc_private((size_t)st.st_size + 1);
  size_t got = 0;
  while (got < (size_t)st.st_size) {
    ssize_t n = read(fd, buf + got, (size_t)st.st_size - got);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) break;
    got += (size_t)n;
  }
  return mdk_str_lossy(buf, (long long)got);
}

/* Sets SIGCHLD to SIG_DFL, saving the previous disposition in *old.  Under an
 * inherited SIG_IGN (or SA_NOCLDWAIT) the kernel reaps children itself and
 * waitpid fails with ECHILD, so no exit status could be read back. */
static void mdk_cmd_sigchld_default(struct sigaction *old) {
  struct sigaction dfl;
  memset(&dfl, 0, sizeof dfl);
  dfl.sa_handler = SIG_DFL;
  sigemptyset(&dfl.sa_mask);
  sigaction(SIGCHLD, &dfl, old);
}

static void mdk_cmd_sigchld_restore(const struct sigaction *old) {
  sigaction(SIGCHLD, old, NULL);
}

extern char **environ;

/* Under a profile, a program `runCommand` starts gets the three standard
 * streams and no other descriptor.  One this process was started with, a log
 * or a lock its host left open, is a file no label of the run names, and
 * neither the runtime nor the kernel's profile judges a descriptor that is
 * already open: the started program would read through it a file the profile
 * refuses it by name.  Every descriptor from 3 up is marked to close when a
 * program is executed; the two the child's output goes to lose the mark where
 * they are copied onto its standard streams.
 *
 * With no profile of its own the started program opens any file this process
 * can, and a descriptor adds nothing to that: it is inherited as any
 * program's is, so a path such as `/dev/fd/7` handed on in the arguments
 * still names a file.  A process started inside as many profiles as the
 * kernel stacks takes none of its own and is in this case too.
 *
 * The mark acts in the started program alone: this process keeps the
 * descriptor, and one on a pipe or another object with no file name stays
 * within reach through this process's entry under /proc, which every profile
 * leaves readable and where the kernel has no name to judge. */
static void mdk_cmd_keep_standard(void) {
#ifdef __linux__
  if (!mdk_confined) return;
#ifdef SYS_close_range
  if (syscall(SYS_close_range, 3U, ~0U, 4U /* CLOSE_RANGE_CLOEXEC */) == 0) return;
#endif
  DIR *open_now = opendir("/proc/self/fd");
  if (!open_now) {
    /* Neither the call nor the list: every number up to the limit on open
     * files, and 65536 at most. */
    long most = sysconf(_SC_OPEN_MAX);
    if (most < 0 || most > 65536) most = 65536;
    for (int fd = STDERR_FILENO + 1; fd < most; fd++) {
      int flags = fcntl(fd, F_GETFD);
      if (flags >= 0) fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
    }
    return;
  }
  struct dirent *entry;
  while ((entry = readdir(open_now))) {
    int fd = atoi(entry->d_name);
    int flags = fd > STDERR_FILENO ? fcntl(fd, F_GETFD) : -1;
    if (flags >= 0) fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
  }
  closedir(open_now);
#endif
}

/* Starts the file `prog` with its stdout and stderr on the two descriptors:
 * the child borrows this process's address space until it execs,
 * so a start costs the same from a large heap as from a small one, where fork
 * copies the page tables.  Returns the pid, or -1 when the child could not be
 * made this way, whatever the reason; the caller then forks, so an exec
 * failure keeps its one account (the child's own, on its captured stderr). */
static pid_t mdk_cmd_spawn(const char *prog, char **argv, int out_fd, int err_fd) {
  /* A descriptor at or below stderr would be closed by its own redirection. */
  if (out_fd <= STDERR_FILENO || err_fd <= STDERR_FILENO) return -1;
  posix_spawn_file_actions_t actions;
  posix_spawnattr_t attr;
  if (posix_spawn_file_actions_init(&actions)) return -1;
  if (posix_spawnattr_init(&attr)) {
    posix_spawn_file_actions_destroy(&actions);
    return -1;
  }
  /* An ignored signal stays ignored across exec.  A tool that inherited
     this runtime's ignored SIGPIPE would meet a closed reader as a write
     error it may never check, where it expects to be stopped. */
  sigset_t dfl;
  sigemptyset(&dfl);
  sigaddset(&dfl, SIGPIPE);
  pid_t pid = -1;
  int set_up = !posix_spawn_file_actions_adddup2(&actions, out_fd, STDOUT_FILENO)
            && !posix_spawn_file_actions_adddup2(&actions, err_fd, STDERR_FILENO)
            && !posix_spawn_file_actions_addclose(&actions, out_fd)
            && !posix_spawn_file_actions_addclose(&actions, err_fd)
            && !posix_spawnattr_setsigdefault(&attr, &dfl)
            && !posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGDEF);
  if (!set_up || posix_spawn(&pid, prog, &actions, &attr, argv, environ)) pid = -1;
  posix_spawnattr_destroy(&attr);
  posix_spawn_file_actions_destroy(&actions);
  return pid;
}

/* Ok (code, out, err), the value of a run that ended. */
static long long mdk_cmd_ended(int code, long long out, long long err) {
  long long *tup = (long long *)mdk_alloc(4 * 8);
  tup[0] = MDK_TUPLE_TAG;
  tup[1] = ((long long)code << 1) | 1;  /* tagged int */
  tup[2] = out;
  tup[3] = err;
  return mdk_ok((long long)tup);
}

/* Starts the program named by the String prog_w with the Medaka List String
 * args, its stdout and stderr redirected to fresh temp files.  Returns 0 once
 * the child is running.  Otherwise stores in *err the value runCommand reports
 * and returns fork's errno, or -1 when no file can be made for its output, a
 * name holds a NUL (EINVAL), the authority refuses the program, or a confined
 * name leads to no program (the value an exec failure gives, with no child made).  An exec
 * failure is not reported here: the child writes strerror to its captured
 * stderr and exits 127, so it reads back as an ordinary exit. */
static int mdk_cmd_start(long long prog_w, long long args_w, long long grant,
                         mdk_cmd_child *c, long long *err) {
  mdk_session_withheld("start a subprocess", MDK_SESSION_EXEC_INSTEAD);
  if (mdk_name_has_nul(prog_w) || mdk_names_have_nul(args_w)) {
    *err = mdk_err_errno(EINVAL);
    return -1;
  }
  const char *prog = (const char *)prog_w + 24;
  char file[PATH_MAX];
  int missing = 0;
  long long refusal = 0;
  switch (mdk_program_judge(prog_w, grant, file, &missing, &refusal)) {
  case MDK_PROGRAM_OPEN: break;
  case MDK_PROGRAM_JUDGED: prog = file; break;
  case MDK_PROGRAM_MISSING:
    *err = mdk_cmd_ended(127, mdk_str_cstr(""), mdk_str_cstr(strerror(missing)));
    return -1;
  case MDK_PROGRAM_REFUSED:
    *err = mdk_err_token("ENOTCAPABLE", refusal);
    return -1;
  }
  int argc = 0;
  char **argv = mdk_list_to_argv(args_w, &argc);
  argv[0] = (char *)prog_w + 24;

  strcpy(c->out_path, "/tmp/mdk_cmd_out_XXXXXX");
  strcpy(c->err_path, "/tmp/mdk_cmd_err_XXXXXX");
  c->out_fd = c->err_fd = -1;
  int out_fd = mdk_cmd_capture(c->out_path, "mdk_cmd_out");
  int err_fd = out_fd < 0 ? -1 : mdk_cmd_capture(c->err_path, "mdk_cmd_err");
  if (out_fd < 0 || err_fd < 0) {
    free(argv);
    if (out_fd >= 0) mdk_cmd_capture_drop(c->out_path, out_fd);
    *err = mdk_err(mdk_str_cstr("mkstemp failed"));
    return -1;
  }

  /* A name is looked up once, here, and the file found is handed to the
   * system as it is.  A search made by the system (posix_spawnp, execvp)
   * starts /bin/sh on a file that is no program, and no element names that
   * shell. */
  char found[PATH_MAX];
  const char *run = prog;
  int unfound = 0;
  if (!strchr(prog, '/') && !mdk_find_program(prog, found)) {
    run = NULL;
    unfound = errno;
  } else if (!strchr(prog, '/')) {
    run = found;
  }

  mdk_cmd_keep_standard();
  pid_t pid = run ? mdk_cmd_spawn(run, argv, out_fd, err_fd) : -1;
  if (pid < 0) pid = fork();
  if (pid < 0) {
    int saved_errno = errno;
    mdk_cmd_capture_drop(c->out_path, out_fd);
    mdk_cmd_capture_drop(c->err_path, err_fd);
    free(argv);
    *err = mdk_err(mdk_str_cstr(strerror(saved_errno)));
    return saved_errno ? saved_errno : -1;
  }
  if (pid == 0) {
    dup2(out_fd, STDOUT_FILENO);
    dup2(err_fd, STDERR_FILENO);
    close(out_fd); close(err_fd);
    signal(SIGPIPE, SIG_DFL);
    if (run) execv(run, argv);
    else errno = unfound;
    int failure = errno;
    char why[2 * PATH_MAX + 512];
    const char *msg = strerror(failure);
    write(STDERR_FILENO, msg, strlen(msg));
    if (run && failure == EACCES
        && mdk_start_refused(run, (const char *)prog_w + 24, why, sizeof why)) {
      write(STDERR_FILENO, ": ", 2);
      write(STDERR_FILENO, why, strlen(why));
    }
    _exit(127);
  }
  if (c->out_path[0]) close(out_fd); else c->out_fd = out_fd;
  if (c->err_path[0]) close(err_fd); else c->err_fd = err_fd;
  free(argv);
  c->pid = pid;
  return 0;
}

/* Reads back a reaped child's captured output, removes its temp files, and
 * boxes Ok (exitCode, stdout, stderr).  A child killed by a signal reports
 * 128 + the signal number, as a shell does. */
static long long mdk_cmd_finish(mdk_cmd_child *c, int wstatus) {
  int code = WIFEXITED(wstatus)   ? WEXITSTATUS(wstatus)
           : WIFSIGNALED(wstatus) ? 128 + WTERMSIG(wstatus) : 1;

  long long stdout_s = c->out_fd >= 0 ? mdk_read_capture(c->out_fd) : mdk_read_temp(c->out_path);
  long long stderr_s = c->err_fd >= 0 ? mdk_read_capture(c->err_fd) : mdk_read_temp(c->err_path);
  mdk_cmd_capture_drop(c->out_path, c->out_fd);
  mdk_cmd_capture_drop(c->err_path, c->err_fd);

  return mdk_cmd_ended(code, stdout_s, stderr_s);
}

/* The Err for a started child whose status waitpid could not deliver, failing
 * with saved_errno; its temp files are removed. */
static long long mdk_cmd_wait_failed(mdk_cmd_child *c, int saved_errno) {
  mdk_cmd_capture_drop(c->out_path, c->out_fd);
  mdk_cmd_capture_drop(c->err_path, c->err_fd);
  char msg[160];
  snprintf(msg, sizeof msg, "waitpid failed: %s", strerror(saved_errno));
  return mdk_err(mdk_str_cstr(msg));
}

/* waitpid on one pid, retried on EINTR. */
static pid_t mdk_cmd_waitpid(pid_t pid, int *wstatus, int flags) {
  pid_t r;
  do { r = waitpid(pid, wstatus, flags); } while (r < 0 && errno == EINTR);
  return r;
}

long long mdk_run_command_granted(long long prog_w, long long args_w, long long grant) {
  mdk_performed_extern("runCommand", 1, prog_w);
  mdk_stdout_sync();
  struct sigaction old;
  mdk_cmd_sigchld_default(&old);
  mdk_cmd_child c;
  long long err = 0;
  if (mdk_cmd_start(prog_w, args_w, grant, &c, &err)) {
    mdk_cmd_sigchld_restore(&old);
    return err;
  }
  int wstatus = 0;
  pid_t r = mdk_cmd_waitpid(c.pid, &wstatus, 0);
  int saved_errno = errno;
  mdk_cmd_sigchld_restore(&old);
  if (r < 0) return mdk_cmd_wait_failed(&c, saved_errno);
  return mdk_cmd_finish(&c, wstatus);
}

/* The entries without a grant are what a compiler older than it calls: the seed,
 * and a kept builder. */
long long mdk_run_command(long long prog_w, long long args_w) {
  return mdk_run_command_granted(prog_w, args_w, mdk_nil());
}

/* runCommandBatch : String -> Int -> List (List String)
 *                     -> List (Result String (Int, String, String)).
 * Runs prog once per argv list, at most jobs children at a time (fewer than 1
 * runs them one at a time), and returns each row's runCommand result in input
 * order.  A row that cannot be started is that row's Err and the rest still
 * run; a fork that fails with EAGAIN while children of this batch are running
 * is retried once one of them finishes.  This returns only after every child
 * it started has been reaped.
 *
 * Children are reaped by pid with WNOHANG, never with waitpid(-1), so a child
 * this call did not start keeps its exit status for whoever waits on it. */
long long mdk_run_command_batch_granted(long long prog_w, long long jobs_w,
                                        long long argvs_w, long long grant) {
  mdk_performed_extern("runCommandBatch", 1, prog_w);
  mdk_stdout_sync();
  long long jobs = jobs_w >> 1;  /* tagged int */
  if (jobs < 1) jobs = 1;

  long long n = 0;
  for (long long cur = argvs_w; cur != mdk_nil(); cur = ((long long *)cur)[2])
    n++;
  if (n == 0) return mdk_nil();

  /* Rows and results hold heap values, so they live in memory the collector
   * scans; the child table holds none.  kids[k].pid is nonzero exactly while
   * row k's child is running and unreaped. */
  long long *rows = (long long *)mdk_alloc_private(n * 8);
  long long *res = (long long *)mdk_alloc_private(n * 8);
  mdk_cmd_child *kids = (mdk_cmd_child *)malloc((size_t)n * sizeof *kids);
  long long i = 0;
  for (long long cur = argvs_w; cur != mdk_nil(); cur = ((long long *)cur)[2])
    rows[i++] = ((long long *)cur)[1];
  mdk_gc_wb_private(rows);

  struct sigaction old;
  mdk_cmd_sigchld_default(&old);

  long long next = 0, running = 0;
  while (next < n || running > 0) {
    while (running < jobs && next < n) {
      long long err = 0;
      int failed = mdk_cmd_start(prog_w, rows[next], grant, &kids[next], &err);
      if (failed == EAGAIN && running > 0) break;
      if (failed) {
        kids[next].pid = 0;
        res[next] = err;
        mdk_gc_wb_private(res);
      } else {
        running++;
      }
      next++;
    }
    if (running == 0) continue;

    /* Sweep the running children until at least one has finished, backing
     * off from 0.1 ms to about 10 ms between sweeps. */
    long sleep_ns = 100000;
    for (;;) {
      long long settled = 0;
      for (long long k = 0; k < next; k++) {
        if (kids[k].pid == 0) continue;
        int wstatus = 0;
        pid_t r = mdk_cmd_waitpid(kids[k].pid, &wstatus, WNOHANG);
        if (r == 0) continue;
        res[k] = r < 0 ? mdk_cmd_wait_failed(&kids[k], errno)
                       : mdk_cmd_finish(&kids[k], wstatus);
        mdk_gc_wb_private(res);
        kids[k].pid = 0;
        running--;
        settled++;
      }
      if (settled > 0) break;
      struct timespec ts = { 0, sleep_ns };
      nanosleep(&ts, NULL);
      if (sleep_ns < 10000000) sleep_ns *= 2;
    }
  }

  mdk_cmd_sigchld_restore(&old);
  free(kids);

  long long acc = mdk_nil();
  for (long long k = n - 1; k >= 0; k--) acc = mdk_cons(res[k], acc);
  return acc;
}

long long mdk_run_command_batch(long long prog_w, long long jobs_w,
                                long long argvs_w) {
  return mdk_run_command_batch_granted(prog_w, jobs_w, argvs_w, mdk_nil());
}

/* executablePath : Unit -> String — absolute path of the running executable,
 * used to derive an exe-relative default MEDAKA_ROOT for a relocated binary
 * (DISTRIBUTION-DESIGN.md D1).  Linux: readlink /proc/self/exe.  macOS:
 * _NSGetExecutablePath (may itself be a relative path or contain symlinks) —
 * realpath(3) resolves both platforms' raw path to a canonical absolute form,
 * and the raw path stands when it fails. */
long long mdk_executable_path(long long unit_ignored) {
  mdk_performed_extern("executablePath", 0);
  (void)unit_ignored;
  char buf[PATH_MAX];
#ifdef __APPLE__
  uint32_t size = sizeof(buf);
  if (_NSGetExecutablePath(buf, &size) != 0) return mdk_str_cstr("");
#else
  ssize_t n = readlink("/proc/self/exe", buf, sizeof(buf) - 1);
  if (n < 0) return mdk_str_cstr("");
  buf[n] = '\0';
#endif
  char resolved[PATH_MAX];
  if (realpath(buf, resolved) != 0) return mdk_str_cstr(resolved);
  return mdk_str_cstr(buf);
}

/* currentDir : Unit -> Result String String — the absolute path of the process's
 * current directory.  getcwd(3) fails with ENOENT when the directory has been
 * removed and with EACCES when a parent is not searchable; the Err carries the
 * system's message, "TOKEN: message", with no path to name. */
long long mdk_current_dir(long long unit_ignored) {
  mdk_performed_extern("currentDir", 0);
  (void)unit_ignored;
  char buf[PATH_MAX];
  if (getcwd(buf, sizeof buf) == 0) return mdk_err_errno(errno);
  return mdk_ok(mdk_str_cstr(buf));
}

/* environment : Unit -> List (String, String) — every variable of the process
 * environment as (name, value), in the order environ lists them.  An entry with
 * no '=' is skipped; the name ends at the first '=', so a value may contain
 * more.  Built back-to-front so the list keeps environ's order. */
extern char **environ;
long long mdk_environment(long long unit_ignored) {
  mdk_performed_extern("environment", 0);
  (void)unit_ignored;
  long long count = 0;
  if (environ) while (environ[count]) count++;
  long long acc = mdk_nil();
  for (long long i = count - 1; i >= 0; i--) {
    const char *entry = environ[i];
    const char *eq = strchr(entry, '=');
    if (eq == 0) continue;
    long long *tup = (long long *)mdk_alloc(3 * 8);
    tup[0] = MDK_TUPLE_TAG;
    tup[1] = mdk_str_lossy(entry, (long long)(eq - entry));
    mdk_gc_wb(tup);
    tup[2] = mdk_str_lossy(eq + 1, (long long)strlen(eq + 1));
    mdk_gc_wb(tup);
    acc = mdk_cons((long long)tup, acc);
  }
  return acc;
}

/* buildTarget : Unit -> String. The processor type and the operating system
 * this binary was built for, as "x86_64-linux". `env.arch` and `env.os` read
 * the two halves, split at the "-". */
#if defined(__x86_64__)
#define MDK_TARGET_ARCH "x86_64"
#elif defined(__aarch64__)
#define MDK_TARGET_ARCH "arm64"
#elif defined(__riscv) && __riscv_xlen == 64
#define MDK_TARGET_ARCH "riscv64"
#else
#define MDK_TARGET_ARCH "unknown"
#endif
#if defined(__linux__)
#define MDK_TARGET_OS "linux"
#elif defined(__APPLE__)
#define MDK_TARGET_OS "macos"
#elif defined(__FreeBSD__)
#define MDK_TARGET_OS "freebsd"
#else
#define MDK_TARGET_OS "unknown"
#endif
long long mdk_build_target(long long unit_ignored) {
  (void)unit_ignored;
  return mdk_str_cstr(MDK_TARGET_ARCH "-" MDK_TARGET_OS);
}

long long mdk_own_process_id(long long unit_ignored) {
  mdk_performed_extern("processIdRaw", 0);
  (void)unit_ignored;
  return ((long long)getpid() << 1) | 1;
}

/* hostNameRaw : Unit -> String, "" when the system reports none. Linux allows
 * 64 bytes and macOS 255. gethostname need not end a name it cuts short. */
long long mdk_host_name(long long unit_ignored) {
  mdk_performed_extern("hostNameRaw", 0);
  (void)unit_ignored;
  char name[1024];
  if (gethostname(name, sizeof name - 1) != 0) return mdk_str_cstr("");
  name[sizeof name - 1] = '\0';
  return mdk_str_lossy(name, (long long)strlen(name));
}

/* cpuCountRaw : Unit -> Int, at least 1. On Linux the processors this process
 * may run on, which `taskset` and a container's cpuset narrow. The kernel
 * refuses a mask smaller than its own, so the mask grows until it fits. */
long long mdk_cpu_count(long long unit_ignored) {
  mdk_performed_extern("cpuCountRaw", 0);
  (void)unit_ignored;
  long long count = 0;
#ifdef __linux__
  for (int cpus = CPU_SETSIZE; count < 1 && cpus <= 1 << 20; cpus *= 2) {
    cpu_set_t *mask = CPU_ALLOC(cpus);
    if (!mask) break;
    int failed = sched_getaffinity(0, CPU_ALLOC_SIZE(cpus), mask) != 0;
    int err = errno;
    if (!failed) count = CPU_COUNT_S(CPU_ALLOC_SIZE(cpus), mask);
    CPU_FREE(mask);
    if (failed && err != EINVAL) break;
  }
#endif
  if (count < 1) count = sysconf(_SC_NPROCESSORS_ONLN);
  return ((count < 1 ? 1 : count) << 1) | 1;
}

/* isTerminalFd : Int -> Bool; terminalWidthFd, terminalHeightFd : Int -> Int,
 * the size in character cells, or 0 when the descriptor is no terminal or the
 * terminal does not know its size. Descriptor 1 asks about standard output,
 * which an open byte channel keeps elsewhere (`mdk_stdout_fd`). */
static int mdk_terminal_fd(long long fd_tagged) {
  long long fd = fd_tagged >> 1;
  if (fd < 0 || fd > INT_MAX) return -1;
  return fd == STDOUT_FILENO ? mdk_stdout_fd : (int)fd;
}
long long mdk_is_terminal_fd(long long fd_tagged) {
  return isatty(mdk_terminal_fd(fd_tagged)) ? 3 : 1;
}
static struct winsize mdk_terminal_size(long long fd_tagged) {
  struct winsize size;
  memset(&size, 0, sizeof size);
  if (ioctl(mdk_terminal_fd(fd_tagged), TIOCGWINSZ, &size) != 0) memset(&size, 0, sizeof size);
  return size;
}
long long mdk_terminal_width_fd(long long fd_tagged) {
  return ((long long)mdk_terminal_size(fd_tagged).ws_col << 1) | 1;
}
long long mdk_terminal_height_fd(long long fd_tagged) {
  return ((long long)mdk_terminal_size(fd_tagged).ws_row << 1) | 1;
}

/* BUILD PROVENANCE: three stamps this file READS and never itself defines.
 *
 * buildFingerprint : Unit -> String is the compiler-source fingerprint THIS
 * binary was built from (find compiler -name '*.mdk' | sort | hash
 * names+contents); buildCommit / buildDate are its siblings (issue #74 W8).
 * All three default to "" here, weakly, and test/build_native_medaka.sh
 * overrides them for ./medaka by linking one generated object that defines them
 * strongly. The driver reads "" as "skip the check" (issue #89), which is what
 * every path that links no such object gets: the cold seed bootstrap, the
 * emitter, oracle builds, `medaka build`, a shipped or relocated binary.
 *
 * WEAK GLOBALS AND A SEPARATE TRANSLATION UNIT, never a -D on this file, because
 * the value changes on every compiler edit and this file is inside the ThinLTO
 * unit: a value baked in here moves the runtime's summary hash, which sits in the
 * cache key of every partition that imports from the runtime, i.e. all of them.
 * Measured, same partitions and same one-module edit, varying only the
 * fingerprint: unchanged 4s and 5 of 73 cache entries written; changed 23s and
 * all 73. Compiling this file outside the LTO unit instead would also fix the
 * cache and cost ~7.7% of interpreter runtime. Weak-vs-strong is resolved by the
 * linker before LTO runs — the bitcode symbol is marked preempted, so LTO cannot
 * fold the "" away. Measured with lld; taken on faith for Apple's ld, which
 * documents the same precedence but was never run (no Darwin box), so a `medaka
 * --version` with no commit on macOS is the symptom to look for.
 *
 * These are ARRAYS, not pointers, and the strong definitions may be longer: a
 * string object takes its defining TU's size, which is the ordinary C spelling
 * for this and keeps the read a single load with no indirection. */
__attribute__((weak)) const char mdk_build_fingerprint_str[] = "";
__attribute__((weak)) const char mdk_build_commit_str[] = "";
__attribute__((weak)) const char mdk_build_date_str[] = "";

/* What `buildFingerprint` answers when set. A ./medaka run as the emitter points
 * it at the digest of the emitter's sources (runtime/medaka_cli_gc.c): the two
 * digests cover different files, and a reader of the emitter's stamp compares it
 * with the emitter's. */
const char *mdk_build_fingerprint_said = NULL;

long long mdk_build_fingerprint(long long unit_ignored) {
  (void)unit_ignored;
  return mdk_str_cstr(mdk_build_fingerprint_said != NULL ? mdk_build_fingerprint_said
                                                         : mdk_build_fingerprint_str);
}

long long mdk_build_commit(long long unit_ignored) {
  (void)unit_ignored;
  return mdk_str_cstr(mdk_build_commit_str);
}

long long mdk_build_date(long long unit_ignored) {
  (void)unit_ignored;
  return mdk_str_cstr(mdk_build_date_str);
}

/* statFile : String -> Result String (Int, Bool, Bool, Float).
 * stat(2) the path; Ok (sizeBytes, isDir, isFile, mtimeSeconds) or Err strerror.
 * 4-tuple cell layout mirrors mdk_run_command's 3-tuple: [TUPLE_TAG, e0..e3].
 * Bool uses the native tagged encoding (True=3, False=1); Float is boxed. */
long long mdk_stat_file(long long path, long long grant) {
  mdk_performed_extern("statFile", 1, path);
  MDK_TAKE_OBJECT(obj, path, grant, 0);
  struct stat st;
  if (mdk_object_stat(&obj, &st) != 0) return mdk_err_errno_path(errno, path);
  long long *tup = (long long *)mdk_alloc(5 * 8);
  tup[0] = MDK_TUPLE_TAG;
  tup[1] = (((long long)st.st_size) << 1) | 1;   /* tagged Int size */
  tup[2] = S_ISDIR(st.st_mode) ? 3 : 1;          /* Bool isDir */
  tup[3] = S_ISREG(st.st_mode) ? 3 : 1;          /* Bool isFile */
#ifdef __APPLE__
  struct timespec mtime = st.st_mtimespec;
#else
  struct timespec mtime = st.st_mtim;
#endif
  tup[4] = mdk_box_float((double)mtime.tv_sec + (double)mtime.tv_nsec / 1e9);   /* Float mtimeSeconds */
  mdk_gc_wb(tup);
  return mdk_ok((long long)tup);
}

/* stdin readers */

/* Set by every reader below; medaka_stdio.c refuses to open while it is set. */
int mdk_stdin_legacy_read = 0;

/* A reader that stopped on a read error, not at the end of input, reports it
   and exits 1: standard input that is a directory or a closed descriptor is
   not an empty stream.  Whoever shares the descriptor can have made it
   non-blocking, and then a read finds nothing (EAGAIN) while more is to come:
   that is neither a failure nor the end, so this waits for input and answers 1,
   and the reader reads on.  Called straight after the read, before errno
   moves. */
static int mdk_stdin_more(void) {
  if (!ferror(stdin)) return 0;
  int failure = errno ? errno : EIO;
  if (failure == EAGAIN || failure == EWOULDBLOCK || failure == EINTR) {
    clearerr(stdin);
    struct pollfd input = {.fd = STDIN_FILENO, .events = POLLIN};
    if (failure != EINTR) poll(&input, 1, -1);
    return 1;
  }
  const char *why = strerror(failure);
  mdk_flush_run_stdout_on_abort();
  mdk_abort_coded(0, "E-STDIN-READ", "a read from standard input failed: ", why, strlen(why), NULL);
  exit(1);
}

/* A line with its LF, or a last one without, as getline gives it: -1 with none
   left.  getline itself may drop the start of a line whose rest is not there
   yet, on a non-blocking standard input. */
static ssize_t mdk_stdin_line(char **line, size_t *cap) {
  size_t len = 0;
  int c = 0;
  flockfile(stdin);
  while (c != '\n') {
    c = getc_unlocked(stdin);
    if (c == EOF) {
      if (mdk_stdin_more()) continue;
      break;
    }
    if (len == *cap) {
      size_t wider = *cap ? *cap * 2 : 128;
      char *grown = wider > *cap ? (char *)realloc(*line, wider) : NULL;
      if (!grown) mdk_gc_oom(wider);
      *line = grown;
      *cap = wider;
    }
    (*line)[len++] = (char)c;
  }
  funlockfile(stdin);
  return len ? (ssize_t)len : -1;
}

/* The length of a line read by mdk_stdin_line without its line end: the LF and
   a CR just before it, as file.readLine reads a line.  A last line with no LF
   keeps its bytes, a trailing CR included. */
static ssize_t mdk_line_body(const char *line, ssize_t n) {
  if (n > 0 && line[n-1] == '\n') {
    n--;
    if (n > 0 && line[n-1] == '\r') n--;
  }
  return n;
}

/* readLine : Unit -> String — one line, its line end stripped. */
long long mdk_read_line(long long u) {
  mdk_performed_extern("readLine", 0);
  (void)u;
  mdk_stdout_sync();
  mdk_stdin_legacy_read = 1;
  char *line = 0; size_t cap = 0; ssize_t n = mdk_stdin_line(&line, &cap);
  if (n < 0) { free(line); return mdk_str_cstr(""); }
  n = mdk_line_body(line, n);
  long long r = mdk_str_lossy(line, (long long)n); free(line); return r;
}

/* readLineOpt : Unit -> Option String — Some line / None at EOF. */
long long mdk_read_line_opt(long long u) {
  mdk_performed_extern("readLineOpt", 0);
  (void)u;
  mdk_stdout_sync();
  mdk_stdin_legacy_read = 1;
  mdk_awaiting_line(mdk_argc, mdk_argv);
  char *line = 0; size_t cap = 0; ssize_t n = mdk_stdin_line(&line, &cap);
  if (n < 0) { free(line); return mdk_none(); }
  n = mdk_line_body(line, n);
  long long r = mdk_some(mdk_str_lossy(line, (long long)n)); free(line); return r;
}

/* readExactly : Int -> Option String — read exactly N bytes; None at EOF or short read. */
long long mdk_read_exactly(long long n_tagged) {
  mdk_performed_extern("readExactly", 0);
  mdk_stdout_sync();
  mdk_stdin_legacy_read = 1;
  long long n = n_tagged >> 1;  /* untag Int */
  if (n <= 0) return mdk_some(mdk_str_lit("", 0));
  char *buf = (char *)malloc((size_t)n);
  if (!buf) mdk_gc_oom((size_t)n);
  size_t total = 0;
  while (total < (size_t)n) {
    size_t got = fread(buf + total, 1, (size_t)n - total, stdin);
    if (got == 0 && !mdk_stdin_more()) break;
    total += got;
  }
  if (total == 0) { free(buf); return mdk_none(); }
  if ((long long)total < n) { free(buf); return mdk_none(); }
  long long r = mdk_some(mdk_str_lossy(buf, (long long)total)); free(buf); return r;
}

/* readAll : Unit -> String — all of stdin. */
long long mdk_read_all(long long u) {
  mdk_performed_extern("readAll", 0);
  (void)u;
  mdk_stdout_sync();
  mdk_stdin_legacy_read = 1;
  size_t cap = 4096, len = 0; char *buf = (char *)malloc(cap);
  if (!buf) mdk_gc_oom(cap);
  for (;;) {
    if (len == cap) {
      if (cap > SIZE_MAX / 2) mdk_gc_oom(SIZE_MAX);
      cap *= 2;
      char *grown = (char *)realloc(buf, cap);
      if (!grown) mdk_gc_oom(cap);
      buf = grown;
    }
    size_t got = fread(buf + len, 1, cap - len, stdin); len += got;
    if (got == 0 && !mdk_stdin_more()) break;
  }
  long long r = mdk_str_lossy(buf, (long long)len); free(buf); return r;
}

/* readAllBytes : Unit -> <Stdin> Array Int — all of stdin, undecoded.
 * Same stream and buffering as mdk_read_all; builds an Array cell
 * [len, b0<<1|1, ...] of TAGGED byte values 0..255, as mdk_read_file_bytes does. */
long long mdk_read_all_bytes(long long u) {
  mdk_performed_extern("readAllBytes", 0);
  (void)u;
  mdk_stdout_sync();
  mdk_stdin_legacy_read = 1;
  size_t cap = 4096, len = 0; unsigned char *buf = (unsigned char *)malloc(cap);
  if (!buf) mdk_gc_oom(cap);
  for (;;) {
    if (len == cap) {
      if (cap > SIZE_MAX / 2) mdk_gc_oom(SIZE_MAX);
      cap *= 2;
      unsigned char *grown = (unsigned char *)realloc(buf, cap);
      if (!grown) mdk_gc_oom(cap);
      buf = grown;
    }
    size_t got = fread(buf + len, 1, cap - len, stdin); len += got;
    if (got == 0 && !mdk_stdin_more()) break;
  }
  long long *cell = (long long *)mdk_alloc(8 * ((long long)len + 1));
  cell[0] = (long long)len;
  for (size_t i = 0; i < len; i++) cell[i + 1] = (((long long)buf[i]) << 1) | 1;
  free(buf);
  return (long long)cell;
}

/* ── RNG — SplitMix64 (native extern catalog, Tier D) ─────────────────────────
 * The SAME algorithm runs in the evaluator and the wasm preamble, so for a given
 * seed random* output is byte-identical across engines (setSeed n, or
 * MEDAKA_SEED=n, reproduces a stream anywhere).  The state is a uint64.  Until
 * the program seeds it (setSeed / restoreRandomState), the first draw seeds it
 * from the OS entropy source, or from MEDAKA_SEED when that is set; a malformed
 * MEDAKA_SEED or an unavailable entropy source is a loud failure, never a
 * predictable default.  Range semantics: randomInt INCLUSIVE [lo,hi]; randomFloat
 * in [-1,1); randomChar ASCII [32,126]. */
static unsigned long long mdk_rng_state = 0;
static int mdk_rng_seeded = 0;

static void mdk_rng_ensure(void) {
  if (mdk_rng_seeded) return;
  const char *env = getenv("MEDAKA_SEED");
  if (env != NULL) {
    char *end = NULL;
    errno = 0;
    long long v = strtoll(env, &end, 10);
    /* 63-bit Int range, so the seed equals the `setSeed n` it stands for. */
    /* Decimal digits with an optional sign, as run and wasm read it: strtoll
     * alone would skip leading whitespace. */
    int lead = env[0] == '+' || env[0] == '-' || (env[0] >= '0' && env[0] <= '9');
    if (!lead || *end != '\0' || errno != 0 ||
        v < -(1LL << 62) || v > (1LL << 62) - 1)
      mdk_panic(mdk_str_cstr("MEDAKA_SEED must be a decimal integer"));
    mdk_rng_state = (unsigned long long)v;
  } else {
    unsigned char b[8];
    if (getentropy(b, sizeof b) != 0)
      mdk_panic(mdk_str_cstr("random: operating system entropy source failed"));
    unsigned long long v = 0;
    for (int i = 0; i < 8; i++) v = (v << 8) | b[i];
    mdk_rng_state = v;
  }
  mdk_rng_seeded = 1;
}

static unsigned long long mdk_next_u64(void) {
  mdk_rng_ensure();
  mdk_rng_state += 0x9E3779B97F4A7C15ULL;
  unsigned long long z = mdk_rng_state;
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
  return z ^ (z >> 31);
}

void mdk_set_seed(long long tagged) { mdk_performed_extern("setSeed", 0);        /* setSeed : Int -> Unit */
  mdk_rng_state = (unsigned long long)(tagged >> 1);
  mdk_rng_seeded = 1;
}
long long mdk_random_state(long long unit) {
  mdk_performed_extern("randomState", 0);
  (void)unit;
  mdk_rng_ensure();
  return mdk_box_u64(mdk_rng_state);
}
void mdk_restore_random_state(long long state) {
  mdk_performed_extern("restoreRandomState", 0);
  mdk_rng_state = mdk_u64_payload(state);
  mdk_rng_seeded = 1;
}
/* A draw in [0, span), exactly uniform: mask the draw to the smallest 2^k - 1
   that covers span - 1 and redraw while it is >= span.  A power-of-two span
   accepts every draw, so it answers `next & mask`, the same as `next % span`.
   span is never 0 (it is at most 2^63). */
static unsigned long long mdk_bounded_draw(unsigned long long span) {
  unsigned long long mask = span - 1ULL, v;
  mask |= mask >> 1; mask |= mask >> 2; mask |= mask >> 4;
  mask |= mask >> 8; mask |= mask >> 16; mask |= mask >> 32;
  do { v = mdk_next_u64() & mask; } while (v >= span);
  return v;
}
/* randomInt : Int -> Int -> Int (INCLUSIVE).  Returns a RAW int — the emitter tags it. */
/* The span hi - lo + 1 is computed unsigned: for the full Int range it is
   2^63, which a signed subtraction overflows.  lo > hi answers lo
   without drawing; every other span up to 2^63 draws lo + mdk_bounded_draw(span)
   (mask-and-reject).  pRandomInt (compiler/eval/eval.mdk) and $mdk_random_int
   (compiler/backend/wasm_preamble.mdk) are the same rule. */
long long mdk_random_int(long long lo_t, long long hi_t) {
  mdk_performed_extern("randomInt", 0);
  long long lo = lo_t >> 1, hi = hi_t >> 1;
  if (hi < lo) return lo;
  unsigned long long span = (unsigned long long)hi - (unsigned long long)lo + 1ULL;
  return (long long)((unsigned long long)lo + mdk_bounded_draw(span));
}
long long mdk_random_bool(long long u) { mdk_performed_extern("randomBool", 0); (void)u;  /* RAW 0/1 — emitter tags to Bool */
  return (long long)(mdk_next_u64() & 1ULL);
}
long long mdk_random_float(long long u) { mdk_performed_extern("randomFloat", 0); (void)u;  /* boxed Float word */
  unsigned long long bits = mdk_next_u64() >> 11;
  return mdk_box_float((double)bits * (1.0 / 9007199254740992.0) * 2.0 - 1.0);
}
/* randomChar : the same bounded draw over the 95 printable ASCII values. */
long long mdk_random_char(long long u) { mdk_performed_extern("randomChar", 0); (void)u;  /* RAW codepoint — emitter tags to Char */
  return 32 + (long long)mdk_bounded_draw(95ULL);
}

/* osEntropyBytes : Int -> <Rand> Array Int.
 * getentropy(3) is provided by both supported hosts (glibc/Linux and Darwin)
 * and caps each request at 256 bytes. Fill in bounded chunks and expose each
 * byte as a tagged Medaka Int. There is deliberately no SplitMix fallback:
 * unavailable OS entropy is a loud failure, never predictable key material. */
long long mdk_os_entropy_bytes(long long n_tagged) {
  mdk_performed_extern("osEntropyBytes", 0);
  long long n = n_tagged >> 1;
  if (n < 0)
    mdk_panic(mdk_str_cstr("osEntropyBytes: length must be non-negative"));
  if (n > (LLONG_MAX / 8) - 1)
    mdk_panic(mdk_str_cstr("osEntropyBytes: requested length is too large"));

  long long *cell = (long long *)mdk_alloc(8 * (n + 1));
  cell[0] = n;
  unsigned char chunk[256];
  long long off = 0;
  while (off < n) {
    size_t want = (size_t)((n - off) > 256 ? 256 : (n - off));
    if (getentropy(chunk, want) != 0)
      mdk_panic(mdk_str_cstr("osEntropyBytes: operating system entropy source failed"));
    for (size_t i = 0; i < want; i++)
      cell[off + (long long)i + 1] = (((long long)chunk[i]) << 1) | 1;
    off += (long long)want;
  }
  return (long long)cell;
}

/* ── Hashable per-type hashers — SPECIFIED, byte-identical to lib/eval.ml ──────
 * The old structural `__hashRaw` (OCaml Hashtbl.hash) can't run here: this runtime
 * is type-erased, so one i64 word can't tell a tagged Int from a String pointer
 * and so can't content-hash a boxed value (equal Strings would pointer-hash
 * differently → hash_map String keys break).  Fix (the RNG playbook): each typed
 * `Hashable` impl calls one of these, specified IDENTICALLY here and in
 * lib/eval.ml (hash_*), so the hash is byte-identical across backends.  All math
 * is uint64 + masked to [0, 2^30) — NON-NEGATIVE (hash_map does `hash % cap`).
 * Each helper takes the NATIVE arg the emitter unpacks (untagged int / codepoint /
 * String cell pointer / double) and returns a RAW int the emitter tags. */
#define MDK_HASH_MASK 0x3FFFFFFFULL   /* 2^30 - 1 */

/* SplitMix64 finalizer, as a pure mixer.  == hash_mix64 (OCaml). */
static unsigned long long mdk_hash_mix64(unsigned long long x) {
  unsigned long long z = x + 0x9E3779B97F4A7C15ULL;
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
  return z ^ (z >> 31);
}
/* hashInt : Int -> Int.  `n` is the UNTAGGED int (emitter untags). */
long long mdk_hash_int(long long n) {
  return (long long)(mdk_hash_mix64((unsigned long long)n) & MDK_HASH_MASK);
}
/* hashChar : Char -> Int.  `cp` is the UNTAGGED codepoint — same mix as hashInt. */
long long mdk_hash_char(long long cp) {
  return (long long)(mdk_hash_mix64((unsigned long long)cp) & MDK_HASH_MASK);
}
/* hashBool : Bool -> Int.  `b` is 0/1 (already non-negative). */
long long mdk_hash_bool(long long b) { return b ? 1 : 0; }
/* hashFloat : Float -> Int.  `d` is the unboxed double; normalise then mix.
 * #758: -0.0 and +0.0 are `Eq`, so they MUST hash alike — collapse both to
 * +0.0's bits.  Every NaN (any sign/payload) is canonicalised to one qNaN bit
 * pattern so all NaNs share a bucket.  Mirrors pHashFloat (eval) and
 * $mdk_hash_float (wasm) exactly, or run != build reappears. */
long long mdk_hash_float(double d) {
  unsigned long long bits;
  if (d == 0.0) {              /* +0.0 and -0.0 */
    bits = 0ULL;
  } else if (d != d) {         /* NaN, any sign/payload */
    bits = 0x7FF8000000000000ULL;
  } else {
    memcpy(&bits, &d, 8);
  }
  return (long long)(mdk_hash_mix64(bits) & MDK_HASH_MASK);
}
/* hashString : String -> Int, over the cell's raw UTF-8 bytes (byte_len@8,
 * bytes@24), eight at a time.  The state starts as MDK_HS_SEED ^ byte_len and
 * takes each little-endian 64-bit word w by h = (rotl(h, 5) ^ w) * MDK_HS_K.
 * The words are the whole ones from the start; then, when bytes are left over,
 * one more: the string's last eight bytes if it has eight, else its bytes
 * packed low byte first into a zero-padded word.  The SplitMix64 finalizer
 * spreads the result before the mask, since a table indexes by the low bits.
 * compiler/eval/eval.mdk (pHashString) and compiler/backend/wasm_preamble.mdk
 * ($mdk_hash_string) compute the same value. */
#define MDK_HS_SEED 0x9E3779B97F4A7C15ULL
#define MDK_HS_K 0x517CC1B727220A95ULL
static inline unsigned long long mdk_hs_round(unsigned long long h,
                                              unsigned long long w) {
  return (((h << 5) | (h >> 59)) ^ w) * MDK_HS_K;
}
long long mdk_hash_string(long long w) {
  const char *cell = (const char *)w;
  size_t n = (size_t)((const long long *)cell)[1];
  const unsigned char *b = (const unsigned char *)(cell + 24);
  unsigned long long h = MDK_HS_SEED ^ (unsigned long long)n, x;
  if (n < 8) {
    if (n > 0) {
      x = 0;
      for (size_t i = 0; i < n; i++) x |= (unsigned long long)b[i] << (8 * i);
      h = mdk_hs_round(h, x);
    }
  } else {
    size_t i = 0;
    for (; i + 8 <= n; i += 8) {
      memcpy(&x, b + i, 8);
      h = mdk_hs_round(h, x);
    }
    if (i < n) {
      memcpy(&x, b + n - 8, 8);
      h = mdk_hs_round(h, x);
    }
  }
  return (long long)(mdk_hash_mix64(h) & MDK_HASH_MASK);
}

/* intBitsToFloat : Int -> Float.  Reinterpret the 64-bit pattern of the
 * (untagged) Medaka Int `n` as an IEEE 754 double and return a boxed Float.
 * The emitter calls untagInt before passing `n`, so `n` is the raw value. */
long long mdk_int_bits_to_float(long long n) {
  double d; memcpy(&d, &n, 8);
  return mdk_box_float(d);
}
/* bytesToFloat64 : Array Int -> Int -> Float.  Read 8 bytes big-endian from
 * a Medaka Array-of-Int cell starting at element index `off`.
 * Array cell layout: [i64 count | i64 elem0 | i64 elem1 | ...].
 * Each element is a TAGGED Medaka Int (value * 2 + 1); untag by >> 1.
 * `off` is also a tagged int passed from the emitter (untagged before call).
 * Returns a boxed Float. */
long long mdk_bytes_to_float64(long long arr_word, long long off) {
  const long long *a = (const long long *)arr_word;
  /* a[0] = count (raw, untagged); `off` is already untagged (emitter untags it).
   * Reads 8 elements a[1+off+0..7]; bounds-check to prevent an OOB heap read. */
  if (off < 0 || off + 8 > a[0]) mdk_oob();
  /* a[0] = count; a[1+i] = element i (TAGGED: raw >> 1 to get byte value) */
  unsigned long long bits =
    ((unsigned long long)((a[1 + off + 0] >> 1) & 0xFF) << 56) |
    ((unsigned long long)((a[1 + off + 1] >> 1) & 0xFF) << 48) |
    ((unsigned long long)((a[1 + off + 2] >> 1) & 0xFF) << 40) |
    ((unsigned long long)((a[1 + off + 3] >> 1) & 0xFF) << 32) |
    ((unsigned long long)((a[1 + off + 4] >> 1) & 0xFF) << 24) |
    ((unsigned long long)((a[1 + off + 5] >> 1) & 0xFF) << 16) |
    ((unsigned long long)((a[1 + off + 6] >> 1) & 0xFF) <<  8) |
    ((unsigned long long)((a[1 + off + 7] >> 1) & 0xFF)      );
  double d; memcpy(&d, &bits, 8);
  return mdk_box_float(d);
}

/* floatToBytes64 : Float -> Array Int.  Encode `d` as 8 big-endian IEEE 754
 * bytes and return a Medaka Array of 8 tagged Ints (each 0..255).
 * The emitter calls unboxFloat before passing, so `d` arrives as a raw double.
 * Array cell layout: [i64 count=8 | tagged_byte0 | ... | tagged_byte7].
 * Tagged Int encoding: (byte << 1) | 1 (same as all Medaka Int immediates). */
long long mdk_float_to_bytes64(double d) {
  unsigned long long bits;
  memcpy(&bits, &d, 8);
  long long *cell = (long long *)mdk_alloc(8 * 9);  /* 9 words: count + 8 elems */
  cell[0] = 8;  /* count (raw, untagged) */
  for (long long i = 0; i < 8; i++) {
    unsigned char b = (unsigned char)((bits >> (8 * (7 - i))) & 0xFF);
    cell[i + 1] = ((long long)b << 1) | 1;  /* tag as Medaka Int */
  }
  return (long long)cell;
}

/* ── debug literal externs — quoted/escaped rendering, byte-exact ─────────────
 * `debug` of a String or a Char is a literal the lexer reads back to the same
 * value, and it holds no control character: one of those written raw would act
 * on the terminal or the log it is printed to.  `\`, the quote, newline, tab,
 * carriage return and NUL have their two-character escapes; every other control
 * character (U+0001..U+001F, U+007F..U+009F) is `\u{h}` in lower-case hex with no
 * leading zero.  The wasm runtime's $mdk_dbg_quote is the same rule.  Output is
 * boxed via mdk_str_lit. */

/* Writes the escaped form of bytes[0..n) to `buf` and returns its length; with a
 * NULL `buf` it only measures. */
static long long mdk_escape_bytes(char *buf, const unsigned char *bytes, long long n, char quote) {
  static const char hex[] = "0123456789abcdef";
  long long off = 0;
#define MDK_ESC_PUT(ch) do { if (buf) buf[off] = (char)(ch); off++; } while (0)
  for (long long i = 0; i < n; i++) {
    unsigned c = bytes[i];
    char brief = 0;
    switch (c) {
      case '\\': brief = '\\'; break;
      case '\n': brief = 'n'; break;
      case '\t': brief = 't'; break;
      case '\r': brief = 'r'; break;
      case '\0': brief = '0'; break;
      default: if (c == (unsigned char)quote) brief = quote;
    }
    if (brief) { MDK_ESC_PUT('\\'); MDK_ESC_PUT(brief); continue; }
    /* U+0080..U+009F is the byte 0xC2 and then the scalar's own low byte. */
    if (c == 0xC2 && i + 1 < n && bytes[i + 1] >= 0x80 && bytes[i + 1] <= 0x9F) c = bytes[++i];
    else if (c >= 0x20 && c != 0x7F) { MDK_ESC_PUT(c); continue; }
    MDK_ESC_PUT('\\'); MDK_ESC_PUT('u'); MDK_ESC_PUT('{');
    if (c >= 16) MDK_ESC_PUT(hex[c >> 4]);
    MDK_ESC_PUT(hex[c & 15]); MDK_ESC_PUT('}');
  }
#undef MDK_ESC_PUT
  return off;
}
/* debugStringLit : String -> String  ->  "\"" + escape(bytes) + "\"" */
long long mdk_debug_string_lit(long long w) {
  const char *cell = (const char *)w;
  long long byte_len = ((const long long *)cell)[1];
  const unsigned char *bytes = (const unsigned char *)(cell + 24);
  long long len = mdk_escape_bytes(NULL, bytes, byte_len, '"');
  char *buf = (char *)mdk_alloc_atomic(len + 3);
  buf[0] = '"';
  mdk_escape_bytes(buf + 1, bytes, byte_len, '"');
  buf[len + 1] = '"';
  return mdk_str_lit(buf, len + 2);
}
/* debugCharLit : Char -> String  ->  "'" + escape(codepoint) + "'".  `cp` UNTAGGED. */
long long mdk_debug_char_lit(long long cp) {
  char enc[4]; int n = mdk_utf8_encode(cp, enc);
  char buf[16];
  buf[0] = '\'';
  long long len = mdk_escape_bytes(buf + 1, (const unsigned char *)enc, n, '\'');
  buf[len + 1] = '\'';
  return mdk_str_lit(buf, len + 2);
}

/* ── perf / instrumentation externs ────────────────────────────────────────────
 * wallTimeSec : Unit -> <IO> Float   — wall-clock seconds (gettimeofday).
 * allocBytes  : Unit -> <IO> Float   — total GC-heap bytes allocated since start.
 * Both return a boxed Float word (mdk_box_float), identical ABI to randomFloat. */

long long mdk_wall_time_sec(long long u) { mdk_performed_extern("wallTimeSec", 0); (void)u;
  struct timeval tv;
  gettimeofday(&tv, NULL);
  return mdk_box_float((double)tv.tv_sec + (double)tv.tv_usec * 1e-6);
}

long long mdk_alloc_bytes(long long u) { mdk_performed_extern("allocBytes", 0); (void)u;
  return mdk_box_float(mdk_rgn_alloc_bytes());
}

/* monotonicSec : Unit -> <Clock> Float — monotonic clock seconds (immune to
 * wall-clock adjustment).  clock_gettime(CLOCK_MONOTONIC) is POSIX and available
 * on macOS.  Boxed Float, same ABI as wallTimeSec. */
long long mdk_monotonic_sec(long long u) { mdk_performed_extern("monotonicSec", 0); (void)u;
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return mdk_box_float((double)ts.tv_sec + (double)ts.tv_nsec * 1e-9);
}

/* sleepMs : Int -> <Clock> Unit — sleep N milliseconds via nanosleep.  `ms_t` is
 * the TAGGED Int (>>1 to untag), mirroring mdk_set_seed's ABI.  Returns nothing. */
void mdk_sleep_ms(long long ms_t) {
  mdk_performed_extern("sleepMs", 0);
  mdk_stdout_sync();
  long long ms = ms_t >> 1;
  if (ms <= 0) return;
  struct timespec left;
  left.tv_sec = ms / 1000;
  left.tv_nsec = (ms % 1000) * 1000000L;
  /* A signal that is watched for cuts the call short and leaves the rest. */
  while (nanosleep(&left, &left) != 0 && errno == EINTR) {}
}

/* ── Handle tables ───────────────────────────────────────────────────────────
 * What a program holds for an open file stream or socket is a token, never an
 * OS descriptor: a table hands each token out once, so one that was closed is
 * never another's, though the system reuses the descriptor's number at once.
 *
 * The table owns one reference to each entry in it. A call borrows another
 * before it drops the table's lock, so an entry closed meanwhile stays whole,
 * and its descriptor open, until the last call on it has returned. */
typedef struct mdk_handle {
  long long token;
  int users;
  int closed;
  struct mdk_handle *next;
} mdk_handle;

enum { MDK_HANDLE_INITIAL_BUCKETS = 64 };
typedef struct {
  pthread_mutex_t lock;
  mdk_handle *initial[MDK_HANDLE_INITIAL_BUCKETS];
  mdk_handle **buckets;
  size_t bucket_count, count;
  long long next_token;
} mdk_handle_table;
#define MDK_HANDLE_TABLE(name, first_token) \
  { .lock = PTHREAD_MUTEX_INITIALIZER, .buckets = name.initial, \
    .bucket_count = MDK_HANDLE_INITIAL_BUCKETS, .next_token = first_token }

static size_t mdk_handle_bucket(long long token, size_t count) {
  uint64_t hash = (uint64_t)token;
  hash ^= hash >> 30;
  hash *= UINT64_C(0xbf58476d1ce4e5b9);
  hash ^= hash >> 27;
  hash *= UINT64_C(0x94d049bb133111eb);
  hash ^= hash >> 31;
  return (size_t)hash & (count - 1);
}

/* The `_locked` functions are called with the table's lock held. */
static void mdk_handle_resize_locked(mdk_handle_table *table, size_t count) {
  mdk_handle **buckets;
  if (count == MDK_HANDLE_INITIAL_BUCKETS) {
    buckets = table->initial;
    memset(buckets, 0, sizeof table->initial);
  } else {
    buckets = (mdk_handle **)calloc(count, sizeof *buckets);
    if (!buckets) return;
  }
  for (size_t i = 0; i < table->bucket_count; i++) {
    mdk_handle *handle = table->buckets[i];
    while (handle) {
      mdk_handle *next = handle->next;
      size_t slot = mdk_handle_bucket(handle->token, count);
      handle->next = buckets[slot];
      buckets[slot] = handle;
      handle = next;
    }
  }
  if (table->buckets != table->initial) free(table->buckets);
  table->buckets = buckets;
  table->bucket_count = count;
}

/* A token no entry has had, or 0 when they have run out. */
static long long mdk_handle_new_token(mdk_handle_table *table) {
  pthread_mutex_lock(&table->lock);
  long long token = table->next_token < LLONG_MAX / 2 ? table->next_token++ : 0;
  pthread_mutex_unlock(&table->lock);
  return token;
}

static void mdk_handle_insert(mdk_handle_table *table, mdk_handle *handle) {
  handle->users = 1;
  handle->closed = 0;
  pthread_mutex_lock(&table->lock);
  if (table->count >= table->bucket_count - table->bucket_count / 4 &&
      table->bucket_count <= SIZE_MAX / 2 / sizeof *table->buckets)
    mdk_handle_resize_locked(table, table->bucket_count * 2);
  size_t slot = mdk_handle_bucket(handle->token, table->bucket_count);
  handle->next = table->buckets[slot];
  table->buckets[slot] = handle;
  table->count++;
  pthread_mutex_unlock(&table->lock);
}

/* The entry of a token, borrowed, or NULL when it is not open. */
static mdk_handle *mdk_handle_acquire_locked(mdk_handle_table *table, long long token) {
  mdk_handle *handle = table->buckets[mdk_handle_bucket(token, table->bucket_count)];
  while (handle && handle->token != token) handle = handle->next;
  if (handle) handle->users++;
  return handle;
}

static mdk_handle *mdk_handle_acquire(mdk_handle_table *table, long long tagged_token) {
  pthread_mutex_lock(&table->lock);
  mdk_handle *handle = mdk_handle_acquire_locked(table, tagged_token >> 1);
  pthread_mutex_unlock(&table->lock);
  return handle;
}

/* Returns a borrowed entry. Answers whether that was the last reference, so
 * that the caller frees it; *closed says whether it was closed meanwhile. */
static int mdk_handle_release(mdk_handle_table *table, mdk_handle *handle, int *closed) {
  pthread_mutex_lock(&table->lock);
  int last = --handle->users == 0;
  if (closed) *closed = handle->closed;
  pthread_mutex_unlock(&table->lock);
  return last;
}

/* Takes a borrowed entry out of the table and drops the table's reference.
 * Answers 0 when another call had closed it, else the references left. */
static int mdk_handle_remove(mdk_handle_table *table, mdk_handle *handle) {
  int users = 0;
  pthread_mutex_lock(&table->lock);
  if (!handle->closed) {
    mdk_handle **cursor =
        &table->buckets[mdk_handle_bucket(handle->token, table->bucket_count)];
    while (*cursor != handle) cursor = &(*cursor)->next;
    *cursor = handle->next;
    handle->closed = 1;
    users = --handle->users;
    table->count--;
    if (table->bucket_count > MDK_HANDLE_INITIAL_BUCKETS) {
      if (table->count == 0)
        mdk_handle_resize_locked(table, MDK_HANDLE_INITIAL_BUCKETS);
      else if (table->count < table->bucket_count / 8)
        mdk_handle_resize_locked(table, table->bucket_count / 2);
    }
  }
  pthread_mutex_unlock(&table->lock);
  return users;
}

/* ── Networking (NET-DESIGN.md) ──────────────────────────────────────────────
 * Thin blocking BSD-socket shims mirroring the file-extern ABI: String args at
 * ptr+24, tagged Int args (>>1 to untag), Result via mdk_ok/mdk_err, errno mapped
 * through strerror.  A socket is the tagged token of an mdk_socket.
 * Native-only; the wasm backend rejects the whole net set. */

#define MDK_NET_UNTAG(x) ((int)((long long)(x) >> 1))
#define MDK_NET_TAG(v)   ((((long long)(v)) << 1) | 1)

/* The first token lies above every descriptor number, so ioPoll, which takes
 * both, reads neither as the other. */
#define MDK_SOCKET_FIRST_TOKEN (1LL << 32)
_Static_assert(INT_MAX < MDK_SOCKET_FIRST_TOKEN, "a descriptor number could be a socket token");

typedef struct {
  mdk_handle handle; /* first, so that an entry is its socket */
  int fd;
  /* The lookup of the name this socket dials, until it is connected; NULL for
   * any other socket. While `looking_up`, `fd` is the read end of the pipe the
   * lookup writes to when it ends. Both change with the table's lock held. */
  struct mdk_lookup *lookup;
  int looking_up;
  struct mdk_watched *watched; /* its place in each watch set that has it */
  int nonblocking;             /* what netSetNonblock last put on `fd`, or -1 */
} mdk_socket;

static void mdk_lookup_release(struct mdk_lookup *lookup);
static void mdk_socket_unwatch(mdk_socket *s);

static mdk_handle_table mdk_sockets = MDK_HANDLE_TABLE(mdk_sockets, MDK_SOCKET_FIRST_TOKEN);

/* The tagged handle of a new socket, which owns `fd` from here on, and a
 * reference to `lookup` when it is not NULL. On failure `fd` is closed, errno
 * says why, the answer is 0, and the reference stays the caller's. */
static long long mdk_socket_open_dialing(int fd, struct mdk_lookup *lookup) {
  mdk_socket *s = (mdk_socket *)malloc(sizeof *s);
  long long token = s ? mdk_handle_new_token(&mdk_sockets) : 0;
  if (!token) {
    int why = s ? EMFILE : ENOMEM;
    free(s);
    close(fd);
    errno = why;
    return 0;
  }
  s->fd = fd;
  s->lookup = lookup;
  s->looking_up = lookup != NULL;
  s->watched = NULL;
  s->nonblocking = -1;
  s->handle.token = token;
  mdk_handle_insert(&mdk_sockets, &s->handle);
  return MDK_NET_TAG(token);
}

static long long mdk_socket_open(int fd) { return mdk_socket_open_dialing(fd, NULL); }

static mdk_socket *mdk_socket_acquire(long long tagged_token) {
  return (mdk_socket *)mdk_handle_acquire(&mdk_sockets, tagged_token);
}

/* Returns a borrowed socket. The last call to let go of a closed one closes the
 * descriptor, so its number belongs to nothing else while a call may still use
 * it. Answers the errno of that close, or 0. */
static int mdk_socket_drop(mdk_socket *s, int *closed) {
  if (!mdk_handle_release(&mdk_sockets, &s->handle, closed)) return 0;
  mdk_socket_unwatch(s);
  int err = close(s->fd) != 0 ? errno : 0;
  if (s->lookup) mdk_lookup_release(s->lookup);
  free(s);
  return err;
}

/* Ends a call on a borrowed socket. Answers the error the call reports: `err`,
 * its own errno or 0, or EBADF when the socket was closed while it ran. */
static int mdk_socket_release(mdk_socket *s, int err) {
  int closed;
  mdk_socket_drop(s, &closed);
  return closed ? EBADF : err;
}

/* A program can be started with a standard descriptor closed (`prog >&-`).  The
 * next file it opened would get that number, and what the program prints would
 * go into the file.  So each closed one is filled with the null device before
 * anything else opens a file, in the direction the runtime never uses: a write
 * to standard output or error, and a read of standard input, fail with EBADF as
 * they do on a closed descriptor.  The descriptor closes when a program is
 * executed, so a child finds the number closed too; runtime/medaka_process.c
 * and runtime/medaka_stdio.c know a stand-in by that mark. */
__attribute__((constructor)) static void mdk_standard_descriptors_init(void) {
  for (int i = 0; i <= STDERR_FILENO; i++) {
    if (fcntl(i, F_GETFD) >= 0 || errno != EBADF) continue;
    int fd = open("/dev/null", (i == STDIN_FILENO ? O_WRONLY : O_RDONLY) | O_CLOEXEC);
    if (fd >= 0 && fd != i) close(fd);
  }
}

/* Belt-and-suspenders SIGPIPE guard (F7): ignore process-wide so a write to a
 * closed peer surfaces as EPIPE (a Result Err) instead of killing the process.
 * Per-socket SO_NOSIGPIPE / per-send MSG_NOSIGNAL below add the platform-specific
 * belt.  Runs before main via the constructor attribute. */
__attribute__((constructor)) static void mdk_net_sigpipe_init(void) {
  signal(SIGPIPE, SIG_IGN);
}

/* Runs as the process exits, after every handler registered later and before
   libc flushes its streams.  A program whose standard output did not all
   arrive (a full device, a closed descriptor) reports it and exits 1, where
   libc's own flush would fail in silence behind exit 0.  A reader that went
   away is not reported: the program ends as on SIGPIPE, here as at any
   earlier write (mdk_stdout_note_error).  The report is written without the
   recover path: nothing is left to resume. */
static void mdk_stdout_report_at_exit(void) {
  mdk_stdout_sync();
  if (!mdk_stdout_errno && !ferror(stdout)) return;
  int failure = mdk_stdout_errno ? mdk_stdout_errno : EIO;
  const char *why = strerror(failure);
  mdk_abort_coded_report(0, NULL, "E-STDOUT-WRITE",
                         "a write to standard output failed: ", why, strlen(why), NULL);
  _exit(1);
}

__attribute__((constructor)) static void mdk_stdout_exit_init(void) {
  atexit(mdk_stdout_report_at_exit);
}

static void mdk_run_end_report(void) {
  if (mdk_run_end_since >= 0) {
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    double seconds = (double)now.tv_sec + (double)now.tv_nsec * 1e-9 - mdk_run_end_since;
    unsigned long long micros = seconds > 0 ? (unsigned long long)(seconds * 1e6) : 0;
    struct mdk_abort_buf row = MDK_ABORT_BUF_INIT;
    mdk_abuf_str(&row, "[perf] total\t");
    mdk_abuf_u64(&row, micros / 1000000);
    mdk_abuf_str(&row, ".");
    /* The leading 1 keeps the zeros of the six digits after the point. */
    size_t one = row.n;
    mdk_abuf_u64(&row, 1000000 + micros % 1000000);
    memmove(row.b + one, row.b + one + 1, row.n - one);
    row.n--;
    mdk_abuf_str(&row, "s\n");
    mdk_abort_write(row.b, row.n);
  }
  if (mdk_run_end_lines) mdk_abort_write(mdk_run_end_lines, strlen(mdk_run_end_lines));
}

static void mdk_run_end_at_exit(void) {
  if (!mdk_run_end) return;
  mdk_stdout_sync();
  mdk_run_end_fatal();
}

/* Bound by the run driver through the C FFI (compiler/tools/run_finish.mdk): the
 * program is about to start.  [lines] is written as given if the program ends the
 * process, after a total row counted from [since], or none when that is negative. */
void medakaRunStarts(const char *lines, double since) {
  static int registered;
  mdk_signal_end_interpreted();
  if (!registered) registered = !atexit(mdk_run_end_at_exit);
  free(mdk_run_end_lines);
  mdk_run_end_lines = strdup(lines);
  mdk_run_end_since = since;
  mdk_run_end = mdk_run_end_report;
}

/* The program returned, and the driver prints both itself. */
void medakaRunEnded(void) { mdk_run_end = NULL; }

/* Whether getaddrinfo would read [host] as an IPv4 number that is not written
 * as one.  It takes inet_aton's spellings: `010.0.0.1` is 8.0.0.1 and `127.1`,
 * `0x7f.0.0.1` and `2130706433` are 127.0.0.1.  The `Net` label is charged at
 * the text, so such a host is refused rather than reached under another name.
 * inet_aton also reads a number that white space follows, whatever follows
 * the space, so a host is judged up to its first white space.
 * As in the WHATWG URL standard, a host whose last dot-separated part (before
 * one optional trailing dot) is a number must be a dotted quad; inet_pton is
 * the strict reading, with four decimal parts and no leading zeros. */
static int mdk_host_is_disguised_ipv4(const char *host) {
  if (strchr(host, ':')) return 0;
  size_t end = strcspn(host, " \t\n\v\f\r");
  int spaced = host[end] != '\0';
  if (end > 0 && host[end - 1] == '.') end--;
  size_t start = end;
  while (start > 0 && host[start - 1] != '.') start--;
  if (start == end) return 0;
  size_t digits = strspn(host + start, "0123456789");
  int numeric = start + digits >= end;
  if (!numeric && host[start] == '0' && (host[start + 1] == 'x' || host[start + 1] == 'X'))
    numeric = start + 2 + strspn(host + start + 2, "0123456789abcdefABCDEF") >= end;
  struct in_addr quad;
  return numeric && (spaced || inet_pton(AF_INET, host, &quad) != 1);
}

static long long mdk_err_disguised_ipv4(void) {
  return mdk_err_token("EINVAL", mdk_str_cstr(
    "not an IPv4 address: write four decimal numbers from 0 to 255 with no leading zeros"));
}

/* The calls that name a host take the `Net` authority of the call last, Nil for
 * the whole domain.  The entries without one are what a compiler older than it
 * calls: the seed, and a kept builder. */

/* netResolve : String -> Result String (List String) — getaddrinfo -> numeric IPs. */
long long mdk_net_resolve_granted(long long host_cell, long long grant) {
  mdk_performed_extern("netResolve", 1, host_cell);
  mdk_session_withheld("use the network", MDK_SESSION_BUILD_INSTEAD);
  if (mdk_name_has_nul(host_cell)) return mdk_err_errno(EINVAL);
  long long refused = mdk_confine_host(host_cell, grant);
  if (refused) return refused;
  const char *host = (const char *)host_cell + 24;
  if (mdk_host_is_disguised_ipv4(host)) return mdk_err_disguised_ipv4();
  struct addrinfo hints = {0}, *res, *ai;
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  int gai = getaddrinfo(host, NULL, &hints, &res);
  if (gai != 0) return mdk_err_gai(gai);
  /* The list keeps the resolver's order (RFC 6724), the order a dial of the
   * same name tries, so its cells are made from the last address back. */
  size_t n = 0;
  for (ai = res; ai; ai = ai->ai_next) n++;
  const struct addrinfo **found = (const struct addrinfo **)malloc(n * sizeof *found);
  if (!found) { freeaddrinfo(res); return mdk_err_errno(ENOMEM); }
  n = 0;
  for (ai = res; ai; ai = ai->ai_next) found[n++] = ai;
  long long acc = mdk_nil();
  char buf[INET6_ADDRSTRLEN];
  while (n > 0) {
    ai = (struct addrinfo *)found[--n];
    const char *s = NULL;
    if (ai->ai_family == AF_INET)
      s = inet_ntop(AF_INET, &((struct sockaddr_in *)ai->ai_addr)->sin_addr, buf, sizeof buf);
    else if (ai->ai_family == AF_INET6)
      s = inet_ntop(AF_INET6, &((struct sockaddr_in6 *)ai->ai_addr)->sin6_addr, buf, sizeof buf);
    if (s) acc = mdk_cons(mdk_str_cstr(s), acc);
  }
  free(found);
  freeaddrinfo(res);
  return mdk_ok(acc);
}
long long mdk_net_resolve(long long host_cell) {
  return mdk_net_resolve_granted(host_cell, mdk_nil());
}

/* The port as the text getaddrinfo reads, or 0 when it is no port number: getaddrinfo
 * keeps the low 16 bits of a larger one, which name another port. */
static int mdk_port_text(long long port_tagged, char *out, size_t size) {
  long long port = port_tagged >> 1;
  if (port < 0 || port > 65535) return 0;
  snprintf(out, size, "%lld", port);
  return 1;
}

static long long mdk_err_port(void) {
  return mdk_err_token("EINVAL", mdk_str_cstr("not a port: write a number from 0 to 65535"));
}

/* A socket no started program inherits.  Linux makes it so in the call; where
 * there is no such call, a child another thread starts between the two can
 * still hold it. */
#ifndef __linux__
static int mdk_keep_from_children(int fd) {
  if (fd >= 0) fcntl(fd, F_SETFD, FD_CLOEXEC);
  return fd;
}
#endif

static int mdk_open_socket(const struct addrinfo *ai) {
#ifdef __linux__
  return socket(ai->ai_family, ai->ai_socktype | SOCK_CLOEXEC, ai->ai_protocol);
#else
  return mdk_keep_from_children(socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol));
#endif
}

/* A connection whose peer gave up before it was accepted is not the listener's
 * failure, so the next one is taken. */
static int mdk_accept(int listener) {
  int fd;
  do {
#ifdef __linux__
    fd = accept4(listener, NULL, NULL, SOCK_CLOEXEC);
#else
    fd = mdk_keep_from_children(accept(listener, NULL, NULL));
#endif
  } while (fd < 0 && (errno == EINTR || errno == ECONNABORTED));
  return fd;
}

/* What a blocking call does about the `err` its system call on `fd` failed
 * with: 0 to make the call again, else the errno it reports.  A socket that
 * blocks answers EAGAIN only when the limit of netSetTimeout has passed.  One
 * that the readiness shims below have switched to non-blocking answers it at
 * once, so the wait is made here, under the same limit. */
static int mdk_net_blocked(int fd, int err, short events, int limit) {
  if (err == EINTR) return 0;
  if (err != EAGAIN && err != EWOULDBLOCK) return err;
  int flags = fcntl(fd, F_GETFL, 0);
  if (flags < 0 || !(flags & O_NONBLOCK)) return ETIMEDOUT;
  struct timeval tv = {0, 0};
  socklen_t len = sizeof tv;
  if (getsockopt(fd, SOL_SOCKET, limit, &tv, &len) != 0) return errno;
  long long ms = (long long)tv.tv_sec * 1000 + (tv.tv_usec + 999) / 1000;
  struct pollfd ready = {.fd = fd, .events = events};
  int rc = poll(&ready, 1, ms == 0 ? -1 : ms > INT_MAX ? INT_MAX : (int)ms);
  if (rc == 0) return ETIMEDOUT;
  return rc < 0 && errno != EINTR ? errno : 0;
}

/* accept, recv and send on the descriptor of a borrowed socket, waiting until
 * the call is done.  The answer is the system call's, with errno set. */
static int mdk_net_accept_wait(int fd) {
  int c, err;
  mdk_stdout_sync();
  while ((c = mdk_accept(fd)) < 0 && !(err = mdk_net_blocked(fd, errno, POLLIN, SO_RCVTIMEO))) {}
  if (c < 0) errno = err;
  return c;
}

static ssize_t mdk_net_recv_wait(int fd, void *buf, size_t size) {
  ssize_t r;
  int err;
  mdk_stdout_sync();
  while ((r = recv(fd, buf, size, 0)) < 0 && !(err = mdk_net_blocked(fd, errno, POLLIN, SO_RCVTIMEO))) {}
  if (r < 0) errno = err;
  return r;
}

static ssize_t mdk_net_send_wait(int fd, const void *buf, size_t size) {
  int flags = 0, err;
  ssize_t w;
#ifdef MSG_NOSIGNAL
  flags = MSG_NOSIGNAL;
#endif
  mdk_stdout_sync();
  while ((w = send(fd, buf, size, flags)) < 0 && !(err = mdk_net_blocked(fd, errno, POLLOUT, SO_SNDTIMEO))) {}
  if (w < 0) errno = err;
  return w;
}

/* The most bytes one receive asks for: a count is an upper limit, and a caller
 * may name any, so the buffer does not grow with it past this. */
#define MDK_RECV_MOST (1LL << 20)

/* Reads the byte count of a receive into *max.  Answers 0 when the receive is
 * to be made, 1 for a count of zero, which asks for nothing and so waits for
 * nothing, or the `Result` cell of a refusal. */
static long long mdk_net_recv_count(mdk_socket *s, long long max_tagged, long long *max) {
  *max = max_tagged >> 1;
  if (*max > MDK_RECV_MOST) *max = MDK_RECV_MOST;
  if (*max > 0) return 0;
  int err = mdk_socket_release(s, 0);
  if (err) return mdk_err_errno(err);
  return *max < 0 ? mdk_err_token("EINVAL", mdk_str_cstr("receive count out of range")) : 1;
}

/* netTcpConnect : host -> port -> Result String Int (connected fd). */
long long mdk_net_tcp_connect_granted(long long host_cell, long long port_tagged,
                                      long long grant) {
  mdk_performed_extern("netTcpConnect", 1, host_cell);
  mdk_session_withheld("use the network", MDK_SESSION_BUILD_INSTEAD);
  if (mdk_name_has_nul(host_cell)) return mdk_err_errno(EINVAL);
  long long refused = mdk_confine_host(host_cell, grant);
  if (refused) return refused;
  const char *host = (const char *)host_cell + 24;
  if (mdk_host_is_disguised_ipv4(host)) return mdk_err_disguised_ipv4();
  char port[16];
  if (!mdk_port_text(port_tagged, port, sizeof port)) return mdk_err_port();
  struct addrinfo hints = {0}, *res, *ai;
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  mdk_stdout_sync();
  int gai = getaddrinfo(host, port, &hints, &res);
  if (gai != 0) return mdk_err_gai(gai);
  int fd = -1, last = 0;
  for (ai = res; ai; ai = ai->ai_next) {
    fd = mdk_open_socket(ai);
    if (fd < 0) { last = errno; continue; }
    if (connect(fd, ai->ai_addr, ai->ai_addrlen) == 0) break;
    last = errno; close(fd); fd = -1;
  }
  freeaddrinfo(res);
  if (fd < 0) return mdk_err_errno(last);
#ifdef SO_NOSIGPIPE
  { int on = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on); }
#endif
  long long opened = mdk_socket_open(fd);
  return opened ? mdk_ok(opened) : mdk_err_errno(errno);
}
long long mdk_net_tcp_connect(long long host_cell, long long port_tagged) {
  return mdk_net_tcp_connect_granted(host_cell, port_tagged, mdk_nil());
}

/* netTcpListen : bindAddr -> port (0=ephemeral) -> Result String Int (listening fd). */
long long mdk_net_tcp_listen_granted(long long addr_cell, long long port_tagged,
                                     long long grant) {
  mdk_performed_extern("netTcpListen", 1, addr_cell);
  mdk_session_withheld("use the network", MDK_SESSION_BUILD_INSTEAD);
  if (mdk_name_has_nul(addr_cell)) return mdk_err_errno(EINVAL);
  long long refused = mdk_confine_host(addr_cell, grant);
  if (refused) return refused;
  const char *addr = (const char *)addr_cell + 24;
  if (mdk_host_is_disguised_ipv4(addr)) return mdk_err_disguised_ipv4();
  char port[16];
  if (!mdk_port_text(port_tagged, port, sizeof port)) return mdk_err_port();
  struct addrinfo hints = {0}, *res;
  hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM; hints.ai_flags = AI_PASSIVE;
  int gai = getaddrinfo(addr[0] ? addr : NULL, port, &hints, &res);
  if (gai != 0) return mdk_err_gai(gai);
  /* A name can have an address this host does not, as `localhost` has `::1` on
   * one without IPv6; the next is tried then.  Any other failure is about the
   * address that was asked for. */
  int fd = -1, last = 0;
  for (const struct addrinfo *ai = res; ai; ai = ai->ai_next) {
    fd = mdk_open_socket(ai);
    if (fd >= 0) {
      int on = 1;
      setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
      if (bind(fd, ai->ai_addr, ai->ai_addrlen) == 0 && listen(fd, 128) == 0) break;
    }
    last = errno;
    if (fd >= 0) close(fd);
    fd = -1;
    if (last != EAFNOSUPPORT && last != EADDRNOTAVAIL) break;
  }
  freeaddrinfo(res);
  if (fd < 0) return mdk_err_errno(last);
  long long opened = mdk_socket_open(fd);
  return opened ? mdk_ok(opened) : mdk_err_errno(errno);
}
long long mdk_net_tcp_listen(long long addr_cell, long long port_tagged) {
  return mdk_net_tcp_listen_granted(addr_cell, port_tagged, mdk_nil());
}

/* netListenPort : fd -> Result String Int (actual bound port; for port-0 ephemeral). */
long long mdk_net_listen_port(long long fd_tagged) {
  mdk_performed_extern("netListenPort", 0);
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  struct sockaddr_storage ss; socklen_t len = sizeof ss;
  int err = getsockname(s->fd, (struct sockaddr *)&ss, &len) != 0 ? errno : 0;
  err = mdk_socket_release(s, err);
  if (err) return mdk_err_errno(err);
  int port = (ss.ss_family == AF_INET6)
    ? ntohs(((struct sockaddr_in6 *)&ss)->sin6_port)
    : ntohs(((struct sockaddr_in  *)&ss)->sin_port);
  return mdk_ok(MDK_NET_TAG(port));
}

/* netTcpAccept : listening fd -> Result String Int (accepted connection fd; blocks). */
long long mdk_net_tcp_accept(long long lis_tagged) {
  mdk_performed_extern("netTcpAccept", 0);
  mdk_socket *s = mdk_socket_acquire(lis_tagged);
  if (!s) return mdk_err_errno(EBADF);
  int c = mdk_net_accept_wait(s->fd);
  int err = mdk_socket_release(s, c < 0 ? errno : 0);
  if (err) {
    if (c >= 0) close(c);
    return mdk_err_errno(err);
  }
#ifdef SO_NOSIGPIPE
  { int on = 1; setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on); }
#endif
  long long opened = mdk_socket_open(c);
  return opened ? mdk_ok(opened) : mdk_err_errno(errno);
}

/* netSend : fd -> Array Int -> Result String Int (count written).
 * Array cell = [len (raw), tagged byte...]; untag each byte to 0..255. */
long long mdk_net_send(long long fd_tagged, long long arr) {
  mdk_performed_extern("netSend", 0);
  const long long *a = (const long long *)arr;
  long long n = a[0];
  unsigned char *buf = (unsigned char *)mdk_alloc_private(n ? n : 1);
  for (long long i = 0; i < n; i++) buf[i] = (unsigned char)((a[i + 1] >> 1) & 0xFF);
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  ssize_t w = mdk_net_send_wait(s->fd, buf, (size_t)n);
  int err = mdk_socket_release(s, w < 0 ? errno : 0);
  if (err) return mdk_err_errno(err);
  return mdk_ok(MDK_NET_TAG((long long)w));
}

/* netSendFrom : fd -> Array Int -> offset -> Result String Int.
 * Blocking netSend from a clamped offset, copying at most one chunk per call. */
#define MDK_SEND_CHUNK 65536
long long mdk_net_send_from(long long fd_tagged, long long arr, long long off_tagged) {
  mdk_performed_extern("netSendFrom", 0);
  const long long *a = (const long long *)arr;
  long long len = a[0];
  long long off = off_tagged >> 1;
  if (off < 0) off = 0;
  if (off > len) off = len;
  long long n = len - off;
  if (n > MDK_SEND_CHUNK) n = MDK_SEND_CHUNK;
  unsigned char *buf = (unsigned char *)mdk_alloc_private(n ? n : 1);
  for (long long i = 0; i < n; i++) buf[i] = (unsigned char)((a[off + i + 1] >> 1) & 0xFF);
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  ssize_t w = mdk_net_send_wait(s->fd, buf, (size_t)n);
  int err = mdk_socket_release(s, w < 0 ? errno : 0);
  if (err) return mdk_err_errno(err);
  return mdk_ok(MDK_NET_TAG((long long)w));
}

/* netRecv : fd -> maxBytes -> Result String (Array Int).  Empty Array = EOF/peer-closed.
 * Array cell = [len (raw), tagged byte...] matching mdk_read_file_bytes. */
long long mdk_net_recv(long long fd_tagged, long long max_tagged) {
  mdk_performed_extern("netRecv", 0);
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  long long max, settled = mdk_net_recv_count(s, max_tagged, &max);
  if (settled == 1) {
    long long *none = (long long *)mdk_alloc(8);
    none[0] = 0;
    return mdk_ok((long long)none);
  }
  if (settled) return settled;
  unsigned char *buf = (unsigned char *)mdk_alloc_private(max);
  ssize_t r = mdk_net_recv_wait(s->fd, buf, (size_t)max);
  int err = mdk_socket_release(s, r < 0 ? errno : 0);
  if (err) return mdk_err_errno(err);
  long long *cell = (long long *)mdk_alloc(8 * (r + 1));
  cell[0] = (long long)r;
  for (ssize_t i = 0; i < r; i++) cell[i + 1] = (((long long)buf[i]) << 1) | 1;
  return mdk_ok((long long)cell);
}

/* netShutdown : fd -> how (0=read,1=write,2=both) -> Result String Unit. */
long long mdk_net_shutdown(long long fd_tagged, long long how_tagged) {
  mdk_performed_extern("netShutdown", 0);
  int how = MDK_NET_UNTAG(how_tagged);
  int sw = how == 0 ? SHUT_RD : (how == 1 ? SHUT_WR : SHUT_RDWR);
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  int err = shutdown(s->fd, sw) != 0 && errno != ENOTCONN ? errno : 0;
  err = mdk_socket_release(s, err);
  if (err) return mdk_err_errno(err);
  return mdk_ok(1);  /* Ok () */
}

/* netClose : socket -> Result String Unit.  Closing one that is already closed
 * is Ok and does nothing.  The handle is dead when this returns; the descriptor
 * is closed when the last call on it does.  A call blocked on it is woken by the
 * shutdown. */
long long mdk_net_close(long long fd_tagged) {
  mdk_performed_extern("netClose", 0);
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_ok(1);
  if (mdk_handle_remove(&mdk_sockets, &s->handle) > 1) shutdown(s->fd, SHUT_RDWR);
  int err = mdk_socket_drop(s, NULL);
  return err ? mdk_err_errno(err) : mdk_ok(1);
}

/* netSetTimeout : fd -> milliseconds (0=blocking) -> Result String Unit.
 * Installs SO_RCVTIMEO + SO_SNDTIMEO so a hung peer surfaces as a Result Err. */
long long mdk_net_set_timeout(long long fd_tagged, long long ms_tagged) {
  mdk_performed_extern("netSetTimeout", 0);
  long long ms = ms_tagged >> 1;
  if (ms < 0) return mdk_err_token("EINVAL", mdk_str_cstr("timeout is negative"));
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  struct timeval tv;
  tv.tv_sec = ms / 1000;
  tv.tv_usec = (ms % 1000) * 1000;
  int err = setsockopt(s->fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv) != 0 ||
            setsockopt(s->fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv) != 0 ? errno : 0;
  err = mdk_socket_release(s, err);
  if (err) return mdk_err_errno(err);
  return mdk_ok(1);  /* Ok () */
}

/* ── Readiness shims for the async runtime (ASYNC-RUNTIME-DESIGN.md §4.2) ─────
 * The scheduler in stdlib/async.mdk parks a task on a descriptor and makes ONE
 * poll(2) call when nothing is runnable.  These shims are exactly the syscalls
 * Medaka cannot make itself: poll, O_NONBLOCK, and would-block-aware
 * accept/recv/send.  Would-block is `Ok None`; `Ok (Some x)` carries the same
 * payload the blocking sibling returns; `Err` is real errno text.  All buffers
 * are GC-allocated like the blocking shims above.  POSIX only, so one code
 * path serves Linux and macOS. */

/* ── Signals ──────────────────────────────────────────────────────────────────
 * This block alone decides what SIGHUP, SIGINT, SIGTERM, SIGUSR1, SIGUSR2 and
 * SIGWINCH do. Two things may ask for one: a watch (`signalWatchRaw`, the
 * `signal` module) and the stdio byte channel (runtime/medaka_stdio.c, for the
 * first three). A signal gets `mdk_signal_note` when the first of them asks for
 * it and its default effect back when the last one leaves.
 *
 * When a signal arrives, every open watch that asked for it gets it; else an
 * open channel that holds it does; else it has its default effect.
 *
 * The default effect of a SIGINT or SIGTERM here is that the process writes
 * what it has printed and then dies of the signal (mdk_signal_end, below), so
 * those two have this handler from the program's first step on, asked for or
 * not.  A program with foreign code, and a process the runtime forks without an
 * exec, have the system's own default.
 *
 * Only a signal with its default effect is taken. One that is ignored stays
 * ignored, so `nohup` works, and is never reported. One that has another
 * handler in the process keeps that handler.
 *
 * Ending signals: when a SIGHUP, SIGINT or SIGTERM has waited in a watch, or
 * been held by the channel, for three seconds, the next one has its default
 * effect at once, so a program that has stopped looking can still be stopped.
 * Clients send SIGINT and then SIGTERM, and a wrapper forwards a signal its
 * process group already had, so those that come sooner are not counted.
 *
 * The handler may interrupt any thread, the launch worker of
 * runtime/medaka_process.c included, and may run on several at once. It makes
 * system calls that are allowed in a handler, reads and writes the lock-free
 * atomics below, and puts `errno` back. Watches and the channel are opened and
 * closed only by the program's own thread, so what can happen is a handler that
 * runs, or is suspended, across those calls:
 *  - A watch is one word: what waits, what it asked for, whether it is open and
 *    when the first ending signal began to wait. The handler adds to it with a
 *    compare and exchange, so a watch that closed meanwhile is left alone, and
 *    one that reused the slot is told only of signals it asked for.
 *  - The word is written before the handler is installed, and cleared before
 *    the default effect is put back. A signal that finds nobody in either gap
 *    has its default effect, as one before the opening or after the closing.
 *  - The bit is set before the byte is written, and a taker empties the pipe
 *    before it takes the bits. So no signal waits without a byte; a byte can be
 *    left with nothing waiting, and wakes the reader once for nothing. A child
 *    between fork and exec shares the pipe and not the word, so a signal meant
 *    for the child does the same.
 *  - A pipe is never closed, only reused by a later watch in the same slot. A
 *    closed descriptor's number could belong to another file by the time a
 *    suspended handler writes to it.
 *  - Two handlers may both find the three seconds over. Both restore the
 *    default effect and raise, and the first raise ends the process.
 * Not covered, because nothing in the runtime does it: another handler installed
 * for one of these signals between the look at its present effect and the
 * change. `mdk_vm_interrupt_arm` (runtime/vm/budget.c) does take SIGINT, but
 * only around an input of a VM session, where no watch or channel can open. */
#if ATOMIC_LLONG_LOCK_FREE != 2 || ATOMIC_INT_LOCK_FREE != 2
#error "the signal handler needs lock-free atomics"
#endif

/* The bit of a signal is its index here, which is also the order of the
   constructors of `signal.Signal`. The ending signals come first. */
static const int mdk_signal_numbers[] = {SIGHUP, SIGINT, SIGTERM, SIGUSR1, SIGUSR2, SIGWINCH};
static const char *const mdk_signal_names[] = {"SIGHUP", "SIGINT", "SIGTERM", "SIGUSR1", "SIGUSR2", "SIGWINCH"};
#define MDK_SIGNALS 6
#define MDK_SIGNAL_SET ((1 << MDK_SIGNALS) - 1)
#define MDK_SIGNAL_ENDING 7
#define MDK_SIGNAL_WATCHES 16

#ifdef MDK_PROCESS_TESTING
static volatile long long mdk_signal_grace_ms = 3000;
void mdk_signal_test_grace(long long ms) { mdk_signal_grace_ms = ms; }
#else
enum { mdk_signal_grace_ms = 3000 };
#endif

/* A watch's word, low bits first: the signals that wait, those it asked for,
   whether it is open, and the millisecond at which the first ending signal
   that still waits arrived, or 0. */
#define MDK_WATCH_WAITING(w) ((int)((w) & MDK_SIGNAL_SET))
#define MDK_WATCH_ASKED(w) ((int)(((w) >> 8) & MDK_SIGNAL_SET))
#define MDK_WATCH_OPEN 0x8000LL
#define MDK_WATCH_SINCE(w) ((w) >> 16)
#define MDK_WATCH_EMPTY(asked) (MDK_WATCH_OPEN | (long long)(asked) << 8)
static struct {
  atomic_llong word;
  int has_pipe, read_fd, write_fd; /* set once, before the word first is */
} mdk_signal_watches[MDK_SIGNAL_WATCHES];

/* The signals an open channel holds, and the first it was asked to end by: the
   millisecond it came at above its number in the low byte, or 0. */
static atomic_int mdk_signal_channel_holds;
static atomic_llong mdk_signal_channel_first;

static long long mdk_signal_now_ms(void) {
  struct timespec t = {0, 0};
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000 + 1;
}

static void mdk_signal_note(int sig, siginfo_t *info, void *back);
static void mdk_signal_set_default(int sig) {
  struct sigaction dfl;
  memset(&dfl, 0, sizeof dfl);
  dfl.sa_handler = SIG_DFL;
  sigemptyset(&dfl.sa_mask);
  sigaction(sig, &dfl, NULL);
}

/* ── An end by SIGINT or SIGTERM ──
 *
 * One thread writes standard output: the program's, and before it starts and
 * after it has returned the process's first (mdk_stdout_thread).  Only that
 * thread ends the process, so that nothing is printed while the last of the
 * output is written.  A handler on another thread passes the signal on.
 *
 * On that thread the handler has interrupted either the program, and then
 * libc's record of the unwritten output can be read and is written here, or
 * one of the runtime's libc calls on stdout, or the report of a fault.  Then the
 * handler returns, and mdk_stdout_leave ends the process once the call is done,
 * or the fault's report does.
 *
 * Each can wait on a full pipe for as long as its reader likes, so an alarm
 * goes off a second after the signal and the process dies of the signal
 * there, whatever it is doing: every byte has been given to write(2) once, in
 * order, so a write cut off leaves the start of the output.
 *
 * SIGALRM is taken only now, when nothing of the program is to run again.  A
 * program can be started with it blocked, so the handler unblocks it, for
 * itself and for the code it returns to. */
enum { MDK_SIGNAL_END_SECONDS = 1 };
static _Atomic(pthread_t) mdk_stdout_thread;
static volatile pid_t mdk_signal_end_process;
static volatile int mdk_signal_end_set;
/* The first such signal to arrive, or 0. */
static atomic_int mdk_signal_end_asked;

static _Noreturn void mdk_signal_die(int sig) {
  sigset_t one;
  mdk_signal_set_default(sig);
  sigemptyset(&one);
  sigaddset(&one, sig);
  pthread_sigmask(SIG_UNBLOCK, &one, NULL);
  raise(sig);
  /* The first process of a container does not die of a signal. */
  _exit(128 + sig);
}

static void mdk_signal_end_late(int alarm) {
  (void)alarm;
  mdk_signal_die(atomic_load(&mdk_signal_end_asked));
}

static void mdk_stdout_end_now(void) {
  mdk_stdout_raw_all(1);
  mdk_signal_die(atomic_load(&mdk_stdout_ending));
}

/* On the thread that writes standard output, once. */
static void mdk_signal_end_here(int in_handler) {
  int none = 0;
  if (!atomic_compare_exchange_strong(&mdk_stdout_ending, &none, atomic_load(&mdk_signal_end_asked)))
    return;
  if (in_handler && (mdk_stdout_busy || mdk_stdout_taken)) return;
  mdk_stdout_end_now();
}

/* `back` is the context the handler returns to. */
static void mdk_signal_end(int sig, ucontext_t *back) {
  int none = 0;
  sigset_t alarm;
  if (atomic_compare_exchange_strong(&mdk_signal_end_asked, &none, sig)) {
    struct sigaction late;
    struct itimerval once = {{0, 0}, {MDK_SIGNAL_END_SECONDS, 0}};
    memset(&late, 0, sizeof late);
    sigemptyset(&late.sa_mask);
    /* An alarm that waits since before the signal is dropped. */
    late.sa_handler = SIG_IGN;
    sigaction(SIGALRM, &late, NULL);
    late.sa_handler = mdk_signal_end_late;
    sigaction(SIGALRM, &late, NULL);
    setitimer(ITIMER_REAL, &once, NULL);
  }
  sigemptyset(&alarm);
  sigaddset(&alarm, SIGALRM);
  sigdelset(&back->uc_sigmask, SIGALRM);
  pthread_sigmask(SIG_UNBLOCK, &alarm, NULL);
  pthread_t writer = atomic_load(&mdk_stdout_thread);
  if (pthread_equal(pthread_self(), writer)) mdk_signal_end_here(1);
  else pthread_kill(writer, sig);
}

static int mdk_signal_present(int sig);
static void mdk_signal_take(int set);

/* Whether no foreign code can be running when a signal arrives.  The runtime
 * does not see a call into foreign code, so the answer is the whole program's:
 * the profile of a built binary has a line for it.  A binary with no profile
 * (`--no-confine`) tells nothing.  An interpreter runs none, and says so itself
 * (mdk_signal_end_interpreted). */
static int mdk_signal_end_known(void) {
  const char *profile = &mdk_program_profile[0];
  return profile && &mdk_program_confine_hook && mdk_program_confine_hook
         && !mdk_profile_has(profile, 'F');
}

/* Called by the program's thread before its first step, and by an interpreter
 * before the first step of each program it runs. */
static void mdk_signal_end_install(void) {
  if (mdk_signal_end_process == getpid()) return;
  atomic_store(&mdk_stdout_thread, pthread_self());
  mdk_signal_end_process = getpid();
  int set = 0;
  for (int i = 0; i < MDK_SIGNALS; i++)
    if ((mdk_signal_numbers[i] == SIGINT || mdk_signal_numbers[i] == SIGTERM)
        && mdk_signal_present(mdk_signal_numbers[i]) == 0) set |= 1 << i;
  mdk_signal_end_set = set;
  mdk_signal_take(set);
}

void mdk_signal_end_interpreted(void) { mdk_signal_end_install(); }

/* The program's thread has printed its last and hands the output to `next`.
 * A signal passed to it since and not yet delivered would be lost with it. */
static void mdk_signal_end_hand_over(pthread_t next) {
  atomic_store(&mdk_stdout_thread, next);
  if (atomic_load(&mdk_signal_end_asked)) mdk_signal_end_here(0);
}

/* In a handler the signal is blocked, so it ends the process on return. The
   default effect of SIGWINCH is none. */
static void mdk_signal_default_effect(int sig, ucontext_t *back) {
  if (sig == SIGWINCH) return;
  for (int i = 0; i < MDK_SIGNALS; i++)
    if (mdk_signal_numbers[i] == sig && (mdk_signal_end_set >> i & 1)
        && getpid() == mdk_signal_end_process) {
      mdk_signal_end(sig, back);
      return;
    }
  mdk_signal_set_default(sig);
  raise(sig);
}

static void mdk_signal_note(int sig, siginfo_t *info, void *back) {
  (void)info;
  int saved = errno, bit = 0, seen = 0, insisted = 0;
  long long now = mdk_signal_now_ms();
  for (int i = 0; i < MDK_SIGNALS; i++)
    if (mdk_signal_numbers[i] == sig) bit = 1 << i;
  int ending = bit & MDK_SIGNAL_ENDING;
  for (int i = 0; ending && i < MDK_SIGNAL_WATCHES; i++) {
    long long w = atomic_load(&mdk_signal_watches[i].word);
    if ((MDK_WATCH_ASKED(w) & bit) && MDK_WATCH_SINCE(w) &&
        now - MDK_WATCH_SINCE(w) >= mdk_signal_grace_ms) insisted = 1;
  }
  for (int i = 0; !insisted && i < MDK_SIGNAL_WATCHES; i++) {
    long long w = atomic_load(&mdk_signal_watches[i].word);
    while (MDK_WATCH_ASKED(w) & bit) {
      long long next = w | bit;
      if (ending && !MDK_WATCH_SINCE(w)) next |= now << 16;
      if (!atomic_compare_exchange_weak(&mdk_signal_watches[i].word, &w, next)) continue;
      unsigned char byte = 1;
      ssize_t ignored = write(mdk_signal_watches[i].write_fd, &byte, 1);
      (void)ignored; /* a full pipe is readable already */
      seen = 1;
      break;
    }
  }
  if (!seen && !insisted && (atomic_load(&mdk_signal_channel_holds) & bit)) {
    long long first = 0;
    if (atomic_compare_exchange_strong(&mdk_signal_channel_first, &first, now << 8 | sig) ||
        now - (first >> 8) < mdk_signal_grace_ms) seen = 1;
  }
  if (!seen) mdk_signal_default_effect(sig, back);
  errno = saved;
}

/* What a signal does now: 0 its default effect, 1 this block's handler, 2
   nothing (it is ignored), 3 another handler. */
static int mdk_signal_present(int sig) {
  struct sigaction now;
  if (sigaction(sig, NULL, &now)) return 3;
  if (now.sa_flags & SA_SIGINFO) return now.sa_sigaction == mdk_signal_note ? 1 : 3;
  if (now.sa_handler == SIG_DFL) return 0;
  return now.sa_handler == SIG_IGN ? 2 : 3;
}
static void mdk_signal_take(int set) {
  struct sigaction ours;
  memset(&ours, 0, sizeof ours);
  ours.sa_sigaction = mdk_signal_note;
  sigemptyset(&ours.sa_mask);
  /* The runtime's own reads and writes do not expect to be cut short. */
  ours.sa_flags = SA_RESTART | SA_SIGINFO;
  for (int i = 0; i < MDK_SIGNALS; i++)
    if ((set >> i & 1) && mdk_signal_present(mdk_signal_numbers[i]) == 0)
      sigaction(mdk_signal_numbers[i], &ours, NULL);
}
/* Called once the one who leaves no longer asks for the signals of `set`. */
static void mdk_signal_give_back(int set) {
  set &= ~atomic_load(&mdk_signal_channel_holds);
  if (getpid() == mdk_signal_end_process) set &= ~mdk_signal_end_set;
  for (int i = 0; i < MDK_SIGNAL_WATCHES; i++)
    set &= ~MDK_WATCH_ASKED(atomic_load(&mdk_signal_watches[i].word));
  for (int i = 0; i < MDK_SIGNALS; i++)
    if ((set >> i & 1) && mdk_signal_present(mdk_signal_numbers[i]) == 1)
      mdk_signal_set_default(mdk_signal_numbers[i]);
}

/* The channel's part, declared in medaka_runtime.h. */
int mdk_signal_channel_asked(void) {
  return (int)(atomic_load(&mdk_signal_channel_first) & 0xff);
}
void mdk_signal_channel_open(void) {
  if (mdk_signal_channel_asked()) return;
  int holds = 0;
  for (int i = 0; i < MDK_SIGNALS; i++)
    if ((MDK_SIGNAL_ENDING >> i & 1) && mdk_signal_present(mdk_signal_numbers[i]) <= 1) holds |= 1 << i;
  atomic_store(&mdk_signal_channel_holds, holds);
  mdk_signal_take(holds);
}
void mdk_signal_channel_close(void) {
  mdk_signal_give_back(atomic_exchange(&mdk_signal_channel_holds, 0));
}
void mdk_signal_end_as(int sig) {
  if (mdk_signal_present(sig) == 1) mdk_signal_set_default(sig);
  raise(sig);
}

static int mdk_signal_make_pipe(int slot) {
  int ends[2];
  if (mdk_signal_watches[slot].has_pipe) return 0;
  if (pipe(ends) != 0) return errno;
  for (int i = 0; i < 2; i++) {
    int flags = fcntl(ends[i], F_GETFL, 0), fdflags = fcntl(ends[i], F_GETFD, 0);
    if (flags < 0 || fdflags < 0 || fcntl(ends[i], F_SETFL, flags | O_NONBLOCK) != 0 ||
        fcntl(ends[i], F_SETFD, fdflags | FD_CLOEXEC) != 0) {
      int err = errno;
      close(ends[0]); close(ends[1]);
      return err;
    }
  }
  mdk_signal_watches[slot].read_fd = ends[0];
  mdk_signal_watches[slot].write_fd = ends[1];
  mdk_signal_watches[slot].has_pipe = 1;
  return 0;
}
static void mdk_signal_drain(int slot) {
  char bytes[64];
  while (read(mdk_signal_watches[slot].read_fd, bytes, sizeof bytes) == (ssize_t)sizeof bytes) {}
}
/* The open watch whose descriptor `fd_tagged` is, or -1. */
static int mdk_signal_slot(long long fd_tagged) {
  for (int i = 0; i < MDK_SIGNAL_WATCHES; i++)
    if ((atomic_load(&mdk_signal_watches[i].word) & MDK_WATCH_OPEN) &&
        mdk_signal_watches[i].read_fd == (int)(fd_tagged >> 1)) return i;
  return -1;
}

/* signalWatchRaw : Int -> Result String Int
 * Opens a watch for a set of signals, given as bits, and answers the descriptor
 * that is readable while one of them waits. The descriptor names the watch. */
long long mdk_signal_watch(long long set_tagged) {
  mdk_performed_extern("signalWatchRaw", 0);
  mdk_session_withheld("take over signal handling", MDK_SESSION_BUILD_INSTEAD);
  int asked = (int)(set_tagged >> 1) & MDK_SIGNAL_SET, slot = 0;
  for (int i = 0; i < MDK_SIGNALS; i++) {
    if (!(asked >> i & 1)) continue;
    int present = mdk_signal_present(mdk_signal_numbers[i]);
    if (present == 2) asked &= ~(1 << i);
    if (present == 3)
      return mdk_err_token("EBUSY", mdk_string_append(mdk_str_cstr(mdk_signal_names[i]),
                                                      mdk_str_cstr(" already has a handler in this process")));
  }
  while (slot < MDK_SIGNAL_WATCHES && (atomic_load(&mdk_signal_watches[slot].word) & MDK_WATCH_OPEN)) slot++;
  if (slot == MDK_SIGNAL_WATCHES)
    return mdk_err_token("EBUSY", mdk_str_cstr("16 signal watches are already open"));
  int err = mdk_signal_make_pipe(slot);
  if (err) return mdk_err_errno(err);
  mdk_signal_drain(slot);
  atomic_store(&mdk_signal_watches[slot].word, MDK_WATCH_EMPTY(asked));
  mdk_signal_take(asked);
  return mdk_ok((long long)mdk_signal_watches[slot].read_fd << 1 | 1);
}

/* signalPendingRaw : Int -> Bool -> Int
 * The signals that wait in a watch, as bits, taken when the Bool says so. With
 * nothing waiting the pipe is emptied either way, so that a byte left behind
 * wakes a reader once. */
long long mdk_signal_pending(long long fd_tagged, long long take_tagged) {
  mdk_performed_extern("signalPendingRaw", 0);
  int slot = mdk_signal_slot(fd_tagged);
  if (slot < 0) return 1;
  atomic_llong *word = &mdk_signal_watches[slot].word;
  long long w = atomic_load(word);
  if ((take_tagged >> 1) || !MDK_WATCH_WAITING(w)) mdk_signal_drain(slot);
  w = (take_tagged >> 1) ? atomic_exchange(word, MDK_WATCH_EMPTY(MDK_WATCH_ASKED(w))) : atomic_load(word);
  return (long long)MDK_WATCH_WAITING(w) << 1 | 1;
}

/* signalUnwatchRaw : Int -> Unit
 * Closes a watch. A signal it had not reported is dropped. */
void mdk_signal_unwatch(long long fd_tagged) {
  mdk_performed_extern("signalUnwatchRaw", 0);
  int slot = mdk_signal_slot(fd_tagged);
  if (slot < 0) return;
  mdk_signal_give_back(MDK_WATCH_ASKED(atomic_exchange(&mdk_signal_watches[slot].word, 0)));
}

/* One wait of an ioPoll call: its descriptor, or -1 for none, the events it asks
 * for, and its place in what poll(2) is given. */
struct mdk_poll_entry { int fd; short events; int at; };

/* Fills `out` with one pollfd for each descriptor of the entries, asking for
 * what any of them asks for, and answers how many there are.  poll(2) refuses a
 * list longer than the limit on open files, and several tasks can wait on one
 * socket, so a program within its limit would be refused without this. */
static nfds_t mdk_poll_merge(struct mdk_poll_entry *entries, long long n, struct pollfd *out) {
  size_t slots = 16;
  while (slots < (size_t)n * 2) slots *= 2;
  int *place = (int *)mdk_alloc_private(slots * sizeof *place); /* zeroed: 0 is a free slot */
  int count = 0;
  for (long long i = 0; i < n; i++) {
    int fd = entries[i].fd;
    if (fd < 0) continue;
    size_t slot = ((size_t)(unsigned)fd * 2654435761u) & (slots - 1);
    while (place[slot] && out[place[slot] - 1].fd != fd) slot = (slot + 1) & (slots - 1);
    if (!place[slot]) {
      out[count] = (struct pollfd){.fd = fd};
      place[slot] = ++count;
    }
    entries[i].at = place[slot] - 1;
    out[entries[i].at].events |= entries[i].events;
  }
  return (nfds_t)count;
}

/* ioPoll : Array Int -> Array Int -> Int -> Result String (Array Int)
 * fds and interests are parallel arrays (interest bit 1 = readable, bit 2 =
 * writable); timeout is milliseconds (-1 = wait forever).  Returns one
 * readiness word per fd: bit 1 readable, bit 2 writable.  An error or hangup
 * condition marks the fd readable AND writable so the parked task retries its
 * syscall and surfaces the error through the ordinary Result path.
 *
 * An fd is a socket's token (`socketFd`), looked up here, or the number of a
 * descriptor: a child's pipe, a signal watch, the stdio channel.  A socket that
 * is closed, before the wait or during it, is ready both ways, and so is a
 * number no descriptor can have.  A negative number is never ready. */
long long mdk_io_poll(long long fds_arr, long long ints_arr, long long timeout_tagged) {
  mdk_performed_extern("ioPoll", 0);
  mdk_stdout_sync();
  const long long *fds = (const long long *)fds_arr;
  const long long *ints = (const long long *)ints_arr;
  long long n = fds[0];
  if (ints[0] != n) return mdk_err_token("EINVAL", mdk_str_cstr("ioPoll: fds and interests differ in length"));
  /* A wait past what poll(2) can be told ends early, and the caller asks again. */
  long long limit = timeout_tagged >> 1;
  int timeout = limit < 0 ? -1 : limit > INT_MAX ? INT_MAX : (int)limit;
  struct pollfd *pfds = (struct pollfd *)mdk_alloc_private(sizeof(struct pollfd) * (n ? n : 1));
  struct mdk_poll_entry *entries =
    (struct mdk_poll_entry *)mdk_alloc_private(sizeof(struct mdk_poll_entry) * (n ? n : 1));
  mdk_socket **held = (mdk_socket **)mdk_alloc_private(sizeof(mdk_socket *) * (n ? n : 1));
  long long *cell = (long long *)mdk_alloc(8 * (n + 1));
  cell[0] = n;
  pthread_mutex_lock(&mdk_sockets.lock);
  for (long long i = 0; i < n; i++) {
    long long interest = ints[i + 1] >> 1, fd = fds[i + 1] >> 1;
    held[i] = fd < MDK_SOCKET_FIRST_TOKEN ? NULL
      : (mdk_socket *)mdk_handle_acquire_locked(&mdk_sockets, fd);
    int gone = fd > INT_MAX && !held[i];
    if (gone) timeout = 0;
    cell[i + 1] = gone ? 3 : 0;
    entries[i].fd = held[i] ? held[i]->fd : fd < 0 || gone ? -1 : (int)fd;
    entries[i].events = held[i] && held[i]->looking_up ? POLLIN
      : (short)(((interest & 1) ? POLLIN : 0) | ((interest & 2) ? POLLOUT : 0));
  }
  pthread_mutex_unlock(&mdk_sockets.lock);
  nfds_t distinct = mdk_poll_merge(entries, n, pfds);
  int rc = poll(pfds, distinct, timeout);
  int err = rc < 0 && errno != EINTR ? errno : 0;
  for (long long i = 0; i < n; i++) {
    long long ready = cell[i + 1];
    if (rc > 0 && entries[i].fd >= 0) {
      short re = pfds[entries[i].at].revents & (entries[i].events | POLLERR | POLLHUP | POLLNVAL);
      if (re & (POLLIN | POLLPRI)) ready |= 1;
      if (re & POLLOUT) ready |= 2;
      if (re & (POLLERR | POLLHUP | POLLNVAL)) ready |= 3;
    }
    if (held[i] && mdk_socket_release(held[i], 0)) ready = 3;
    cell[i + 1] = (ready << 1) | 1;
  }
  return err ? mdk_err_errno(err) : mdk_ok((long long)cell);
}

/* ── The pool ────────────────────────────────────────────────────────────────
 * A few threads that make the system calls of a file operation which can wait
 * without limit, so that the program's thread, and with it every task of
 * `async.run`, goes on meanwhile (docs/design/ASYNC-RUNTIME-V3-DESIGN.md §3).
 *
 * An operation given to the pool is a job: a malloc'd record of descriptors,
 * numbers and raw addresses.  The program's thread makes it (start), a thread
 * of the pool runs the parts of it that wait, and the program's thread lands
 * it, inside `ioWatch`, and builds its result when the task asks (take).
 *
 * The threads are not the collector's.  They are made by `pthread_create`
 * itself with every signal blocked, call no allocator of the collector's,
 * build no value and run no code of the program.  The only collected memory
 * one touches is the bytes of a pointer-free cell which the program's thread
 * allocated and which a ticket keeps: the collector does not move a cell, does
 * not read a pointer-free one and protects no page (see mdk_gc_generational),
 * so a read(2) into one is safe whatever the collector is doing.
 *
 * A ticket is what the task holds for its job, a private cell which only the
 * program's thread reads or writes.  It is on a list the collector scans from
 * the moment a thread may touch its cells until the job has landed; after
 * that only the task keeps it, so a result nobody takes is collected.
 *
 * A job has a number in a range of its own, above every socket's token, which
 * `ioWatch` takes where it takes a descriptor: the wait is over when the job
 * has landed, and a wait on a number that names no job in flight is over at
 * once.  The first number of the range stands for the pool's room.  A thread
 * that finishes a job puts it on the done list and writes the wake descriptor,
 * which a watch set with such a wait gives the kernel.  The descriptor is
 * readable exactly while the done list holds a job: both change with the
 * pool's lock held.
 *
 * MEDAKA_IO_THREADS is the most threads there are, 16 unless it says, and 0
 * runs a job inside its start on the program's thread, which is what a target
 * without threads does.  Four jobs for each thread can be in flight, since a
 * job holds a descriptor, and a start beyond that is told there is no room.
 * A thread is made for each queued job beyond the idle threads, and ends
 * when it has waited ten seconds without being woken.  A thread made and not
 * yet waiting is not counted as idle, so more threads can be made than there
 * are jobs, never more than the most.
 *
 * A job that is done keeps its place until the program's thread lands it, in
 * `ioWatch` or at the next start, whatever that start answers, and one
 * cancelled with a thread at work keeps its file until then too: a program
 * that cancels and never comes back to the pool holds those descriptors, at
 * most one for each place. */
#define MDK_JOB_FIRST (1LL << 48)
enum {
  MDK_POOL_THREADS = 16,
  MDK_POOL_THREADS_MOST = 256,
  MDK_POOL_JOBS_A_THREAD = 4,
  MDK_POOL_IDLE_SECONDS = 10,
  MDK_POOL_STACK = 256 * 1024
};

enum mdk_job_state { MDK_JOB_QUEUED, MDK_JOB_RUNNING, MDK_JOB_DONE };

struct mdk_ticket;
struct mdk_job {
  struct mdk_read read;
  enum mdk_job_state state;   /* changes with the pool's lock held */
  int filling;                /* the file is open and its cell made: what is left is to fill it */
  int abandoned;              /* cancelled with a thread at work on it: it lands as nothing */
  long long number;
  struct mdk_ticket *ticket;
  struct mdk_job *next;       /* in the queue, or in the done list */
};

struct mdk_job_list { struct mdk_job *first, *last; long long count; };

enum mdk_ticket_state {
  MDK_TICKET_FLYING,
  MDK_TICKET_LANDED,
  MDK_TICKET_TAKEN,
  MDK_TICKET_CANCELLED
};

struct mdk_ticket {
  struct mdk_ticket *next, *previous;  /* the tickets whose cells a thread may touch */
  const void *mark;           /* the address of mdk_ticket_mark: no other block holds it */
  enum mdk_ticket_state state;
  long long number;
  long long path;             /* the path's text again, in a pointer-free cell of the heap */
  char *cell;                 /* the cell a thread fills */
  struct mdk_read read;       /* the job's, once it has landed */
};
static const char mdk_ticket_mark;

static struct {
  pthread_mutex_t lock;
  pthread_cond_t work;
  struct mdk_job_list queue, done;
  int threads, idle;          /* made since the last retirement */
  unsigned long long epoch;   /* a thread made before the last retirement ends before its next job */
  int wake[2];                /* read from and written to: one eventfd, or a pipe's ends */
  /* The rest is the program's thread's alone. */
  int most;                   /* threads at most, or -1 before the first start has asked */
  long long places;           /* jobs in flight at most */
  struct mdk_job **flying;    /* by place */
  long long *turns;           /* how often each place has been given out */
  long long flying_count, next_place;
  struct mdk_ticket *tickets;
} mdk_pool = {.lock = PTHREAD_MUTEX_INITIALIZER, .work = PTHREAD_COND_INITIALIZER,
              .wake = {-1, -1}, .most = -1};

static void mdk_job_list_push(struct mdk_job_list *list, struct mdk_job *job) {
  job->next = NULL;
  if (list->last) list->last->next = job;
  else list->first = job;
  list->last = job;
  list->count++;
}

static struct mdk_job *mdk_job_list_pop(struct mdk_job_list *list) {
  struct mdk_job *job = list->first;
  if (!job) return NULL;
  list->first = job->next;
  if (!list->first) list->last = NULL;
  list->count--;
  return job;
}

/* Whether the job was in the list, and so is no longer. */
static int mdk_job_list_remove(struct mdk_job_list *list, struct mdk_job *job) {
  struct mdk_job *before = NULL, *each = list->first;
  while (each && each != job) { before = each; each = each->next; }
  if (!each) return 0;
  if (before) before->next = job->next;
  else list->first = job->next;
  if (list->last == job) list->last = before;
  list->count--;
  return 1;
}

/* The part of a job that waits. */
static void mdk_job_run(struct mdk_job *job) {
  if (job->filling) mdk_read_fill(&job->read);
  else mdk_read_open(&job->read);
}

/* With the pool's lock held. */
static void mdk_job_done_locked(struct mdk_job *job) {
  job->state = MDK_JOB_DONE;
  int first = !mdk_pool.done.first;
  mdk_job_list_push(&mdk_pool.done, job);
  if (!first) return;
#ifdef __linux__
  uint64_t one = 1;
  if (write(mdk_pool.wake[1], &one, sizeof one) < 0) return;
#else
  if (write(mdk_pool.wake[1], "", 1) < 0) return;
#endif
}

static void *mdk_pool_thread(void *made_in) {
  unsigned long long epoch = (unsigned long long)(uintptr_t)made_in;
  pthread_mutex_lock(&mdk_pool.lock);
  for (;;) {
    int idled = 0;
    while (epoch == mdk_pool.epoch && !mdk_pool.queue.first && !idled) {
      struct timespec until;
      clock_gettime(CLOCK_REALTIME, &until);
      until.tv_sec += MDK_POOL_IDLE_SECONDS;
      mdk_pool.idle++;
      idled = pthread_cond_timedwait(&mdk_pool.work, &mdk_pool.lock, &until) == ETIMEDOUT;
      /* A retirement counted the threads again from none. */
      if (epoch == mdk_pool.epoch) mdk_pool.idle--;
    }
    if (epoch != mdk_pool.epoch || !mdk_pool.queue.first) break;
    struct mdk_job *job = mdk_job_list_pop(&mdk_pool.queue);
    job->state = MDK_JOB_RUNNING;
    pthread_mutex_unlock(&mdk_pool.lock);
    mdk_job_run(job);
    pthread_mutex_lock(&mdk_pool.lock);
    mdk_job_done_locked(job);
  }
  if (epoch == mdk_pool.epoch) mdk_pool.threads--;
  pthread_mutex_unlock(&mdk_pool.lock);
  return NULL;
}

/* `pthread_create` itself, as mdk_lookup_spawn has it and for its reason. */
#pragma push_macro("pthread_create")
#undef pthread_create
static int mdk_pool_spawn(unsigned long long epoch) {
  pthread_attr_t attr;
  pthread_t thread;
  sigset_t every, before;
  int err = pthread_attr_init(&attr);
  if (err) return err;
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  pthread_attr_setstacksize(&attr, MDK_POOL_STACK);
  sigfillset(&every);
  pthread_sigmask(SIG_SETMASK, &every, &before);
  err = pthread_create(&thread, &attr, mdk_pool_thread, (void *)(uintptr_t)epoch);
  pthread_sigmask(SIG_SETMASK, &before, NULL);
  pthread_attr_destroy(&attr);
  return err;
}
#pragma pop_macro("pthread_create")

/* Sees that every queued job has a thread coming.  An idle thread takes one
 * job when it next has the lock, whether or not it has woken yet, so one idle
 * thread is woken for each queued job and a thread is made for each job
 * beyond the idle ones, while there are fewer than the most: a job never
 * waits behind another that a thread is at work on while a thread could still
 * be made.  Waking every idle thread would start the ten seconds of each
 * again at every job.  Where there is no thread at all and none can be made,
 * the program's thread runs one job itself.  Where every thread there is is
 * at work and no more can be made, the job waits for one of them, or for a
 * later landing, which comes here again. */
static void mdk_pool_staff(void) {
  pthread_mutex_lock(&mdk_pool.lock);
  long long unstaffed = mdk_pool.queue.count - mdk_pool.idle;
  long long room = mdk_pool.most - mdk_pool.threads;
  int make = unstaffed <= 0 || room <= 0 ? 0 : (int)(unstaffed < room ? unstaffed : room);
  unsigned long long epoch = mdk_pool.epoch;
  mdk_pool.threads += make;
  long long wake = mdk_pool.queue.count < mdk_pool.idle ? mdk_pool.queue.count : mdk_pool.idle;
  for (long long i = 0; i < wake; i++) pthread_cond_signal(&mdk_pool.work);
  pthread_mutex_unlock(&mdk_pool.lock);
  int unmade = 0;
  for (int i = 0; i < make; i++) unmade += mdk_pool_spawn(epoch) != 0;
  if (!unmade) return;
  pthread_mutex_lock(&mdk_pool.lock);
  if (epoch == mdk_pool.epoch) mdk_pool.threads -= unmade;
  struct mdk_job *job = mdk_pool.threads ? NULL : mdk_job_list_pop(&mdk_pool.queue);
  if (job) job->state = MDK_JOB_RUNNING;
  pthread_mutex_unlock(&mdk_pool.lock);
  if (!job) return;
  mdk_job_run(job);
  pthread_mutex_lock(&mdk_pool.lock);
  mdk_job_done_locked(job);
  pthread_mutex_unlock(&mdk_pool.lock);
}

static void mdk_pool_give(struct mdk_job *job) {
  pthread_mutex_lock(&mdk_pool.lock);
  job->state = MDK_JOB_QUEUED;
  mdk_job_list_push(&mdk_pool.queue, job);
  pthread_mutex_unlock(&mdk_pool.lock);
  mdk_pool_staff();
}

/* Before the process takes a Landlock domain, which holds the thread that
 * asks and the threads made afterwards: the threads there are would stay
 * outside it, so each ends before its next job, and the jobs go to threads
 * made later.  A job a thread is at work on was started, and judged, before
 * the domain, and is not waited for: a FIFO can be read for ever. */
static void mdk_pool_retire(void) {
  pthread_mutex_lock(&mdk_pool.lock);
  mdk_pool.epoch++;
  mdk_pool.threads = mdk_pool.idle = 0;
  pthread_cond_broadcast(&mdk_pool.work);
  pthread_mutex_unlock(&mdk_pool.lock);
}

static int mdk_pool_wake_open(void) {
#ifdef __linux__
  int fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
  if (fd < 0) return 0;
  mdk_pool.wake[0] = mdk_pool.wake[1] = fd;
#else
  int ends[2];
  if (pipe(ends) != 0) return 0;
  for (int i = 0; i < 2; i++) {
    fcntl(ends[i], F_SETFD, FD_CLOEXEC);
    fcntl(ends[i], F_SETFL, fcntl(ends[i], F_GETFL, 0) | O_NONBLOCK);
    mdk_pool.wake[i] = ends[i];
  }
#endif
  return 1;
}

/* Reads MEDAKA_IO_THREADS, once.  A pool that cannot have its descriptor or
 * its table runs every job inside its start. */
static void mdk_pool_open(void) {
  const char *text = getenv("MEDAKA_IO_THREADS");
  long long most = MDK_POOL_THREADS;
  if (text && *text) {
    most = 0;
    for (const char *c = text; *c; c++) {
      if (*c < '0' || *c > '9') { most = MDK_POOL_THREADS; break; }
      if (most <= MDK_POOL_THREADS_MOST) most = 10 * most + (*c - '0');
    }
    if (most > MDK_POOL_THREADS_MOST) most = MDK_POOL_THREADS_MOST;
  }
  long long places = most * MDK_POOL_JOBS_A_THREAD;
  if (most) {
    mdk_pool.flying = (struct mdk_job **)calloc((size_t)places, sizeof *mdk_pool.flying);
    mdk_pool.turns = (long long *)calloc((size_t)places, sizeof *mdk_pool.turns);
    if (!mdk_pool.flying || !mdk_pool.turns || !mdk_pool_wake_open()) most = 0;
  }
  mdk_pool.places = most ? places : 0;
  mdk_pool.most = (int)most;
}

/* The job that has not landed yet under the number, or NULL. */
static struct mdk_job *mdk_job_of(long long number) {
  if (!mdk_pool.places || number <= MDK_JOB_FIRST) return NULL;
  struct mdk_job *job = mdk_pool.flying[(number - MDK_JOB_FIRST - 1) % mdk_pool.places];
  return job && job->number == number ? job : NULL;
}

/* Whether a wait on the number has something to wait for: a job that has not
 * landed and was not cancelled.  A cancelled job answers its take at once, so
 * a wait on it is over, though a thread may be at work on it still. */
static int mdk_job_flying(long long number) {
  const struct mdk_job *job = mdk_job_of(number);
  return job && !job->abandoned;
}

/* Gives the job a place and the number that goes with it.  A number is not
 * given twice: a place counts how often it has been given out. */
static void mdk_job_board(struct mdk_job *job) {
  long long place = mdk_pool.next_place;
  while (mdk_pool.flying[place]) place = (place + 1) % mdk_pool.places;
  mdk_pool.next_place = (place + 1) % mdk_pool.places;
  job->number = MDK_JOB_FIRST + 1 + place + mdk_pool.places * mdk_pool.turns[place]++;
  mdk_pool.flying[place] = job;
  mdk_pool.flying_count++;
}

static void mdk_job_leave(struct mdk_job *job) {
  mdk_pool.flying[(job->number - MDK_JOB_FIRST - 1) % mdk_pool.places] = NULL;
  mdk_pool.flying_count--;
}

static void mdk_ticket_root(struct mdk_ticket *ticket) {
  ticket->next = mdk_pool.tickets;
  mdk_gc_wb_private(ticket);
  if (ticket->next) { ticket->next->previous = ticket; mdk_gc_wb_private(ticket->next); }
  mdk_pool.tickets = ticket;
}

static void mdk_ticket_unroot(struct mdk_ticket *ticket) {
  if (ticket->previous) {
    ticket->previous->next = ticket->next;
    mdk_gc_wb_private(ticket->previous);
  } else if (mdk_pool.tickets == ticket) {
    mdk_pool.tickets = ticket->next;
  } else {
    return;
  }
  if (ticket->next) { ticket->next->previous = ticket->previous; mdk_gc_wb_private(ticket->next); }
  ticket->next = ticket->previous = NULL;
}

/* A job a thread is done with, on the program's thread.  One whose file is
 * open gets the cell the file is read into and goes back to be filled; any
 * other has landed: what it found is the ticket's, and its place is free. */
static void mdk_job_land(struct mdk_job *job) {
  struct mdk_ticket *ticket = job->ticket;
  if (!job->filling && !job->abandoned && job->read.step == MDK_READ_FINE) {
    mdk_read_room(&job->read);
    ticket->cell = job->read.cell;
    mdk_gc_wb_private(ticket);
    job->filling = 1;
    mdk_pool_give(job);
    return;
  }
  mdk_place_release(&job->read.taken);
  if (job->read.fd >= 0) close(job->read.fd);
  job->read.fd = -1;
  if (job->abandoned) {
    free(job->read.tail);
    ticket->cell = NULL;
  } else {
    mdk_read_land(&job->read);
    ticket->read = job->read;
    ticket->cell = job->read.cell;
    ticket->state = MDK_TICKET_LANDED;
    mdk_gc_wb_private(ticket);
  }
  mdk_ticket_unroot(ticket);
  mdk_job_leave(job);
  free(job);
}

/* Lands every job on the done list.  With no lock held: landing allocates. */
static void mdk_pool_land(void) {
  if (mdk_pool.most <= 0) return;
  mdk_pool_staff();
  pthread_mutex_lock(&mdk_pool.lock);
  struct mdk_job *job = mdk_pool.done.first;
  if (job) {
    uint64_t count;
    mdk_pool.done = (struct mdk_job_list){0};
    if (read(mdk_pool.wake[0], &count, sizeof count) < 0) count = 0;
  }
  pthread_mutex_unlock(&mdk_pool.lock);
  for (struct mdk_job *next; job; job = next) {
    next = job->next;
    mdk_job_land(job);
  }
}

/* The VM does not take a guest's word for a job on trust: see
 * mdk_process_owner. */
int mdk_read_job_owner(long long word) {
  if (!word || (word & 7)) return 0;
  void *block = (void *)word;
  return GC_base(block) == block && GC_size(block) >= sizeof(struct mdk_ticket) &&
         ((const struct mdk_ticket *)block)->mark == &mdk_ticket_mark;
}

/* The path's text in a cell no region holds and no thread finds moved. */
static long long mdk_ticket_path(long long path) {
  long long length = ((const long long *)path)[1];
  long long *cell = (long long *)mdk_alloc_atomic(24 + length + 1);
  memcpy(cell, (const void *)path, (size_t)(24 + length));
  ((char *)cell)[24 + length] = '\0';
  return (long long)cell;
}

/* Start of a read of a whole file: Err when it is refused, Ok None when the
 * pool has no room, Ok (Some job) with the job in flight, or, where there are
 * no threads, already landed. */
static long long mdk_read_job_start(enum mdk_read_kind kind, long long path, long long grant) {
  if (mdk_pool.most < 0) mdk_pool_open();
  /* A job that is done has its place until it lands, and one cancelled with
   * a thread at work has its file too.  They land before this start asks for
   * a descriptor of its own, which they may be holding. */
  if (mdk_pool.most && mdk_pool.flying_count) mdk_pool_land();
  struct mdk_read read;
  long long refused = mdk_read_begin(&read, kind, path, grant);
  if (refused) return refused;
  struct mdk_job *job = NULL;
  int full = mdk_pool.most && mdk_pool.flying_count == mdk_pool.places;
  if (mdk_pool.most && !full) job = (struct mdk_job *)calloc(1, sizeof *job);
  if (mdk_pool.most && !job) {
    mdk_place_release(&read.taken);
    if (read.fd >= 0) close(read.fd);
    return full ? mdk_ok(mdk_none()) : mdk_err_errno(ENOMEM);
  }
  struct mdk_ticket *ticket = (struct mdk_ticket *)mdk_alloc_private(sizeof *ticket);
  ticket->mark = &mdk_ticket_mark;
  ticket->path = mdk_ticket_path(path);
  mdk_gc_wb_private(ticket);
  if (!job) {
    mdk_read_through(&read);
    ticket->read = read;
    ticket->cell = read.cell;
    ticket->state = MDK_TICKET_LANDED;
    ticket->number = MDK_JOB_FIRST + 1;
    mdk_gc_wb_private(ticket);
    return mdk_ok(mdk_some((long long)ticket));
  }
  job->read = read;
  job->read.text = (const char *)ticket->path + 24;
  job->ticket = ticket;
  mdk_job_board(job);
  ticket->number = job->number;
  ticket->state = MDK_TICKET_FLYING;
  mdk_ticket_root(ticket);
  mdk_pool_give(job);
  return mdk_ok(mdk_some((long long)ticket));
}

/* readFileStartRaw : (path : String) -> <FileRead path> Result String (Option (FileReadJob path String)) */
long long mdk_read_file_start(long long path, long long grant) {
  mdk_performed_extern("readFileStartRaw", 1, path);
  return mdk_read_job_start(MDK_READ_TEXT, path, grant);
}

/* readFileBlockStartRaw : (path : String) -> <FileRead path> Result String (Option (FileReadJob path ByteBlock)) */
long long mdk_read_file_block_start(long long path, long long grant) {
  mdk_performed_extern("readFileBlockStartRaw", 1, path);
  return mdk_read_job_start(MDK_READ_BLOCK, path, grant);
}

static long long mdk_err_job(const char *token, const char *text) {
  return mdk_some(mdk_err_token(token, mdk_str_cstr(text)));
}

/* readJobTakeRaw : FileReadJob p a -> <FileRead p> Option (Result String a)
 * None while the job is in flight, and then its result, once: what the
 * blocking primitive answers for the same file, in the type the start gave
 * the job. */
long long mdk_read_job_take(long long job_word) {
  mdk_performed_extern("readJobTakeRaw", 0);
  if (!mdk_read_job_owner(job_word)) return mdk_err_job("EINVAL", "not a read job");
  struct mdk_ticket *ticket = (struct mdk_ticket *)job_word;
  if (ticket->state == MDK_TICKET_FLYING) return mdk_none();
  if (ticket->state == MDK_TICKET_CANCELLED)
    return mdk_err_job("ECANCELED", "the read was cancelled");
  if (ticket->state == MDK_TICKET_TAKEN)
    return mdk_err_job("EINVAL", "the result of the read was taken before");
  ticket->state = MDK_TICKET_TAKEN;
  ticket->cell = NULL;
  long long result = ticket->read.kind == MDK_READ_TEXT
                         ? mdk_read_text(&ticket->read, ticket->path)
                         : mdk_read_block(&ticket->read, ticket->path);
  ticket->read.cell = NULL;
  return mdk_some(result);
}

/* readJobCancelRaw : FileReadJob p a -> <FileRead p> Bool — whether the job is
 * dead, which a read always is: one no thread has begun never runs, and one a
 * thread is at work on lands as nothing, its cell and its file let go.  The
 * thread itself is not interrupted. */
long long mdk_read_job_cancel(long long job_word) {
  mdk_performed_extern("readJobCancelRaw", 0);
  if (!mdk_read_job_owner(job_word)) return 1;
  struct mdk_ticket *ticket = (struct mdk_ticket *)job_word;
  struct mdk_job *job = mdk_job_of(ticket->number);
  if (job && !job->abandoned) {
    pthread_mutex_lock(&mdk_pool.lock);
    int queued = job->state == MDK_JOB_QUEUED && mdk_job_list_remove(&mdk_pool.queue, job);
    pthread_mutex_unlock(&mdk_pool.lock);
    job->abandoned = 1;
    if (queued) {
      mdk_job_land(job);
      job = NULL;
    }
  }
  ticket->state = MDK_TICKET_CANCELLED;
  ticket->read.cell = NULL;
  /* A thread at work on the job still writes the cell, and the ticket's is the
   * one address of it the collector reads: it is let go when the job lands,
   * however often the job is cancelled before that. */
  if (!job) ticket->cell = NULL;
  return 1;
}

/* readJobWaitRaw : FileReadJob p a -> Int — the number `ioWatch` waits on. */
long long mdk_read_job_wait(long long job_word) {
  long long number = mdk_read_job_owner(job_word) ? ((const struct mdk_ticket *)job_word)->number
                                                  : MDK_JOB_FIRST + 1;
  return number << 1 | 1;
}

/* poolRoomWaitRaw : Unit -> Int — the number a wait for room waits on. */
long long mdk_pool_room_wait(long long unit) {
  (void)unit;
  return MDK_JOB_FIRST << 1 | 1;
}

/* ── Watched descriptors ─────────────────────────────────────────────────────
 * The descriptors the tasks of one `async.run` wait on, kept from one wait to
 * the next, so that a wait costs what is ready and not what is parked.
 *
 * A wait belongs to a slot, a number the scheduler gives a parked task.  Waits
 * on a socket hang on the socket's `mdk_watched`, which stays with the kernel's
 * epoll set after its waits are over: a task that reads, parks and reads again
 * costs no system call to register.  A readiness nobody waits for takes the
 * registration back to what is waited for.
 *
 * Where there is no epoll, or none can be had, each wait gives poll(2) every
 * watched socket.  A descriptor that is no socket is given to poll(2) in either
 * case: another part of the program closes those, and their numbers are reused,
 * without a word to this table.
 *
 * A wait on a number of the pool's range (MDK_JOB_FIRST) hangs on the set, in
 * a list for jobs or one for room, and is given to nobody: mdk_pool_settle
 * asks the pool, and the set gives the kernel the pool's wake descriptor
 * while it has such a wait.
 *
 * The lists change with the lock of `mdk_sockets` held. */
enum { MDK_WAIT_GONE = -2 };
enum { MDK_WAIT_JOB = 1, MDK_WAIT_ROOM = 2 };
typedef struct mdk_wait {
  long long slot;
  short events;
  unsigned char held;        /* kept by the last `ioWatch`, for the stall report */
  unsigned char pooled;      /* MDK_WAIT_JOB or MDK_WAIT_ROOM, or 0 */
  long long job;             /* of a wait on a job: its number */
  int fd;                    /* of a wait on no socket; -1 is never ready, and
                                MDK_WAIT_GONE is ready both ways */
  struct mdk_watched *on;    /* the socket, or NULL */
  struct mdk_wait *next, **from; /* the list of `on`, or of the set's plain waits */
  struct mdk_wait *next_of_slot;
} mdk_wait;

typedef struct mdk_watched {
  struct mdk_watch_set *set;
  mdk_socket *socket;        /* NULL once it is closed */
  mdk_wait *waits;
  short registered;          /* the events the epoll set reports, 0 for none */
  int changed;               /* in the set's list of changed sockets */
  struct mdk_watched *next_changed;
  struct mdk_watched *next_of_socket;
  struct mdk_watched *next, **from;
} mdk_watched;

typedef struct mdk_watch_set {
  int epoll;                 /* -1 without one */
  mdk_watched *sockets, *changed;
  long long socket_count, plain_count, pooled_count;
  mdk_wait *plain, *spare;
  mdk_wait *jobs;            /* the waits on a job */
  mdk_wait *room, **room_end; /* the waits for room, oldest first; the end is NULL before the first */
  int wake_asked;            /* the epoll set reports the pool's wake descriptor */
#ifdef __linux__
  struct epoll_event *events;
  long long event_room;
#endif
  mdk_wait **slots;
  long long slot_count;
  long long *ready;
  long long ready_count, ready_room;
  long long held_since_ns;   /* when `ioWatch` last returned with waits left,
                                for the stall report; else 0 */
} mdk_watch_set;

static mdk_watch_set **mdk_watch_sets;
static long long mdk_watch_set_room;

static short mdk_watched_events(const mdk_watched *w) {
  short events = 0;
  for (const mdk_wait *wait = w->waits; wait; wait = wait->next) events |= wait->events;
  return !events ? 0 : w->socket->looking_up ? POLLIN : events;
}

/* Has the epoll set report `events` of the socket. Answers 0 when it cannot. */
static int mdk_watched_register(mdk_watched *w, short events) {
#ifdef __linux__
  if (w->set->epoll < 0 || w->registered == events) return 1;
  _Static_assert(EPOLLIN == POLLIN && EPOLLOUT == POLLOUT && EPOLLERR == POLLERR && EPOLLHUP == POLLHUP,
                 "epoll and poll name their events alike");
  struct epoll_event asked = {.events = (uint32_t)events, .data.ptr = w};
  int op = !events ? EPOLL_CTL_DEL : w->registered ? EPOLL_CTL_MOD : EPOLL_CTL_ADD;
  if (epoll_ctl(w->set->epoll, op, w->socket->fd, &asked) != 0 && events) return 0;
  w->registered = events;
#else
  (void)w;
  (void)events;
#endif
  return 1;
}

/* A set whose epoll set refuses a socket goes on without it. */
static void mdk_watched_ask(mdk_watched *w, short events) {
  if (mdk_watched_register(w, events)) return;
  close(w->set->epoll);
  w->set->epoll = -1;
  for (mdk_watched *each = w->set->sockets; each; each = each->next) each->registered = 0;
}

static void mdk_watched_changed(mdk_watched *w) {
  if (w->changed) return;
  w->changed = 1;
  w->next_changed = w->set->changed;
  w->set->changed = w;
}

/* Called before the socket's descriptor is closed or stands for another file:
 * the epoll set knows the file, not the number. */
static void mdk_socket_descriptor_ends_locked(mdk_socket *s) {
  for (mdk_watched *w = s->watched; w; w = w->next_of_socket) {
    mdk_watched_register(w, 0);
    if (w->waits) mdk_watched_changed(w);
  }
}

static void mdk_watched_free(mdk_watched *w) {
  *w->from = w->next;
  if (w->next) w->next->from = w->from;
  w->set->socket_count--;
  free(w);
}

static void mdk_socket_unwatch(mdk_socket *s) {
  if (!s->watched) return;
  pthread_mutex_lock(&mdk_sockets.lock);
  mdk_socket_descriptor_ends_locked(s);
  for (mdk_watched *w = s->watched, *next; w; w = next) {
    next = w->next_of_socket;
    w->socket = NULL;
    if (!w->changed) mdk_watched_free(w);
  }
  s->watched = NULL;
  pthread_mutex_unlock(&mdk_sockets.lock);
}

static int mdk_watch_ready(mdk_watch_set *set, long long slot) {
  if (set->ready_count == set->ready_room) {
    long long room = set->ready_room ? 2 * set->ready_room : 64;
    long long *wider = (long long *)realloc(set->ready, (size_t)room * sizeof *wider);
    if (!wider) return 0;
    set->ready = wider;
    set->ready_room = room;
  }
  set->ready[set->ready_count++] = slot;
  return 1;
}

/* Drops the waits of a slot. Answers whether it had any. */
static int mdk_watch_drop_slot(mdk_watch_set *set, long long slot) {
  if (slot >= set->slot_count || !set->slots[slot]) return 0;
  for (mdk_wait *wait = set->slots[slot], *next; wait; wait = next) {
    next = wait->next_of_slot;
    *wait->from = wait->next;
    if (wait->next) wait->next->from = wait->from;
    if (wait->pooled) {
      set->pooled_count--;
      if (set->room_end == &wait->next) set->room_end = wait->from;
    } else if (!wait->on) {
      set->plain_count--;
    }
    wait->next = set->spare;
    set->spare = wait;
  }
  set->slots[slot] = NULL;
  return 1;
}

static mdk_watched *mdk_watch_socket(mdk_watch_set *set, mdk_socket *s) {
  mdk_watched *w = s->watched;
  while (w && w->set != set) w = w->next_of_socket;
  if (w) return w;
  w = (mdk_watched *)calloc(1, sizeof *w);
  if (!w) return NULL;
  w->set = set;
  w->socket = s;
  w->next_of_socket = s->watched;
  s->watched = w;
  w->next = set->sockets;
  w->from = &set->sockets;
  if (w->next) w->next->from = &w->next;
  set->sockets = w;
  set->socket_count++;
  return w;
}

/* Adds a wait to a slot. Answers 0 when out of memory. */
static int mdk_watch_add(mdk_watch_set *set, long long slot, long long fd, long long interest) {
  if (slot >= set->slot_count) {
    long long count = set->slot_count ? set->slot_count : 64;
    while (count <= slot) count *= 2;
    mdk_wait **wider = (mdk_wait **)realloc(set->slots, (size_t)count * sizeof *wider);
    if (!wider) return 0;
    memset(wider + set->slot_count, 0, (size_t)(count - set->slot_count) * sizeof *wider);
    set->slots = wider;
    set->slot_count = count;
  }
  mdk_socket *s = NULL;
  int pooled = fd < MDK_JOB_FIRST ? 0 : fd == MDK_JOB_FIRST ? MDK_WAIT_ROOM : MDK_WAIT_JOB;
  if (!pooled && fd >= MDK_SOCKET_FIRST_TOKEN) {
    s = (mdk_socket *)mdk_handle_acquire_locked(&mdk_sockets, fd);
    if (s) s->handle.users--;
  }
  mdk_wait *wait = set->spare;
  if (wait) set->spare = wait->next;
  else if (!(wait = (mdk_wait *)malloc(sizeof *wait))) return 0;
  wait->slot = slot;
  wait->held = 0;
  wait->pooled = (unsigned char)pooled;
  wait->job = fd;
  wait->events = (short)(((interest & 1) ? POLLIN : 0) | ((interest & 2) ? POLLOUT : 0));
  wait->fd = pooled || s || fd < 0 ? -1 : fd > INT_MAX ? MDK_WAIT_GONE : (int)fd;
  wait->on = s ? mdk_watch_socket(set, s) : NULL;
  if (s && !wait->on) { free(wait); return 0; }
  if (pooled == MDK_WAIT_ROOM) {
    /* At the end: room goes to who has waited longest. */
    wait->from = set->room_end ? set->room_end : &set->room;
    set->room_end = &wait->next;
  } else {
    wait->from = wait->on ? &wait->on->waits : pooled ? &set->jobs : &set->plain;
  }
  wait->next = *wait->from;
  if (wait->next) wait->next->from = &wait->next;
  *wait->from = wait;
  wait->next_of_slot = set->slots[slot];
  set->slots[slot] = wait;
  if (pooled) set->pooled_count++;
  else if (!wait->on) set->plain_count++;
  else if (wait->on->registered) {
    short events = s->looking_up ? POLLIN : wait->events;
    mdk_watched_ask(wait->on, (short)(wait->on->registered | events));
  } else mdk_watched_changed(wait->on);
  return 1;
}

/* Keeps the slots put in `ready` from `first` on that still had waits, each
 * once, and drops those waits. */
static void mdk_watch_report(mdk_watch_set *set, long long first) {
  long long kept = first;
  for (long long i = first; i < set->ready_count; i++)
    if (mdk_watch_drop_slot(set, set->ready[i])) set->ready[kept++] = set->ready[i];
  set->ready_count = kept;
}

/* Lands the jobs that are done, and reports the slots of the set whose job is
 * no longer in flight and, oldest first, one that waits for room for each
 * place there is.  Called with no lock held, since landing allocates.  Answers
 * 0 when out of memory. */
static int mdk_pool_settle(mdk_watch_set *set) {
  mdk_pool_land();
  int ok = 1;
  pthread_mutex_lock(&mdk_sockets.lock);
  long long first = set->ready_count;
  for (const mdk_wait *wait = set->jobs; ok && wait; wait = wait->next)
    if (!mdk_job_flying(wait->job)) ok = mdk_watch_ready(set, wait->slot);
  long long places = mdk_pool.places ? mdk_pool.places - mdk_pool.flying_count : LLONG_MAX;
  for (const mdk_wait *wait = set->room; ok && wait && places > 0; wait = wait->next, places--)
    ok = mdk_watch_ready(set, wait->slot);
  mdk_watch_report(set, first);
  pthread_mutex_unlock(&mdk_sockets.lock);
  return ok;
}

/* Has the kernel report the pool's wake descriptor to the set's epoll set,
 * from the set's first wait on the pool on.  Answers 0 when it cannot. */
static int mdk_watch_wake(mdk_watch_set *set) {
#ifdef __linux__
  if (set->epoll < 0 || set->wake_asked || mdk_pool.wake[0] < 0) return 1;
  struct epoll_event asked = {.events = EPOLLIN, .data.ptr = &mdk_pool};
  if (epoll_ctl(set->epoll, EPOLL_CTL_ADD, mdk_pool.wake[0], &asked) != 0) return 0;
  set->wake_asked = 1;
#else
  (void)set;
#endif
  return 1;
}

/* Reports the slots that wait on a socket for one of `events`. Answers 0 when
 * out of memory. */
static int mdk_watched_happened(mdk_watched *w, int events) {
  long long first = w->set->ready_count;
  int looking_up = w->socket && w->socket->looking_up;
  for (mdk_wait *wait = w->waits; wait; wait = wait->next)
    if ((looking_up || (events & (wait->events | POLLERR | POLLHUP | POLLNVAL))) &&
        !mdk_watch_ready(w->set, wait->slot)) return 0;
  if (w->set->ready_count == first && w->socket) mdk_watched_ask(w, mdk_watched_events(w));
  mdk_watch_report(w->set, first);
  return 1;
}

/* Registers the sockets whose waits or descriptor changed, and reports the waits
 * of those that were closed. */
static int mdk_watch_settle_changed(mdk_watch_set *set) {
  while (set->changed) {
    mdk_watched *w = set->changed;
    if (!w->socket && !mdk_watched_happened(w, POLLNVAL)) return 0;
    set->changed = w->next_changed;
    w->changed = 0;
    if (w->socket) mdk_watched_ask(w, mdk_watched_events(w));
    else mdk_watched_free(w);
  }
  return 1;
}

#ifdef __linux__
/* The buffer has room for every socket, so that one call names all that are
 * ready, and is kept, so that a call does not cost what is watched. */
static int mdk_watch_epoll(mdk_watch_set *set, int timeout) {
  if (set->socket_count >= set->event_room) {
    long long room = set->socket_count < 16 ? 16 : 2 * set->socket_count;
    struct epoll_event *wider =
      (struct epoll_event *)realloc(set->events, (size_t)room * sizeof *wider);
    if (!wider) return ENOMEM;
    set->events = wider;
    set->event_room = room;
  }
  struct epoll_event *events = set->events;
  int most = set->event_room > INT_MAX / 16 ? INT_MAX / 16 : (int)set->event_room;
  int count = epoll_wait(set->epoll, events, most, timeout);
  if (count < 0) return errno == EINTR ? 0 : errno;
  int ok = 1, woken = 0;
  pthread_mutex_lock(&mdk_sockets.lock);
  for (int i = 0; ok && i < count; i++) {
    if (events[i].data.ptr == &mdk_pool) woken = 1;
    else ok = mdk_watched_happened((mdk_watched *)events[i].data.ptr, (int)events[i].events);
  }
  pthread_mutex_unlock(&mdk_sockets.lock);
  if (ok && woken) ok = mdk_pool_settle(set);
  return ok ? 0 : ENOMEM;
}
#endif

/* Waits with poll(2) on the plain waits, and on the epoll set or each socket. */
static int mdk_watch_poll(mdk_watch_set *set, int timeout) {
  long long sockets = set->epoll >= 0 ? 0 : set->socket_count, n = set->plain_count, count = 0;
  struct mdk_poll_entry *entries =
    (struct mdk_poll_entry *)mdk_alloc_private(sizeof *entries * (size_t)(n + 1));
  mdk_wait **waits = (mdk_wait **)mdk_alloc_private(sizeof *waits * (size_t)(n + 1));
  mdk_watched **watched = (mdk_watched **)mdk_alloc_private(sizeof *watched * (size_t)(sockets + 1));
  struct pollfd *asked =
    (struct pollfd *)mdk_alloc_private(sizeof *asked * (size_t)(n + sockets + 2));
  for (mdk_wait *wait = set->plain; wait; wait = wait->next, count++) {
    waits[count] = wait;
    entries[count] = (struct mdk_poll_entry){.fd = wait->fd, .events = wait->events};
    if (wait->fd == MDK_WAIT_GONE) timeout = 0;
  }
  nfds_t plain = mdk_poll_merge(entries, n, asked), all = plain;
  if (set->epoll >= 0) {
    asked[all++] = (struct pollfd){.fd = set->epoll, .events = POLLIN};
  } else {
    pthread_mutex_lock(&mdk_sockets.lock);
    for (mdk_watched *w = set->sockets; w; w = w->next) {
      if (!w->waits) continue;
      watched[all - plain] = w;
      asked[all++] = (struct pollfd){.fd = w->socket->fd, .events = mdk_watched_events(w)};
    }
    pthread_mutex_unlock(&mdk_sockets.lock);
  }
  /* Without an epoll set to report it, the wake descriptor is asked about by
   * name, last. */
  int waking = set->epoll < 0 && set->pooled_count && mdk_pool.wake[0] >= 0;
  asked[all] = (struct pollfd){.fd = waking ? mdk_pool.wake[0] : -1, .events = POLLIN};
  if (poll(asked, all + (nfds_t)waking, timeout) < 0 && errno != EINTR) return errno;
  int ok = 1;
  pthread_mutex_lock(&mdk_sockets.lock);
  long long first = set->ready_count;
  for (long long i = 0; ok && i < n; i++) {
    int fd = entries[i].fd;
    if (fd == MDK_WAIT_GONE ||
        (fd >= 0 && (asked[entries[i].at].revents &
                     (entries[i].events | POLLERR | POLLHUP | POLLNVAL))))
      ok = mdk_watch_ready(set, waits[i]->slot);
  }
  /* A socket's record outlives the waits this drops. */
  mdk_watch_report(set, first);
  if (set->epoll < 0)
    for (nfds_t i = plain; ok && i < all; i++)
      if (asked[i].revents) ok = mdk_watched_happened(watched[i - plain], asked[i].revents);
  pthread_mutex_unlock(&mdk_sockets.lock);
  if (ok && waking && asked[all].revents) ok = mdk_pool_settle(set);
  if (!ok) return ENOMEM;
#ifdef __linux__
  if (set->epoll >= 0 && asked[plain].revents) return mdk_watch_epoll(set, 0);
#endif
  return 0;
}

/* Asks the kernel what is ready, on every call: the scheduler's order must not
 * depend on how much time went by since the last one. */
static int mdk_watch_ask(mdk_watch_set *set, int timeout) {
#ifdef __linux__
  if (set->epoll >= 0 && !set->plain_count) return mdk_watch_epoll(set, timeout);
#endif
  return mdk_watch_poll(set, timeout);
}

/* The number of a new set, or 0 when out of memory. */
static long long mdk_watch_set_open(void) {
  long long number = 0;
  while (number < mdk_watch_set_room && mdk_watch_sets[number]) number++;
  if (number == mdk_watch_set_room) {
    long long room = number ? 2 * number : 4;
    mdk_watch_set **wider =
      (mdk_watch_set **)realloc(mdk_watch_sets, (size_t)room * sizeof *wider);
    if (!wider) return 0;
    memset(wider + number, 0, (size_t)(room - number) * sizeof *wider);
    mdk_watch_sets = wider;
    mdk_watch_set_room = room;
  }
  mdk_watch_set *set = (mdk_watch_set *)calloc(1, sizeof *set);
  if (!set) return 0;
#ifdef __linux__
  set->epoll = epoll_create1(EPOLL_CLOEXEC);
#else
  set->epoll = -1;
#endif
  mdk_watch_sets[number] = set;
  return number + 1;
}

static mdk_watch_set *mdk_watch_set_of(long long number) {
  return number > 0 && number <= mdk_watch_set_room ? mdk_watch_sets[number - 1] : NULL;
}

/* At the entry of `ioWatch`, after its changes: reports the gap since it last
 * returned, when a wait it kept then is still here.  A wait the changes ended
 * does not count: the scheduler stops calling once no task waits, and keeps the
 * end of the last wait for its next call, however late that is. */
static void mdk_stall_report(mdk_watch_set *set, long long entered) {
  long long since = set->held_since_ns, gap = entered - since;
  set->held_since_ns = 0;
  if (!since || gap <= mdk_stall_limit() * 1000000) return;
  int kept = 0;
  for (long long slot = 0; !kept && slot < set->slot_count; slot++)
    for (const mdk_wait *wait = set->slots[slot]; !kept && wait; wait = wait->next_of_slot)
      kept = wait->held;
  if (!kept) return;
  char line[256];
  int n = mdk_stall_longest_name
    ? snprintf(line, sizeof line,
               "medaka: async stall: %lld ms between two waits of the scheduler; "
               "the longest stretch, %lld ms, began at the extern `%s`\n",
               gap / 1000000, mdk_stall_longest_ns / 1000000, mdk_stall_longest_name)
    : snprintf(line, sizeof line,
               "medaka: async stall: %lld ms between two waits of the scheduler; "
               "no extern was performed in between\n",
               gap / 1000000);
  if (n > 0 && write(2, line, (size_t)n < sizeof line ? (size_t)n : sizeof line - 1) < 0)
    return;
}

/* Before `ioWatch` returns: marks the waits it keeps and begins a new gap. */
static void mdk_stall_returning(mdk_watch_set *set) {
  int kept = 0;
  for (long long slot = 0; slot < set->slot_count; slot++)
    for (mdk_wait *wait = set->slots[slot]; wait; wait = wait->next_of_slot)
      kept = wait->held = 1;
  mdk_stall_last_name = mdk_stall_longest_name = NULL;
  mdk_stall_longest_ns = 0;
  set->held_since_ns = kept ? mdk_stall_now_ns() : 0;
}

/* ioWatch : Int -> Array Int -> Int -> Result String (Array Int)
 * One wait on the descriptors of a set, 0 for a new one.  `changes` holds three
 * words for each change, in order: a slot, a descriptor and an interest (bit 1 =
 * readable, bit 2 = writable), or an interest of 0 to end the slot's waits.
 * Answers the set's number, then each slot one of whose waits is satisfied; the
 * waits of those are over.  The timeout, the descriptors, and a socket that is
 * closed are as `ioPoll` has them; a wait can also end early with no slot.
 */
long long mdk_io_watch(long long set_tagged, long long changes_arr, long long timeout_tagged) {
  mdk_performed_extern("ioWatch", 0);
  /* The note just made read the variable, so this is 0 when the report is off. */
  int stall = __atomic_load_n(&mdk_stall_limit_ms, __ATOMIC_RELAXED) != 0;
  long long entered = stall ? mdk_stall_now_ns() : 0;
  mdk_stdout_sync();
  const long long *changes = (const long long *)changes_arr;
  long long number = set_tagged >> 1, words = changes[0], limit = timeout_tagged >> 1;
  if (number == 0 && !(number = mdk_watch_set_open())) return mdk_err_errno(ENOMEM);
  mdk_watch_set *set = mdk_watch_set_of(number);
  if (!set) return mdk_err_token("EINVAL", mdk_str_cstr("ioWatch: no such set"));
  if (words % 3) return mdk_err_token("EINVAL", mdk_str_cstr("ioWatch: a change is three words"));
  int timeout = limit < 0 ? -1 : limit > INT_MAX ? INT_MAX : (int)limit, ok = 1;
  set->ready_count = 0;
  pthread_mutex_lock(&mdk_sockets.lock);
  for (long long i = 1; ok && i <= words; i += 3) {
    long long slot = changes[i] >> 1, fd = changes[i + 1] >> 1, interest = changes[i + 2] >> 1;
    if (slot < 0 || slot > INT_MAX) continue;
    if (interest) ok = mdk_watch_add(set, slot, fd, interest);
    else mdk_watch_drop_slot(set, slot);
  }
  ok = ok && mdk_watch_settle_changed(set);
  pthread_mutex_unlock(&mdk_sockets.lock);
  if (!ok) return mdk_err_errno(ENOMEM);
  if (stall) mdk_stall_report(set, entered);
  if (set->pooled_count && !(mdk_pool_settle(set) && mdk_watch_wake(set)))
    return mdk_err_errno(ENOMEM);
  if (set->ready_count) timeout = 0;
  int err = mdk_watch_ask(set, timeout);
  if (err) return mdk_err_errno(err);
  long long *cell = (long long *)mdk_alloc(8 * (set->ready_count + 2));
  cell[0] = set->ready_count + 1;
  cell[1] = number << 1 | 1;
  for (long long i = 0; i < set->ready_count; i++) cell[i + 2] = set->ready[i] << 1 | 1;
  if (stall) mdk_stall_returning(set);
  return mdk_ok((long long)cell);
}

/* ioWatchEnd : Int -> Unit — frees a set and what it holds. The number may be
 * given to a later set. */
void mdk_io_watch_end(long long set_tagged) {
  mdk_performed_extern("ioWatchEnd", 0);
  mdk_watch_set *set = mdk_watch_set_of(set_tagged >> 1);
  if (!set) return;
  mdk_watch_sets[(set_tagged >> 1) - 1] = NULL;
  pthread_mutex_lock(&mdk_sockets.lock);
  for (long long slot = 0; slot < set->slot_count; slot++) mdk_watch_drop_slot(set, slot);
  for (mdk_watched *w = set->sockets, *next; w; w = next) {
    next = w->next;
    if (w->socket) {
      mdk_watched **link = &w->socket->watched;
      while (*link != w) link = &(*link)->next_of_socket;
      *link = w->next_of_socket;
    }
    free(w);
  }
  pthread_mutex_unlock(&mdk_sockets.lock);
  for (mdk_wait *wait = set->spare, *next; wait; wait = next) {
    next = wait->next;
    free(wait);
  }
  if (set->epoll >= 0) close(set->epoll);
#ifdef __linux__
  free(set->events);
#endif
  free(set->slots);
  free(set->ready);
  free(set);
}

/* netSetNonblock : fd -> Bool -> Result String Unit — fcntl O_NONBLOCK on/off. */
long long mdk_net_set_nonblock(long long fd_tagged, long long on_tagged) {
  mdk_performed_extern("netSetNonblock", 0);
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  int on = (int)(on_tagged >> 1), err = 0;
  if (s->nonblocking != on) {
    int flags = fcntl(s->fd, F_GETFL, 0);
    err = flags < 0 ||
          fcntl(s->fd, F_SETFL, on ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK)) < 0 ? errno : 0;
    if (!err) s->nonblocking = on;
  }
  err = mdk_socket_release(s, err);
  if (err) return mdk_err_errno(err);
  return mdk_ok(1);  /* Ok () */
}

static int mdk_net_would_block(int e) {
  return e == EAGAIN || e == EWOULDBLOCK || e == EINPROGRESS || e == EINTR;
}

/* The lookup of a host name on a thread of its own, so that the wait for a slow
 * resolver is a wait on a descriptor like any other: the program's other tasks
 * run, and a dial's time limit covers it. The thread is not one of the
 * collector's: everything it touches is malloc'd, and no signal reaches it. It
 * cannot be stopped, so an abandoned dial leaves it to the resolver's own
 * timeout; it holds one of the two references, and the last one frees. */
struct mdk_lookup {
  atomic_int refs;
  atomic_int done; /* the fields below it are the thread's until this is set */
  int gai, failure;
  struct addrinfo *found;
  const struct addrinfo *next; /* the socket's: the first address not dialed yet */
  int wake;
  char port[16];
  char host[];
};

static void mdk_lookup_release(struct mdk_lookup *lookup) {
  if (atomic_fetch_sub(&lookup->refs, 1) != 1) return;
  if (lookup->found) freeaddrinfo(lookup->found);
  free(lookup);
}

static int mdk_lookup_addresses(const char *host, const char *port, int flags,
                                struct addrinfo **found) {
  struct addrinfo hints = {0};
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  hints.ai_flags = flags;
  return getaddrinfo(host, port, &hints, found);
}

static void *mdk_lookup_thread(void *arg) {
  struct mdk_lookup *lookup = (struct mdk_lookup *)arg;
  lookup->gai = mdk_lookup_addresses(lookup->host, lookup->port, 0, &lookup->found);
  lookup->failure = errno;
  if (lookup->gai != 0) lookup->found = NULL;
  lookup->next = lookup->found;
  int wake = lookup->wake;
  atomic_store(&lookup->done, 1);
  /* The byte wakes the reader even where a child still holds this end. */
  ssize_t written = write(wake, "", 1);
  (void)written;
  close(wake);
  mdk_lookup_release(lookup);
  return NULL;
}

/* A pipe no started program inherits. Answers an errno or 0. */
static int mdk_lookup_pipe(int ends[2]) {
#ifdef __linux__
  return pipe2(ends, O_CLOEXEC) != 0 ? errno : 0;
#else
  if (pipe(ends) != 0) return errno;
  mdk_keep_from_children(ends[0]);
  mdk_keep_from_children(ends[1]);
  return 0;
#endif
}

/* `pthread_create` itself: <gc.h> renames it to the call that would make the
 * collector stop the thread and scan its stack. */
#pragma push_macro("pthread_create")
#undef pthread_create
static int mdk_lookup_spawn(struct mdk_lookup *lookup) {
  pthread_attr_t attr;
  pthread_t thread;
  sigset_t every, before;
  int err = pthread_attr_init(&attr);
  if (err) return err;
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  sigfillset(&every);
  pthread_sigmask(SIG_SETMASK, &every, &before);
  err = pthread_create(&thread, &attr, mdk_lookup_thread, lookup);
  pthread_sigmask(SIG_SETMASK, &before, NULL);
  pthread_attr_destroy(&attr);
  return err;
}
#pragma pop_macro("pthread_create")

/* A socket that will dial the port at the addresses of `host`, once found. */
static long long mdk_dial_by_name(const char *host, const char *port) {
  int ends[2];
  size_t length = strlen(host) + 1;
  struct mdk_lookup *lookup = (struct mdk_lookup *)malloc(sizeof *lookup + length);
  if (!lookup) return mdk_err_errno(ENOMEM);
  int err = mdk_lookup_pipe(ends);
  if (err) { free(lookup); return mdk_err_errno(err); }
  atomic_init(&lookup->refs, 2);
  atomic_init(&lookup->done, 0);
  lookup->gai = lookup->failure = 0;
  lookup->found = NULL;
  lookup->next = NULL;
  lookup->wake = ends[1];
  memcpy(lookup->host, host, length);
  snprintf(lookup->port, sizeof lookup->port, "%s", port);
  err = mdk_lookup_spawn(lookup);
  if (err) {
    close(ends[0]); close(ends[1]); free(lookup);
    return mdk_err_errno(err);
  }
  long long opened = mdk_socket_open_dialing(ends[0], lookup);
  if (opened) return mdk_ok(opened);
  err = errno;
  mdk_lookup_release(lookup);
  return mdk_err_errno(err);
}

/* A non-blocking socket whose connect to one of the addresses from `*next` on
 * has succeeded or started, or -1 with errno set; `*next` moves past the ones
 * tried. O_NONBLOCK goes on BEFORE connect(2), so EINPROGRESS is the ordinary
 * answer and an immediate success is the other; netConnectCheck tells them
 * apart, and comes back here when the handshake fails. */
static int mdk_dial_addresses(const struct addrinfo **next) {
  int fd = -1, last = 0;
  while (fd < 0 && *next) {
    const struct addrinfo *ai = *next;
    *next = ai->ai_next;
    fd = mdk_open_socket(ai);
    if (fd < 0) { last = errno; continue; }
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 &&
        (connect(fd, ai->ai_addr, ai->ai_addrlen) == 0 || mdk_net_would_block(errno)))
      break;
    last = errno; close(fd); fd = -1;
  }
  if (fd < 0) { errno = last; return -1; }
#ifdef SO_NOSIGPIPE
  { int on = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on); }
#endif
  return fd;
}

/* netConnectStart : host -> port -> Result String Int (a dial under way)
 * A host written as an address is dialed here; a name is looked up first, on a
 * thread, and netConnectCheck dials what that finds. */
long long mdk_net_connect_start_granted(long long host_cell, long long port_tagged,
                                        long long grant) {
  mdk_performed_extern("netConnectStart", 1, host_cell);
  mdk_session_withheld("use the network", MDK_SESSION_BUILD_INSTEAD);
  if (mdk_name_has_nul(host_cell)) return mdk_err_errno(EINVAL);
  long long refused = mdk_confine_host(host_cell, grant);
  if (refused) return refused;
  const char *host = (const char *)host_cell + 24;
  if (mdk_host_is_disguised_ipv4(host)) return mdk_err_disguised_ipv4();
  char port[16];
  if (!mdk_port_text(port_tagged, port, sizeof port)) return mdk_err_port();
  struct addrinfo *found;
  if (mdk_lookup_addresses(host, port, AI_NUMERICHOST, &found) != 0)
    return mdk_dial_by_name(host, port);
  const struct addrinfo *next = found;
  int fd = mdk_dial_addresses(&next);
  int err = errno;
  freeaddrinfo(found);
  if (fd < 0) return mdk_err_errno(err);
  long long opened = mdk_socket_open(fd);
  return opened ? mdk_ok(opened) : mdk_err_errno(errno);
}
long long mdk_net_connect_start(long long host_cell, long long port_tagged) {
  return mdk_net_connect_start_granted(host_cell, port_tagged, mdk_nil());
}

/* Dials the next address of the borrowed socket's lookup under the descriptor
 * number the socket has, which other calls may be polling. Called with the
 * table's lock held; answers an errno or 0. */
static int mdk_dial_next_locked(mdk_socket *s) {
  int fd = mdk_dial_addresses(&s->lookup->next);
  if (fd < 0) return errno;
  mdk_socket_descriptor_ends_locked(s);
  s->nonblocking = -1;
#ifdef __linux__
  int err = dup3(fd, s->fd, O_CLOEXEC) < 0 ? errno : 0;
#else
  int err = dup2(fd, s->fd) < 0 ? errno : 0;
  if (!err) mdk_keep_from_children(s->fd);
#endif
  close(fd);
  if (!err) s->looking_up = 0;
  return err;
}

/* Answers whether the borrowed socket's lookup still runs. Once it has ended
 * the first address is dialed, and a failure of either is the `Result` cell put
 * in `*failed`. */
static int mdk_dial_looking_up(mdk_socket *s, long long *failed) {
  pthread_mutex_lock(&mdk_sockets.lock);
  int looking_up = s->looking_up, err = 0;
  int running = looking_up && !atomic_load(&s->lookup->done);
  int gai = looking_up && !running ? s->lookup->gai : 0;
  int failure = gai ? s->lookup->failure : 0;
  if (looking_up && !running && !gai) err = mdk_dial_next_locked(s);
  pthread_mutex_unlock(&mdk_sockets.lock);
  if (gai) {
    errno = failure;
    *failed = mdk_err_gai(gai);
  } else if (err) {
    *failed = mdk_err_errno(err);
  }
  return running;
}

/* What a handshake of the borrowed socket that ended with `err`, or 0, leaves:
 * EINPROGRESS when it failed and another address of the name is now dialed. */
static int mdk_dial_answered(mdk_socket *s, int err) {
  struct mdk_lookup *connected = NULL;
  pthread_mutex_lock(&mdk_sockets.lock);
  if (s->lookup && err && s->lookup->next) {
    err = mdk_dial_next_locked(s);
    if (!err) err = EINPROGRESS;
  } else if (!err) {
    connected = s->lookup;
    s->lookup = NULL;
  }
  pthread_mutex_unlock(&mdk_sockets.lock);
  if (connected) mdk_lookup_release(connected);
  return err;
}

/* netConnectCheck : fd -> Result String (Option Unit) — None = still in flight.
 * SO_ERROR alone cannot answer this: it reads 0 both for a connected socket and
 * for one still in EINPROGRESS, so a woken task that trusted it would take an
 * unconnected descriptor for a connected one.  poll(2) with a zero timeout is
 * the discriminator — writability is what completing the handshake signals —
 * and SO_ERROR then says whether what completed was a connection or a refusal.
 * POLLERR/POLLHUP arrive with SO_ERROR set, so they need no arm of their own. */
long long mdk_net_connect_check(long long fd_tagged) {
  mdk_performed_extern("netConnectCheck", 0);
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  long long failed = 0;
  if (mdk_dial_looking_up(s, &failed) || failed) {
    int closed = mdk_socket_release(s, 0);
    return closed ? mdk_err_errno(closed) : failed ? failed : mdk_ok(mdk_none());
  }
  struct pollfd pfd = {.fd = s->fd, .events = POLLOUT};
  int rc = poll(&pfd, 1, 0), err = 0, answered = 0;
  if (rc < 0) {
    err = errno;
  } else if (rc == 0 || !(pfd.revents & (POLLOUT | POLLERR | POLLHUP | POLLNVAL))) {
    err = EINPROGRESS;
  } else {
    socklen_t len = sizeof err;
    if (getsockopt(s->fd, SOL_SOCKET, SO_ERROR, &err, &len) != 0) err = errno;
    err = mdk_dial_answered(s, err);
    answered = err != EINPROGRESS;
  }
  err = mdk_socket_release(s, err);
  if (!answered && mdk_net_would_block(err)) return mdk_ok(mdk_none());
  if (err) return mdk_err_errno(err);
  return mdk_ok(mdk_some(1));  /* Ok (Some ()) */
}

/* netTryAccept : listening fd -> Result String (Option Int) — None = would-block. */
long long mdk_net_try_accept(long long lis_tagged) {
  mdk_performed_extern("netTryAccept", 0);
  mdk_socket *s = mdk_socket_acquire(lis_tagged);
  if (!s) return mdk_err_errno(EBADF);
  int c = mdk_accept(s->fd);
  int err = mdk_socket_release(s, c < 0 ? errno : 0);
  if (err) {
    if (c >= 0) close(c);
    if (mdk_net_would_block(err)) return mdk_ok(mdk_none());
    return mdk_err_errno(err);
  }
#ifdef SO_NOSIGPIPE
  { int on = 1; setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on); }
#endif
  long long opened = mdk_socket_open(c);
  return opened ? mdk_ok(mdk_some(opened)) : mdk_err_errno(errno);
}

/* netTryRecv : fd -> maxBytes -> Result String (Option (Array Int))
 * None = would-block; Some [] = EOF (matches netRecv). */
long long mdk_net_try_recv(long long fd_tagged, long long max_tagged) {
  mdk_performed_extern("netTryRecv", 0);
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  long long max, settled = mdk_net_recv_count(s, max_tagged, &max);
  if (settled == 1) {
    long long *none = (long long *)mdk_alloc(8);
    none[0] = 0;
    return mdk_ok(mdk_some((long long)none));
  }
  if (settled) return settled;
  unsigned char *buf = (unsigned char *)mdk_alloc_private(max);
  ssize_t r = recv(s->fd, buf, (size_t)max, 0);
  int err = mdk_socket_release(s, r < 0 ? errno : 0);
  if (err) {
    if (mdk_net_would_block(err)) return mdk_ok(mdk_none());
    return mdk_err_errno(err);
  }
  long long *cell = (long long *)mdk_alloc(8 * (r + 1));
  cell[0] = (long long)r;
  for (ssize_t i = 0; i < r; i++) cell[i + 1] = (((long long)buf[i]) << 1) | 1;
  return mdk_ok(mdk_some((long long)cell));
}

/* netTryRecvBytes : fd -> maxBytes -> Result String (Option ByteBlock)
 * mdk_net_try_recv delivering a packed block instead of a boxed array: recv(2)
 * writes straight into a block's own payload, so no per-byte boxing loop runs.
 * The block recv writes into is the CEILING one, maxBytes long, because the
 * received size is not known until recv returns.  A short read is then copied
 * down into a block of exactly that size and the ceiling block dropped: the
 * returned value is reachable for as long as the caller holds it, so retaining
 * the ceiling would cost maxBytes of live memory per retained chunk however
 * few bytes arrived.  The copy is O(bytes received), the same order as the
 * recv that produced them.
 * None = would-block; Some (a zero-length block) = EOF (matches netTryRecv). */
long long mdk_net_try_recv_bytes(long long fd_tagged, long long max_tagged) {
  mdk_performed_extern("netTryRecvBytes", 0);
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  long long max, settled = mdk_net_recv_count(s, max_tagged, &max);
  if (settled == 1) return mdk_ok(mdk_some((long long)mdk_byteblock_alloc(0)));
  if (settled) return settled;
  long long *cell = mdk_byteblock_alloc(max);
  ssize_t r = recv(s->fd,
                   mdk_byteblock_bytes((long long)cell), (size_t)max, 0);
  int err = mdk_socket_release(s, r < 0 ? errno : 0);
  if (err) {
    if (mdk_net_would_block(err)) return mdk_ok(mdk_none());
    return mdk_err_errno(err);
  }
  if (r < max) {
    long long *fit = mdk_byteblock_alloc((long long)r);
    if (r > 0) memcpy(mdk_byteblock_bytes((long long)fit),
                      mdk_byteblock_bytes((long long)cell), (size_t)r);
    cell = fit;
  }
  return mdk_ok(mdk_some((long long)cell));
}

/* netTrySend : fd -> Array Int -> Result String (Option Int)
 * None = would-block; Some n = bytes written (may be short). */
long long mdk_net_try_send(long long fd_tagged, long long arr) {
  mdk_performed_extern("netTrySend", 0);
  const long long *a = (const long long *)arr;
  long long n = a[0];
  unsigned char *buf = (unsigned char *)mdk_alloc_private(n ? n : 1);
  for (long long i = 0; i < n; i++) buf[i] = (unsigned char)((a[i + 1] >> 1) & 0xFF);
  int flags = 0;
#ifdef MSG_NOSIGNAL
  flags = MSG_NOSIGNAL;
#endif
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  ssize_t w = send(s->fd, buf, (size_t)n, flags);
  int err = mdk_socket_release(s, w < 0 ? errno : 0);
  if (err) {
    if (mdk_net_would_block(err)) return mdk_ok(mdk_none());
    return mdk_err_errno(err);
  }
  return mdk_ok(mdk_some(MDK_NET_TAG((long long)w)));
}

/* netTrySendFrom : fd -> Array Int -> offset -> Result String (Option Int)
 * `netTrySend` from an offset, copying at most MDK_SEND_CHUNK bytes per call:
 * a caller looping over a large payload pays for the bytes it sends, not for
 * the whole remainder on every retry.  None = would-block; Some n = bytes
 * written from `offset` (may be short, never more than the chunk). */
long long mdk_net_try_send_from(long long fd_tagged, long long arr, long long off_tagged) {
  mdk_performed_extern("netTrySendFrom", 0);
  const long long *a = (const long long *)arr;
  long long len = a[0];
  long long off = off_tagged >> 1;
  if (off < 0) off = 0;
  if (off > len) off = len;
  long long n = len - off;
  if (n > MDK_SEND_CHUNK) n = MDK_SEND_CHUNK;
  unsigned char *buf = (unsigned char *)mdk_alloc_private(n ? n : 1);
  for (long long i = 0; i < n; i++) buf[i] = (unsigned char)((a[off + i + 1] >> 1) & 0xFF);
  int flags = 0;
#ifdef MSG_NOSIGNAL
  flags = MSG_NOSIGNAL;
#endif
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  ssize_t w = send(s->fd, buf, (size_t)n, flags);
  int err = mdk_socket_release(s, w < 0 ? errno : 0);
  if (err) {
    if (mdk_net_would_block(err)) return mdk_ok(mdk_none());
    return mdk_err_errno(err);
  }
  return mdk_ok(mdk_some(MDK_NET_TAG((long long)w)));
}

/* The window [start, end) of a ByteBlock that netSendBytesFrom and
 * netTrySendBytesFrom send.  Unlike the clamping Array Int senders above, a
 * window outside the block is refused: returns 0 and sets *err to the Err
 * value; otherwise returns 1 and sets *n to the byte count, capped at
 * MDK_SEND_CHUNK.  send(2) reads the block's own payload, so nothing is
 * copied. */
static int mdk_net_send_window(const char *who, long long bb, long long start,
                               long long end, long long *n, long long *err) {
  long long len = mdk_byteblock_count(bb);
  if (start < 0 || end < start || end > len) {
    char msg[160];
    snprintf(msg, sizeof msg,
             "%s: window [%lld, %lld) is outside a block of %lld bytes",
             who, start, end, len);
    *err = mdk_err_token("EINVAL", mdk_str_cstr(msg));
    return 0;
  }
  *n = end - start;
  if (*n > MDK_SEND_CHUNK) *n = MDK_SEND_CHUNK;
  return 1;
}

/* netSendBytesFrom : fd -> ByteBlock -> start -> end -> Result String Int. */
long long mdk_net_send_bytes_from(long long fd_tagged, long long bb,
                                  long long start_tagged, long long end_tagged) {
  mdk_performed_extern("netSendBytesFrom", 0);
  long long start = start_tagged >> 1, n = 0, refused = 0;
  if (!mdk_net_send_window("netSendBytesFrom", bb, start, end_tagged >> 1, &n, &refused))
    return refused;
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  ssize_t w = mdk_net_send_wait(s->fd, mdk_byteblock_bytes(bb) + start, (size_t)n);
  int err = mdk_socket_release(s, w < 0 ? errno : 0);
  if (err) return mdk_err_errno(err);
  return mdk_ok(MDK_NET_TAG((long long)w));
}

/* netTrySendBytesFrom : fd -> ByteBlock -> start -> end
 *   -> Result String (Option Int).  None = would-block. */
long long mdk_net_try_send_bytes_from(long long fd_tagged, long long bb,
                                      long long start_tagged, long long end_tagged) {
  mdk_performed_extern("netTrySendBytesFrom", 0);
  long long start = start_tagged >> 1, n = 0, refused = 0;
  if (!mdk_net_send_window("netTrySendBytesFrom", bb, start, end_tagged >> 1, &n, &refused))
    return refused;
  int flags = 0;
#ifdef MSG_NOSIGNAL
  flags = MSG_NOSIGNAL;
#endif
  mdk_socket *s = mdk_socket_acquire(fd_tagged);
  if (!s) return mdk_err_errno(EBADF);
  ssize_t w = send(s->fd, mdk_byteblock_bytes(bb) + start,
                   (size_t)n, flags);
  int err = mdk_socket_release(s, w < 0 ? errno : 0);
  if (err) {
    if (mdk_net_would_block(err)) return mdk_ok(mdk_none());
    return mdk_err_errno(err);
  }
  return mdk_ok(mdk_some(MDK_NET_TAG((long long)w)));
}

/* ---------------------------------------------------------------------------
 * Process entry.  The emitted IR's entry point is `mdk_program_main` (renamed
 * from `@main` in compiler/backend/llvm_emit.mdk); this runtime owns the real
 * C `main`.  We run the whole Medaka pipeline on a dedicated worker thread with
 * a 256 MB stack: Medaka's lexer/parser recurse deeply, and the Linux default
 * 8 MB thread stack overflows on large inputs (macOS previously baked a 512 MB
 * stack via the Mach-O-only `-Wl,-stack_size` link flag, which GNU ld rejects).
 * Self-provisioning the stack here removes the reliance on that link flag on
 * both platforms.
 *
 * The worker MUST be created via GC_pthread_create (GC_THREADS is defined above
 * <gc.h>) so Boehm registers the worker's stack as a GC root; a raw
 * pthread_create'd thread would be invisible to the collector and its live
 * objects would be reclaimed mid-run. */
extern int mdk_program_main(int argc, char **argv);
extern const volatile long long MDK_PROGRAM_ABI_SYMBOL;

struct mdk_main_args {
  int argc;
  char **argv;
  int ret;
  pthread_t maker;
};

/* ---------------------------------------------------------------------------
 * P0-2: "no silent death" signal backstop.  The tree-walking interpreter and
 * deeply-recursive compiled programs can exhaust the 256 MB worker stack; the
 * kernel then delivers SIGSEGV/SIGBUS and, with no handler, the process dies
 * with a bare signal and ZERO output.  We install a SIGSEGV/SIGBUS handler on a
 * dedicated `sigaltstack` (so it can run even when the worker stack is fully
 * exhausted) that prints a clean, coded diagnostic and exits nonzero.
 *
 * Boehm coexistence: without incremental mode (we never call
 * GC_enable_incremental), Boehm does not keep a live SIGSEGV handler during
 * normal operation on the run path.  We nonetheless install AFTER GC_INIT (the
 * `__attribute__((constructor)) mdk_gc_init` runs before `main`) and capture the
 * previous handler via sigaction; for any fault that is NOT stack-overflow-shaped
 * we CHAIN to that previous handler (so a legitimate GC-owned fault, if one ever
 * exists, is still serviced), and only if there is none do we print a generic
 * message and exit — never a silent death.  Only signal-async-safe calls
 * (write/_exit) run in the handler; no allocation, no stdio. */
static char mdk_sigaltstack[256 * 1024];   /* alt stack for the fault handler */
static char *mdk_stack_lo = NULL;          /* worker stack low  address */
static char *mdk_stack_hi = NULL;          /* worker stack high address */
static struct sigaction mdk_old_segv;
static struct sigaction mdk_old_bus;

/* Is `addr` within (or just below the guard page of) the worker stack? */
static int mdk_addr_near_stack(void *addr) {
  if (!addr || !mdk_stack_lo || !mdk_stack_hi) return 0;
  char *a = (char *)addr;
  /* Allow a slack window below the mapped stack for the guard region. */
  return a >= (mdk_stack_lo - (1 << 20)) && a <= mdk_stack_hi;
}

/* The stack pointer of the code a signal interrupted, or NULL on a target whose
   context layout is not listed. */
static char *mdk_interrupted_sp(void *uctx) {
  if (!uctx) return NULL;
  ucontext_t *uc = (ucontext_t *)uctx;
#if defined(__linux__) && defined(__x86_64__)
  return (char *)(uintptr_t)uc->uc_mcontext.gregs[REG_RSP];
#elif defined(__linux__) && defined(__aarch64__)
  return (char *)(uintptr_t)uc->uc_mcontext.sp;
#elif defined(__APPLE__) && defined(__x86_64__)
  return (char *)(uintptr_t)uc->uc_mcontext->__ss.__rsp;
#elif defined(__APPLE__) && defined(__aarch64__)
  return (char *)(uintptr_t)__darwin_arm_thread_state64_get_sp(uc->uc_mcontext->__ss);
#else
  (void)uc;
  return NULL;
#endif
}

/* An overflowing thread faults on its own stack, so its stack pointer has reached
   the low end too.  The collector's heap can end a few KiB below the worker stack,
   and a fault there with stack to spare is an ordinary memory fault.  The margin
   covers a frame that is touched before the pointer moves past the guard. */
static int mdk_fault_is_stack_overflow(void *addr, void *uctx) {
  if (!mdk_addr_near_stack(addr)) return 0;
  char *sp = mdk_interrupted_sp(uctx);
  return !sp || sp <= mdk_stack_lo + (64 << 10);
}

static void mdk_chain_previous(int sig, siginfo_t *info, void *uctx) {
  struct sigaction *old = (sig == SIGBUS) ? &mdk_old_bus : &mdk_old_segv;
  if (old->sa_flags & SA_SIGINFO) {
    if (old->sa_sigaction) { old->sa_sigaction(sig, info, uctx); return; }
  } else if (old->sa_handler != SIG_DFL && old->sa_handler != SIG_IGN) {
    old->sa_handler(sig);
    return;
  }
  /* No previous handler: no silent death — print generic and exit nonzero.
     mdk_stdout_raw_all is async-signal-safe: word reads and write(2) alone. */
  mdk_stdout_raw_all(0);
  mdk_abort_coded(0, "E-FATAL-SIGNAL", "fatal memory fault (segmentation fault)", 0, 0, 0);
  _exit(139);
}

noreturn void mdk_vm_stack_overflow(void) {
  mdk_flush_run_stdout_on_abort();
  mdk_abort_coded(0, "E-STACK-OVERFLOW", "VM stack limit reached (recursion too deep)", 0, 0, 0);
  exit(1);
}

noreturn void mdk_vm_interrupted(void) {
  mdk_flush_run_stdout_on_abort();
  mdk_abort_verbatim("interrupted", 11);
  exit(130);
}

static _Thread_local int mdk_session_inputs;

void mdk_session_input_enter(void) { ++mdk_session_inputs; }

void mdk_session_input_leave(void) {
  if (mdk_session_inputs) --mdk_session_inputs;
}

void mdk_session_withheld(const char *what, const char *instead) {
  if (!mdk_session_inputs) return;
  char text[256];
  int n = snprintf(text, sizeof text, "`medaka repl` does not %s; %s", what, instead);
  mdk_flush_run_stdout_on_abort();
  mdk_abort_verbatim(text, n < (int)sizeof text ? (size_t)n : sizeof text - 1);
  exit(1);
}

static void mdk_fault_handler(int sig, siginfo_t *info, void *uctx) {
  if (mdk_fault_is_stack_overflow(info ? info->si_addr : NULL, uctx)) {
    mdk_stdout_raw_all(0);
    /* No frame below this handler can be resumed. */
    mdk_active_recover = NULL;
    mdk_abort_coded(0, "E-STACK-OVERFLOW", "stack overflow (recursion too deep)", 0, 0, 0);
    mdk_run_end_fatal();
    _exit(134);
  }
  mdk_chain_previous(sig, info, uctx);
}

/* Install the alt stack (per-thread) + the SIGSEGV/SIGBUS handlers.  Called on
 * the worker thread, after its stack bounds have been recorded. */
static void mdk_install_fault_handler(void) {
  stack_t ss;
  ss.ss_sp = mdk_sigaltstack;
  ss.ss_size = sizeof(mdk_sigaltstack);
  ss.ss_flags = 0;
  if (sigaltstack(&ss, NULL) != 0) return;  /* best-effort; skip if unavailable */
  /* The handler allocates nothing and never returns to Medaka code, so the alt
   * stack holds no pointer the collector needs; left a static root, its 256 KiB
   * would be scanned on every collection. */
  GC_exclude_static_roots(mdk_sigaltstack,
                          mdk_sigaltstack + sizeof(mdk_sigaltstack));

  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_sigaction = mdk_fault_handler;
  sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGSEGV, &sa, &mdk_old_segv);
  sigaction(SIGBUS, &sa, &mdk_old_bus);
}

/* Record the running (worker) thread's stack bounds for the fault handler. */
static void mdk_record_stack_bounds(void) {
#ifdef __APPLE__
  void *hi = pthread_get_stackaddr_np(pthread_self());  /* high addr (top) */
  size_t sz = pthread_get_stacksize_np(pthread_self());
  mdk_stack_hi = (char *)hi;
  mdk_stack_lo = (char *)hi - sz;
#else
  pthread_attr_t at;
  if (pthread_getattr_np(pthread_self(), &at) == 0) {
    void *base;
    size_t sz;
    if (pthread_attr_getstack(&at, &base, &sz) == 0) {
      mdk_stack_lo = (char *)base;
      mdk_stack_hi = (char *)base + sz;
    }
    pthread_attr_destroy(&at);
  }
#endif
}

/* Process-level parallelism for the compiler's unit driver
 * (compiler/tools/emit_units.mdk), which binds these three through the C FFI:
 * it forks after the front end, each child lowers a share of the units into
 * the unit store and leaves, and the parent reads the store.
 *
 * The program runs on a worker thread, and the collector may have marker
 * threads; only the forking thread exists in the child.  GC_atfork_prepare
 * takes the collector's locks and quiets its markers, and GC_atfork_child
 * drops every other thread from its table, so the child collects on its own.
 * stdio is flushed first so that no buffered byte is written twice.
 *
 * medakaUnitFork: 0 in the child, the child's pid in the parent, -1 when no
 * process could be made.
 * medakaUnitFailed: without waiting, 1 when a process this one made ended
 * other than by exit 0 or none could be made, and, in a made process, 2 when
 * the process that made it is gone; else 0.
 * medakaUnitJoin: waits until every process this one made has ended, or one
 * has failed; answers as medakaUnitFailed does.
 * medakaUnitExit: ends the calling process at once, running no exit handler,
 * so a child flushes and removes nothing the parent owns.
 *
 * medakaUnitTry and medakaUnitTried are for an attempt the maker can go on
 * without (the driver's emit of a part of the program): the child is not
 * counted among the lowering processes, and its standard output and error go
 * to /dev/null, so whatever it would have said, the maker says, or does not,
 * from its own run.  medakaUnitTry answers as medakaUnitFork does;
 * medakaUnitTried waits for the child [pid] and answers 0 when it ended by
 * exit 0, 1 otherwise.
 * medakaUnitTryTo is medakaUnitTry with the child's standard error in the
 * file [path], emptied first: the maker of an attempt that worked says what
 * the attempt said, the warnings of the modules it checked. */
static int mdk_unit_live = 0;
static int mdk_unit_failed = 0;
static pid_t mdk_unit_maker = 0;

int64_t medakaUnitFork(void) {
  pid_t self = getpid();
  mdk_stdout_enter();
  fflush(NULL);
  mdk_stdout_leave();
  GC_atfork_prepare();
  pid_t pid = fork();
  if (pid == 0) {
    GC_atfork_child();
    mdk_unit_maker = self;
    mdk_unit_live = 0;
    mdk_unit_failed = 0;
  } else {
    GC_atfork_parent();
    if (pid > 0) mdk_unit_live++;
    else mdk_unit_failed = 1;
  }
  return (int64_t)pid;
}

static int64_t mdk_unit_try(const char *said) {
  mdk_stdout_enter();
  fflush(NULL);
  mdk_stdout_leave();
  GC_atfork_prepare();
  pid_t pid = fork();
  if (pid == 0) {
    GC_atfork_child();
    mdk_unit_live = 0;
    mdk_unit_failed = 0;
    int sink = open("/dev/null", O_WRONLY);
    if (sink < 0) _exit(1);
    int errors = said ? open(said, O_WRONLY | O_CREAT | O_TRUNC, 0644) : sink;
    if (errors < 0) _exit(1);
    if (dup2(sink, 1) < 0 || dup2(errors, 2) < 0) _exit(1);
    if (errors != sink && errors > 2) close(errors);
    if (sink > 2) close(sink);
  } else {
    GC_atfork_parent();
  }
  return (int64_t)pid;
}

int64_t medakaUnitTry(void) { return mdk_unit_try(NULL); }

int64_t medakaUnitTryTo(const char *path) { return mdk_unit_try(path); }

int64_t medakaUnitTried(int64_t pid) {
  int status = 0;
  for (;;) {
    pid_t got = waitpid((pid_t)pid, &status, 0);
    if (got < 0 && errno == EINTR) continue;
    if (got < 0) return 1;
    break;
  }
  return WIFEXITED(status) && WEXITSTATUS(status) == 0 ? 0 : 1;
}

static void mdk_unit_reap(int flags) {
  while (mdk_unit_live > 0 && !mdk_unit_failed) {
    int status = 0;
    pid_t pid = waitpid(-1, &status, flags);
    if (pid < 0 && errno == EINTR) continue;
    if (pid == 0) break;
    if (pid < 0) {
      mdk_unit_live = 0;
      mdk_unit_failed = 1;
      break;
    }
    mdk_unit_live--;
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) mdk_unit_failed = 1;
  }
}

int64_t medakaUnitFailed(void) {
  if (mdk_unit_maker != 0 && getppid() != mdk_unit_maker) return 2;
  mdk_unit_reap(WNOHANG);
  return mdk_unit_failed;
}

int64_t medakaUnitJoin(void) {
  mdk_unit_reap(0);
  return mdk_unit_failed;
}

void medakaUnitExit(int64_t code) {
  fflush(NULL);
  _exit((int)code);
}

/* Hands the profile the build baked in to the kernel, when there is one.
 *
 * A profile that grants the whole of every label the kernel can hold is not
 * installed: there is nothing to hold the program to.  `MEDAKA_CONFINE=off`
 * leaves the profile out of one run; whoever starts the program sets it, and
 * by then the program has run nothing.  Where the system cannot hold the
 * program (not Linux, no Landlock, Landlock before Linux 6.2, a processor
 * the system call filter is not written for, valgrind running the program or
 * a kernel without seccomp filters, sixteen profiles around the program
 * already, which is as many as the kernel stacks) it runs
 * without the profile, checked call by call alone, unless
 * `MEDAKA_CONFINE=require` asks for a refusal instead.  Any other failure
 * to install the profile refuses the run, and so does another value of the
 * variable, which would be read as neither.
 *
 * The temporary directory of a held run is made for a program that can start
 * another or call foreign code, which are what write temporary files its own
 * checks never see, unless FileWrite is granted whole.  Where it cannot be
 * made (no `TMPDIR` that can be written, as in a container with a read-only
 * root) the program runs without one: what it starts would have found no
 * place for a temporary file there either. */
void mdk_program_confine(void) {
  mdk_rgn_stats_open();
  /* Under the census a program writes its own line though it enters no site:
   * a build with no site is how the profile measures the program itself
   * (compiler/tools/regions_cmd.mdk). */
  if (mdk_rgn_state == 0 && mdk_rgn_env_is_1("MEDAKA_REGIONS_CENSUS") &&
      !mdk_rgn_env_is_1("MEDAKA_REGIONS"))
    mdk_rgn_init();
  const char *profile = &mdk_program_profile[0];
  if (!profile) return;
  const char *asked = getenv("MEDAKA_CONFINE");
  if (asked && !*asked) asked = 0;
  int off = asked && !strcmp(asked, "off"), require = asked && !strcmp(asked, "require");
  if (asked && !off && !require) {
    fprintf(stderr,
            "medaka: MEDAKA_CONFINE is `%s`; `off` runs this program without the kernel "
            "holding it to its manifest, and `require` refuses to run it where the kernel "
            "cannot\n",
            asked);
    exit(1);
  }
  if (off) return;
  int exec = mdk_profile_has(profile, 'X') || mdk_profile_has(profile, 'x');
  int writes = mdk_profile_has(profile, 'W');
  if (mdk_profile_has(profile, 'R') && writes && mdk_profile_has(profile, 'X') &&
      mdk_profile_has(profile, 'N') && mdk_profile_has(profile, 'L'))
    return;
#ifdef __linux__
  const char *answer =
      mdk_confine_install(profile, (exec || mdk_profile_has(profile, 'F')) && !writes ? 2 : 0);
#else
  const char *answer = "elsewhere";
  (void)exec;
#endif
  if (!*answer) return;
  const char *why = !strcmp(answer, "elsewhere") ? "this system has no way to hold a program"
                    : !strcmp(answer, "none")    ? "this kernel has no Landlock"
                    : !strcmp(answer, "old")     ? "this kernel's Landlock is older than Linux 6.2"
                    : !strcmp(answer, "filter")
                        ? "nothing here installs a system call filter (valgrind is running the "
                          "program, or the kernel has no seccomp)"
                    : !strcmp(answer, "processor")
                        ? "Medaka has no system call filter for this processor"
                    : !strcmp(answer, "deep")
                        ? "the kernel stacks sixteen profiles and this program is started inside "
                          "that many"
                        : 0;
  if (why && !require) return;
  if (why)
    fprintf(stderr,
            "medaka: %s, so nothing but the program's own checks would hold it to its "
            "manifest, and MEDAKA_CONFINE=require asks for the kernel; without that variable "
            "the program runs checked call by call alone\n",
            why);
  else
    fprintf(stderr,
            "medaka: the kernel did not take this program's profile: %s; MEDAKA_CONFINE=off "
            "runs the program checked call by call alone\n",
            answer);
  exit(1);
}

static void *mdk_main_thread(void *p) {
  struct mdk_main_args *a = (struct mdk_main_args *)p;
  mdk_record_stack_bounds();
  mdk_install_fault_handler();
  if (mdk_signal_end_known()) mdk_signal_end_install();
  a->ret = mdk_program_main(a->argc, a->argv);
  mdk_signal_end_hand_over(a->maker);
  return NULL;
}

int main(int argc, char **argv) {
  /* A stale emitter must not link its incompatible closure layout. */
  (void)MDK_PROGRAM_ABI_SYMBOL;
  /* Before the launch thread and the program's own are made: a profile holds
   * the thread that takes it and the threads that thread makes. */
  mdk_set_args(argc, argv);
  if (&mdk_program_confine_hook && mdk_program_confine_hook) mdk_program_confine_hook();
  if (mdk_process_submission_init) mdk_process_submission_init();
  mdk_program_named(argc, argv);
  struct mdk_main_args a;
  a.argc = argc;
  a.argv = argv;
  a.ret = 0;
  a.maker = pthread_self();

  pthread_attr_t attr;
  if (pthread_attr_init(&attr) != 0) {
    fprintf(stderr, "medaka: pthread_attr_init failed\n");
    return 1;
  }
  /* 256 MB: comfortably over the ~32 MB (-O2) / ~128 MB (-O0) measured need. */
  if (pthread_attr_setstacksize(&attr, (size_t)256 * 1024 * 1024) != 0) {
    fprintf(stderr, "medaka: pthread_attr_setstacksize failed\n");
    return 1;
  }

  pthread_t tid;
  int rc = GC_pthread_create(&tid, &attr, mdk_main_thread, &a);
  pthread_attr_destroy(&attr);
  if (rc != 0) {
    fprintf(stderr, "medaka: GC_pthread_create failed\n");
    return 1;
  }
  GC_pthread_join(tid, NULL);
  return a.ret;
}

typedef struct {
  mdk_handle handle; /* first, so that an entry is its stream */
  int fd;
  int writing;
  size_t path_len;
  char *path;
  char *canonical;
  int failed;
  pthread_mutex_t lock;
} mdk_file_stream;

static mdk_handle_table mdk_file_streams = MDK_HANDLE_TABLE(mdk_file_streams, 1);

static int mdk_file_error_kind(int code) {
  switch (code) {
    case ENOENT: return 1;
    case EACCES:
    case EPERM: return 2;
    case EEXIST: return 3;
    case EINVAL:
    case EOVERFLOW: return 4;
    case EISDIR: return 5;
    case ENOTDIR: return 8;
    case EBADF: return 6;
    default: return 7;
  }
}

/* A refusal by the granted authority, which no errno names. */
#define MDK_NOT_CAPABLE 9

static long long mdk_file_error_message(int kind, long long message) {
  long long *tuple = (long long *)mdk_alloc(24);
  tuple[0] = MDK_TUPLE_TAG;
  tuple[1] = ((long long)kind << 1) | 1;
  tuple[2] = message;
  return mdk_err((long long)tuple);
}

/* An error with no kind of its own carries the errno's name before its text, as
 * mdk_err_errno writes it, so that the reader can still tell which it is. */
static long long mdk_file_error(int code) {
  int kind = mdk_file_error_kind(code);
  long long text = mdk_str_cstr(strerror(code));
  if (kind == 7) {
    long long head = mdk_string_append(mdk_str_cstr(mdk_errno_name(code)), mdk_str_cstr(": "));
    text = mdk_string_append(head, text);
  }
  return mdk_file_error_message(kind, text);
}

static mdk_file_stream *mdk_file_stream_acquire(long long tagged_token) {
  return (mdk_file_stream *)mdk_handle_acquire(&mdk_file_streams, tagged_token);
}

static void mdk_file_stream_release(mdk_file_stream *stream) {
  if (!mdk_handle_release(&mdk_file_streams, &stream->handle, NULL)) return;
  pthread_mutex_destroy(&stream->lock);
  free(stream->path);
  free(stream->canonical);
  free(stream);
}

static int mdk_stream_bounds_admit(const char *canonical, long long grant,
                                   int writing);

static long long mdk_file_open_stream(long long path, long long grant, int writing,
                                      int append) {
  if (mdk_name_has_nul(path)) return mdk_file_error(EINVAL);
  long long refused = 0;
  struct mdk_taken_place taken;
  if (mdk_place_take(path, grant, writing, &taken, &refused) < 0)
    return refused ? mdk_file_error_message(MDK_NOT_CAPABLE, refused) : mdk_file_error(errno);
  const char *p = (const char *)path + 24;
  long long path_len = ((const long long *)path)[1];
  mdk_file_stream *stream = (mdk_file_stream *)malloc(sizeof(*stream));
  if (!stream) {
    mdk_place_release(&taken);
    return mdk_file_error(ENOMEM);
  }
  stream->path = (char *)malloc((size_t)path_len + 1);
  if (!stream->path) {
    mdk_place_release(&taken);
    free(stream);
    return mdk_file_error(ENOMEM);
  }
  memcpy(stream->path, p, (size_t)path_len);
  stream->path[path_len] = 0;
  stream->canonical = NULL;
  stream->path_len = (size_t)path_len;
  stream->writing = writing;
  stream->failed = 0;
  if (pthread_mutex_init(&stream->lock, NULL) != 0) {
    mdk_place_release(&taken);
    free(stream->path);
    free(stream);
    return mdk_file_error(ENOMEM);
  }
  /* Opened at its place, and not cut there: the file is cut once the stream
   * has it (below). */
  int flags = writing ? O_WRONLY | O_CREAT : O_RDONLY;
  if (append) flags |= O_APPEND;
  int fd;
  do {
    fd = mdk_place_open(&taken, path, grant, writing, flags, 0666, &refused);
  } while (fd < 0 && !refused && errno == EINTR);
  mdk_place_release(&taken);
  if (fd < 0) {
    int saved = errno;
    pthread_mutex_destroy(&stream->lock);
    free(stream->path);
    free(stream);
    return refused ? mdk_file_error_message(MDK_NOT_CAPABLE, refused) : mdk_file_error(saved);
  }
  struct stat st;
  int stat_result = fstat(fd, &st);
  if (stat_result < 0 || S_ISDIR(st.st_mode)) {
    int saved = stat_result < 0 ? errno : EISDIR;
    close(fd);
    pthread_mutex_destroy(&stream->lock);
    free(stream->path);
    free(stream);
    return mdk_file_error(saved);
  }
  char resolved[PATH_MAX];
  long long refusing = 0;
  enum mdk_held_verdict verdict =
      mdk_descriptor_judged(fd, p, grant, writing, resolved, &refusing);
  int placed = verdict != MDK_HELD_MOVED && verdict != MDK_HELD_FAILED;
  /* A file with no path, such as one removed while a descriptor holds it, is
   * judged by nothing.  With no grant and no bound in force there is nothing
   * to judge it by, and it is opened as `readFile` opens it; the stream then
   * has no place, and a later call under a bound refuses it. */
  if (!placed && mdk_file_bounded(grant, writing)) {
    int saved = verdict == MDK_HELD_MOVED ? EACCES : errno;
    close(fd);
    pthread_mutex_destroy(&stream->lock);
    free(stream->path);
    free(stream);
    return mdk_file_error(saved);
  }
  stream->canonical = placed ? strdup(resolved) : NULL;
  if (placed && !stream->canonical) {
    close(fd);
    pthread_mutex_destroy(&stream->lock);
    free(stream->path);
    free(stream);
    return mdk_file_error(ENOMEM);
  }
  if (verdict == MDK_HELD_OUTSIDE) {
    /* The file left its bound while it was opened: the refusal names the
     * path as written, and not where the file is now. */
    long long message = mdk_refusal(path, refusing, 1);
    close(fd);
    pthread_mutex_destroy(&stream->lock);
    free(stream->path);
    free(stream->canonical);
    free(stream);
    return mdk_file_error_message(MDK_NOT_CAPABLE, message);
  }
  stream->handle.token = mdk_handle_new_token(&mdk_file_streams);
  if (!stream->handle.token) {
    close(fd);
    pthread_mutex_destroy(&stream->lock);
    free(stream->path);
    free(stream->canonical);
    free(stream);
    return mdk_file_error(EMFILE);
  }
  if (writing && !append && S_ISREG(st.st_mode) && ftruncate(fd, 0) < 0) {
    int saved = errno;
    close(fd);
    pthread_mutex_destroy(&stream->lock);
    free(stream->path);
    free(stream->canonical);
    free(stream);
    return mdk_file_error(saved);
  }
  stream->fd = fd;
  long long token = stream->handle.token;
  mdk_handle_insert(&mdk_file_streams, &stream->handle);
  return mdk_ok((token << 1) | 1);
}

long long mdk_file_open_read(long long path, long long grant) {
  mdk_performed_extern("fileOpenReadRaw", 1, path);
  return mdk_file_open_stream(path, grant, 0, 0);
}

long long mdk_file_open_write(long long path, long long grant) {
  mdk_performed_extern("fileOpenWriteRaw", 1, path);
  return mdk_file_open_stream(path, grant, 1, 0);
}

long long mdk_file_open_append(long long path, long long grant) {
  mdk_performed_extern("fileOpenAppendRaw", 1, path);
  return mdk_file_open_stream(path, grant, 1, 1);
}

/* Compare the captured, already-resolved name directly. Resolving that name
 * again would allow a replaced target path to relabel the open descriptor. */
static int mdk_stream_bounds_admit(const char *canonical, long long grant,
                                   int writing) {
  if (!canonical) return !mdk_file_bounded(grant, writing);
  if (!mdk_grant_admits(grant, canonical, 0)) return 0;
  for (struct mdk_file_bound *bound = mdk_file_bounds; bound; bound = bound->parent)
    if (bound->kind == writing && !mdk_file_bound_admits(bound, canonical, 0))
      return 0;
  return 1;
}

/* Judges the name of an open stream: 0, or the error value.  Its file is held,
 * so nothing is opened by the name, and a name that is not there (a log
 * renamed while it is read) ends no stream: such a name and one
 * mdk_text_special names are judged by the canonical form.  The walk is asked
 * first, since that form passes over a way out of the bound and back, and where
 * it admits the name that is the answer, as it is for an open.  A path that is
 * its own canonical form has no link and so no such way. */
static long long mdk_stream_name_judged(long long path, long long grant, int writing) {
  if (!mdk_file_bounded(grant, writing)) return 0;
  const char *p = (const char *)path + 24;
  char canon[PATH_MAX], cwd[PATH_MAX], text[PATH_MAX];
  long long refused = 0;
  int formed = mdk_canon_path(p, 0, canon);
  if (!(formed && getcwd(cwd, sizeof cwd) && mdk_path_text(cwd, p, text)
        && strcmp(text, canon) == 0)) {
    struct mdk_place place;
    enum mdk_judged how = mdk_judge(path, grant, 0, writing, &place, &refused);
    if (how == MDK_JUDGED_PLACED) {
      mdk_place_drop(&place);
      return 0;
    }
    if (how == MDK_JUDGED_FAILED && !mdk_walk_stopped(errno)) {
      mdk_walk_unmade();
      return mdk_file_error(errno);
    }
  }
  if (!refused) refused = mdk_confine_form(path, grant, formed ? canon : 0, 0, writing);
  return refused ? mdk_file_error_message(MDK_NOT_CAPABLE, refused) : 0;
}

/* Check the current authority on every operation. The supplied spelling must
 * match the original one so a caller cannot relabel an open descriptor. */
static long long mdk_file_stream_check(mdk_file_stream *stream, long long path,
                                       long long grant, int writing) {
  if (mdk_name_has_nul(path)) return mdk_file_error(EINVAL);
  long long refused = mdk_stream_name_judged(path, grant, writing);
  if (refused) return refused;
  if (!mdk_stream_bounds_admit(stream->canonical, grant, writing)) {
    /* The refusal names the path the stream was opened by: where that led
     * is outside the bound now in force, and is not told. */
    long long message = mdk_string_append(
        mdk_str_cstr(stream->path),
        mdk_str_cstr(stream->canonical ? " is outside the granted authority"
                                       : " was opened as a file with no path, which no bound admits"));
    return mdk_file_error_message(MDK_NOT_CAPABLE, message);
  }
  long long len = ((const long long *)path)[1];
  if (stream->fd < 0 || stream->writing != writing || len < 0 ||
      (size_t)len != stream->path_len ||
      memcmp((const char *)path + 24, stream->path, stream->path_len))
    return mdk_file_error(EBADF);
  if (stream->failed) return mdk_file_error(EIO);
  return 0;
}

long long mdk_file_read(long long path, long long token, long long tagged_size,
                        long long grant) {
  mdk_performed_extern("fileReadRaw", 1, path);
  long long size = tagged_size >> 1;
  if (size < 0 || size > 1048576) return mdk_file_error(EINVAL);
  mdk_file_stream *stream = mdk_file_stream_acquire(token);
  if (!stream) return mdk_file_error(EBADF);
  pthread_mutex_lock(&stream->lock);
  long long error = mdk_file_stream_check(stream, path, grant, 0);
  if (error) {
    pthread_mutex_unlock(&stream->lock);
    mdk_file_stream_release(stream);
    return error;
  }
  if (size == 0) {
    pthread_mutex_unlock(&stream->lock);
    mdk_file_stream_release(stream);
    long long *empty = (long long *)mdk_alloc(8);
    empty[0] = 0;
    return mdk_ok((long long)empty);
  }
  unsigned char *buffer = (unsigned char *)malloc((size_t)size);
  if (!buffer) {
    pthread_mutex_unlock(&stream->lock);
    mdk_file_stream_release(stream);
    return mdk_file_error(ENOMEM);
  }
  ssize_t count;
  do {
    count = read(stream->fd, buffer, (size_t)size);
  } while (count < 0 && errno == EINTR);
  int saved = errno;
  pthread_mutex_unlock(&stream->lock);
  mdk_file_stream_release(stream);
  if (count < 0) {
    free(buffer);
    return mdk_file_error(saved);
  }
  long long *array = (long long *)mdk_alloc(8 * (count + 1));
  array[0] = count;
  for (ssize_t i = 0; i < count; i++) array[i + 1] = ((long long)buffer[i] << 1) | 1;
  free(buffer);
  return mdk_ok((long long)array);
}

static __attribute__((noinline)) int mdk_file_write_bytes(int fd,
                                                          const long long *bytes,
                                                          long long count) {
  unsigned char buffer[65536];
  int failure = 0;
  for (long long offset = 0; offset < count && !failure;) {
    size_t chunk = count - offset > (long long)sizeof(buffer) ?
                   sizeof(buffer) : (size_t)(count - offset);
    for (size_t i = 0; i < chunk; i++)
      buffer[i] = (unsigned char)((bytes[offset + (long long)i + 1] >> 1) & 255);
    size_t written = 0;
    while (written < chunk) {
      ssize_t n = write(fd, buffer + written, chunk - written);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) { failure = n < 0 ? errno : EIO; break; }
      written += (size_t)n;
    }
    offset += (long long)written;
  }
  return failure;
}

long long mdk_file_write(long long path, long long token, long long array,
                         long long grant) {
  mdk_performed_extern("fileWriteRaw", 1, path);
  mdk_file_stream *stream = mdk_file_stream_acquire(token);
  if (!stream) return mdk_file_error(EBADF);
  pthread_mutex_lock(&stream->lock);
  long long error = mdk_file_stream_check(stream, path, grant, 1);
  if (error) {
    pthread_mutex_unlock(&stream->lock);
    mdk_file_stream_release(stream);
    return error;
  }
  const long long *bytes = (const long long *)array;
  long long count = bytes[0];
  int failure = count ? mdk_file_write_bytes(stream->fd, bytes, count) : 0;
  if (failure) stream->failed = 1;
  pthread_mutex_unlock(&stream->lock);
  mdk_file_stream_release(stream);
  return failure ? mdk_file_error(failure) : mdk_ok(1);
}

/* The block's bytes in one write(2), retried only for what a short write left
 * unwritten.  On a stream opened for appending, the host puts a write's bytes at
 * the end of the file in one piece, so two processes appending to one file never
 * interleave inside a block; a write split into pieces would lose that. */
long long mdk_file_write_block(long long path, long long token, long long bb,
                               long long grant) {
  mdk_performed_extern("fileWriteBlockRaw", 1, path);
  mdk_file_stream *stream = mdk_file_stream_acquire(token);
  if (!stream) return mdk_file_error(EBADF);
  pthread_mutex_lock(&stream->lock);
  long long error = mdk_file_stream_check(stream, path, grant, 1);
  if (error) {
    pthread_mutex_unlock(&stream->lock);
    mdk_file_stream_release(stream);
    return error;
  }
  const char *cell = (const char *)bb;
  long long count = ((const long long *)cell)[1];
  const unsigned char *bytes = (const unsigned char *)(cell + 16);
  int failure = 0;
  long long written = 0;
  while (written < count) {
    ssize_t n = write(stream->fd, bytes + written, (size_t)(count - written));
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) { failure = n < 0 ? errno : EIO; break; }
    written += (long long)n;
  }
  if (failure) stream->failed = 1;
  pthread_mutex_unlock(&stream->lock);
  mdk_file_stream_release(stream);
  return failure ? mdk_file_error(failure) : mdk_ok(1);
}

static long long mdk_file_seek(long long path, long long token, long long tagged_offset,
                               long long grant, int writing) {
  long long offset = tagged_offset >> 1;
  if (offset < 0 || (long long)(off_t)offset != offset)
    return mdk_file_error(EINVAL);
  mdk_file_stream *stream = mdk_file_stream_acquire(token);
  if (!stream) return mdk_file_error(EBADF);
  pthread_mutex_lock(&stream->lock);
  long long error = mdk_file_stream_check(stream, path, grant, writing);
  if (!error && lseek(stream->fd, (off_t)offset, SEEK_SET) == (off_t)-1)
    error = mdk_file_error(errno);
  pthread_mutex_unlock(&stream->lock);
  mdk_file_stream_release(stream);
  return error ? error : mdk_ok(1);
}

long long mdk_file_seek_read(long long path, long long token, long long offset,
                             long long grant) {
  mdk_performed_extern("fileSeekReadRaw", 1, path);
  return mdk_file_seek(path, token, offset, grant, 0);
}

long long mdk_file_seek_write(long long path, long long token, long long offset,
                              long long grant) {
  mdk_performed_extern("fileSeekWriteRaw", 1, path);
  return mdk_file_seek(path, token, offset, grant, 1);
}

static long long mdk_file_close_stream(long long path, long long tagged_token, int writing) {
  mdk_file_stream *stream = mdk_file_stream_acquire(tagged_token);
  if (!stream) return mdk_file_error(EBADF);
  long long len = ((const long long *)path)[1];
  if (stream->writing != writing || len < 0 || (size_t)len != stream->path_len ||
      memcmp((const char *)path + 24, stream->path, stream->path_len) != 0 ||
      !mdk_handle_remove(&mdk_file_streams, &stream->handle)) {
    mdk_file_stream_release(stream);
    return mdk_file_error(EBADF);
  }
  pthread_mutex_lock(&stream->lock);
  int result = close(stream->fd);
  int saved = errno;
  stream->fd = -1;
  pthread_mutex_unlock(&stream->lock);
  mdk_file_stream_release(stream);
  return result ? mdk_file_error(saved) : mdk_ok(1);
}

long long mdk_file_close_read(long long path, long long tagged_token, long long grant) {
  mdk_performed_extern("fileCloseReadRaw", 1, path);
  (void)grant;
  return mdk_file_close_stream(path, tagged_token, 0);
}

long long mdk_file_close_write(long long path, long long tagged_token, long long grant) {
  mdk_performed_extern("fileCloseWriteRaw", 1, path);
  (void)grant;
  return mdk_file_close_stream(path, tagged_token, 1);
}

/* The end of what MDK_HOT_ONLY leaves out. A definition below this line would be in
 * both of the modules a split build compiles, so nothing follows it. */
#endif /* !MDK_HOT_ONLY */
