/* Opt-in, single-mutator relocation pilot. Not linked by ordinary Medaka builds.
 * Each record has one scalar header followed by compiler-declared tagged fields.
 * Roots and fields are odd immediates or exact managed bases, never raw pointers.
 */
#define _GNU_SOURCE
#include <inttypes.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

typedef struct Object {
    uint64_t fields;
    uintptr_t forwarded;
    uint64_t data[];
} Object;
_Static_assert(offsetof(Object, data) == 16, "pilot metadata ABI");
extern void relocate_stack(uintptr_t, uintptr_t, uint64_t (*)(uint64_t));
extern uint64_t map_root_visits, map_frames;
static unsigned char *space[2], *starts[2];
static size_t capacity, used, copied;
static int active, stress, protect_old;
static uint64_t allocations, requested, collections, copied_bytes, peak_live;

static void fail(const char *message) {
    fprintf(stderr, "GC pilot: %s\n", message);
    exit(97);
}
static size_t object_bytes(uint64_t fields) {
    if (fields > (SIZE_MAX / 8) - 3) fail("record size overflow");
    return (size_t)(fields + 3) * 8;
}
static size_t setting(const char *name, size_t fallback) {
    const char *s = getenv(name);
    if (!s) return fallback;
    char *end;
    unsigned long long value = strtoull(s, &end, 10);
    if (!*s || *end || !value || value > 536870912) fail("invalid heap setting");
    return (size_t)value;
}
static void initialize(void) {
    if (space[0]) return;
    size_t page = (size_t)sysconf(_SC_PAGESIZE);
    capacity = setting("GC_PILOT_HEAP", 1048576);
    capacity = (capacity + page - 1) / page * page;
    stress = getenv("GC_PILOT_STRESS") != NULL;
    protect_old = getenv("GC_PILOT_PROTECT") != NULL;
    for (int i = 0; i < 2; ++i) {
        space[i] = mmap(NULL, capacity, PROT_READ | PROT_WRITE,
                        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        starts[i] = calloc(capacity / 8, 1);
        if (space[i] == MAP_FAILED || !starts[i]) fail("cannot reserve semispaces");
    }
}
static uint64_t forward(uint64_t word) {
    if (word & 1) return word;
    uintptr_t base = (uintptr_t)space[active];
    uintptr_t p = (uintptr_t)word;
    if (p < base + offsetof(Object, data) || p >= base + used ||
        (p - base) % 8 || !starts[active][(p - base) / 8])
        fail("root or field is not a managed record base");
    Object *old = (Object *)(p - offsetof(Object, data));
    if (old->forwarded) return old->forwarded;
    size_t bytes = object_bytes(old->fields);
    if (bytes > capacity - copied) fail("live set exceeds semispace");
    Object *fresh = (Object *)(space[1 - active] + copied);
    memcpy(fresh, old, bytes);
    fresh->forwarded = 0;
    starts[1 - active][(copied + offsetof(Object, data)) / 8] = 1;
    copied += bytes;
    old->forwarded = (uintptr_t)fresh->data;
    return old->forwarded;
}
static void collect(uintptr_t sp, uintptr_t pc) {
    int next = 1 - active;
    if (mprotect(space[next], capacity, PROT_READ | PROT_WRITE)) fail("cannot unprotect destination");
    memset(starts[next], 0, capacity / 8);
    copied = 0;
    relocate_stack(sp, pc, forward);
    size_t scan = 0;
    while (scan < copied) {
        Object *o = (Object *)(space[next] + scan);
        for (uint64_t i = 0; i < o->fields; ++i)
            o->data[i + 1] = forward(o->data[i + 1]);
        scan += object_bytes(o->fields);
    }
    if (scan != copied) fail("corrupt record layout");
    copied_bytes += copied;
    if (copied > peak_live) peak_live = copied;
    memset(space[active], 0xa4, used);
    if (protect_old && mprotect(space[active], capacity, PROT_NONE)) fail("cannot protect evacuated space");
    active = next;
    used = copied;
    ++collections;
}
void *allocate_c(uint64_t request, uintptr_t sp, uintptr_t pc) {
    if (request != 16 && request != 24) fail("unsupported record layout");
    uint64_t fields = request / 8 - 1;
    initialize();
    size_t bytes = object_bytes(fields);
    if (bytes > capacity) fail("record exceeds semispace");
    if (stress || bytes > capacity - used) collect(sp, pc);
    if (bytes > capacity - used) fail("live set leaves no allocation space");
    Object *o = (Object *)(space[active] + used);
    memset(o, 0, bytes);
    o->fields = fields;
    starts[active][(used + offsetof(Object, data)) / 8] = 1;
    used += bytes;
    ++allocations;
    requested += (fields + 1) * 8;
    return o->data;
}


void poll_c(uintptr_t sp, uintptr_t pc) { initialize(); collect(sp, pc); }
void report_stats(void) {
    fprintf(stderr, "allocations=%" PRIu64 " collections=%" PRIu64 " copied=%" PRIu64 " roots=%" PRIu64 " frames=%" PRIu64 "\n",
            allocations,collections,copied_bytes,map_root_visits,map_frames);
    for (int i=0;i<2;++i) if (space[i]) { munmap(space[i],capacity); free(starts[i]); }
}
