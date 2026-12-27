#include "dictionary.h"
#include "value.h"
#include <gc.h>
#include <limits.h>
#include <pthread.h>
#include <string.h>

extern void *mdk_alloc(long long);
/* runtime/medaka_rt.c: read by the generational mode's check of the marks. */
extern int mdk_gc_displacement_16;

static const char dictionary_identity = 0;
static pthread_once_t displacement_once = PTHREAD_ONCE_INIT;

static void register_displacement(void) {
  GC_register_displacement(2 * sizeof(mdk_vm_word));
  mdk_gc_displacement_16 = 1;
}

enum {
  PREPARED_PLACES = sizeof(((mdk_vm_program *)0)->prepared_layouts) / sizeof(mdk_vm_dictionary_template *),
  PREPARED_TRIES = 4
};

static size_t prepared_bucket(mdk_vm_word value) {
  uintptr_t bits = (uintptr_t)value >> 4;
  return (bits ^ (bits >> 5)) % PREPARED_PLACES;
}

/* The private prefix identifies the allocation without changing the native
   dictionary header or field offsets. Its displaced pointer is a GC root even
   when arbitrary interior pointers are disabled. */
static const mdk_vm_dictionary_template *layout(const mdk_vm_program *program, mdk_vm_word value) {
  if (!value || (value & 1)) return NULL;
  if (program) {
    const mdk_vm_dictionary_template *known;
    for (size_t i = 0, at = prepared_bucket(value);
         i < PREPARED_TRIES && (known = program->prepared_layouts[at]); ++i, at = (at + 1) % PREPARED_PLACES)
      if (known->prepared == value) return known;
  }
  mdk_vm_word *base = GC_base((void *)(uintptr_t)value);
  if (!base || (uintptr_t)value != (uintptr_t)base + 2 * sizeof(*base) ||
      GC_size(base) < 3 * sizeof(*base) ||
      base[0] != (mdk_vm_word)(uintptr_t)&dictionary_identity) return NULL;
  const mdk_vm_dictionary_template *t = (const void *)mdk_vm_heap_cell(
      base[1], (sizeof(*t) + sizeof(*base) - 1) / sizeof(*base));
  if (!t) return NULL;
  const mdk_vm_program *p = (const void *)mdk_vm_heap_cell(
      (mdk_vm_word)(uintptr_t)t->owner, (sizeof(*p) + sizeof(*base) - 1) / sizeof(*base));
  if (!p || p->identity != &mdk_vm_program_identity || t->reference >= p->reference_count ||
      p->references[t->reference].kind != 9 || p->references[t->reference].dictionary != t)
    return NULL;
  uint64_t words = UINT64_C(3) + t->supers + t->method_count + t->requirements;
  if (words > GC_size(base) / sizeof(*base) || base[2] != t->header) return NULL;
  return t;
}

/* A native cell carries no prefix. It is a GC base or a registered static cell
   whose first word is the header of an instance the program knows, and it is
   long enough for that instance's fields. Typing is trusted to make a cell
   with a known 63-bit instance header that instance's dictionary. */
static const mdk_vm_instance *native_instance(const mdk_vm_program *p, mdk_vm_word value) {
  const mdk_vm_word *cell = p && p->instance_count ? mdk_vm_cell(value, 1) : NULL;
  if (!cell) return NULL;
  size_t lo = 0, hi = p->instance_count;
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    const mdk_vm_instance *instance = p->instances + mid;
    if (instance->header == cell[0])
      return instance->ambiguous ? NULL : mdk_vm_cell(value, (size_t)1 + instance->supers + instance->slots +
                                    instance->requirements) ? instance : NULL;
    if (instance->header < cell[0]) lo = mid + 1;
    else hi = mid;
  }
  return NULL;
}

/* Native dictionaries proven for a program since the last collection, for the
   reason `closure.c` gives of its rows. The addresses are hidden, so a row
   keeps neither the cell nor the program alive. */
enum { PROVEN = 16 };
static _Thread_local struct {
  GC_hidden_pointer value, program;
  const mdk_vm_instance *instance;
  GC_word collection;
} proven[PROVEN];

static inline unsigned proven_row(mdk_vm_word value) {
  return (unsigned)(((uintptr_t)value >> 4) ^ ((uintptr_t)value >> 8)) & (PROVEN - 1);
}

static inline const mdk_vm_instance *proven_layout(const mdk_vm_program *p, mdk_vm_word value) {
  unsigned row = proven_row(value);
  return proven[row].instance && proven[row].value == GC_HIDE_POINTER((void *)(uintptr_t)value) &&
         proven[row].program == GC_HIDE_POINTER((void *)(uintptr_t)p) &&
         proven[row].collection == GC_get_gc_no() ? proven[row].instance : NULL;
}

static const mdk_vm_instance *native_layout(const mdk_vm_program *p, mdk_vm_word value) {
  const mdk_vm_instance *instance = native_instance(p, value);
  if (!instance) return NULL;
  unsigned row = proven_row(value);
  proven[row].value = GC_HIDE_POINTER((void *)(uintptr_t)value);
  proven[row].program = GC_HIDE_POINTER((void *)(uintptr_t)p);
  proven[row].instance = instance;
  proven[row].collection = GC_get_gc_no();
  return instance;
}

int mdk_vm_dictionary(const mdk_vm_program *p, mdk_vm_word value) {
  return proven_layout(p, value) || layout(p, value) || native_layout(p, value);
}

mdk_vm_word mdk_vm_dictionary_new(const mdk_vm_dictionary_template *t,
                                  const mdk_vm_word *witnesses) {
  if (t->prepared && ((!t->supers && !t->requirements) || witnesses[0] == t->prepared_witness))
    return t->prepared;
  uint64_t words = UINT64_C(3) + t->supers + t->method_count + t->requirements;
  if (words > SIZE_MAX / sizeof(mdk_vm_word) || words > LLONG_MAX / sizeof(mdk_vm_word)) return 0;
  if (pthread_once(&displacement_once, register_displacement)) return 0;
  mdk_vm_word *base = mdk_alloc((long long)(words * sizeof(*base)));
  if (!base) return 0;
  base[0] = (mdk_vm_word)(uintptr_t)&dictionary_identity;
  base[1] = (mdk_vm_word)(uintptr_t)t;
  base[2] = t->header;
  if (t->supers) memcpy(base + 3, witnesses, (size_t)t->supers * sizeof(*base));
  if (t->method_count)
    memcpy(base + 3 + t->supers, t->closures, (size_t)t->method_count * sizeof(*base));
  if (t->requirements)
    memcpy(base + 3 + t->supers + t->method_count, witnesses + t->supers,
           (size_t)t->requirements * sizeof(*base));
  return (mdk_vm_word)(uintptr_t)(base + 2);
}

mdk_vm_word mdk_vm_prepare_dictionary(mdk_vm_program *p, mdk_vm_dictionary_template *t,
                                      const mdk_vm_word *witness) {
  if (!t->prepared) {
    t->prepared = mdk_vm_dictionary_new(t, witness);
    if (!t->prepared) return 0;
    if (witness) t->prepared_witness = *witness;
    /* A template that finds no free place is still found, by its cell. */
    size_t at = prepared_bucket(t->prepared);
    for (size_t i = 0; i < PREPARED_TRIES; ++i, at = (at + 1) % PREPARED_PLACES)
      if (!p->prepared_layouts[at]) { p->prepared_layouts[at] = t; break; }
  }
  return !witness || *witness == t->prepared_witness ? t->prepared : 0;
}

int mdk_vm_dictionary_field(const mdk_vm_program *p, mdk_vm_word value, uint32_t index,
                             int method, mdk_vm_word *result) {
  uint64_t supers, end, requirements;
  const mdk_vm_instance *instance = proven_layout(p, value);
  const mdk_vm_dictionary_template *t = instance ? NULL : layout(p, value);
  if (!t && !instance) instance = native_layout(p, value);
  if (t) {
    supers = t->supers; end = supers + t->method_count; requirements = t->requirements;
  } else if (instance) {
    supers = instance->supers; end = supers + instance->slots;
    requirements = instance->requirements;
  } else return 0;
  if (method ? index < supers || index >= end :
      index >= end + requirements || (index >= supers && index < end)) return 0;
  *result = ((mdk_vm_word *)(uintptr_t)value)[(size_t)index + 1];
  return 1;
}

/* Input is validated UTF-8. Native hashName folds Unicode scalars with djb2
   and truncates to the signed 63-bit Int range after each step. */
mdk_vm_word mdk_vm_dictionary_hash(const unsigned char *text, size_t length) {
  uint64_t hash = 5381;
  for (size_t i = 0; i < length;) {
    unsigned c = text[i++], extra = 0;
    uint32_t scalar = c;
    if (c >= 0xf0) { scalar = c & 7; extra = 3; }
    else if (c >= 0xe0) { scalar = c & 15; extra = 2; }
    else if (c >= 0xc0) { scalar = c & 31; extra = 1; }
    while (extra--) scalar = scalar << 6 | (text[i++] & 63);
    hash = (hash * 33 + scalar) & UINT64_C(0x7fffffffffffffff);
  }
  if (hash & UINT64_C(0x4000000000000000)) hash |= UINT64_C(0x8000000000000000);
  mdk_vm_word result;
  memcpy(&result, &hash, sizeof(result));
  return result;
}
