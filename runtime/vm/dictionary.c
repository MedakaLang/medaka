#include "dictionary.h"
#include "value.h"
#include <gc.h>
#include <limits.h>
#include <pthread.h>
#include <string.h>

extern void *mdk_alloc(long long);

static const char dictionary_identity = 0;
static pthread_once_t displacement_once = PTHREAD_ONCE_INIT;

static void register_displacement(void) {
  GC_register_displacement(2 * sizeof(mdk_vm_word));
}

/* The private prefix identifies the allocation without changing the native
   dictionary header or field offsets. Its displaced pointer is a GC root even
   when arbitrary interior pointers are disabled. */
static const mdk_vm_dictionary_template *layout(mdk_vm_word value) {
  if (!value || (value & 1)) return NULL;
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

int mdk_vm_dictionary(mdk_vm_word value) { return layout(value) != NULL; }

mdk_vm_word mdk_vm_dictionary_new(const mdk_vm_dictionary_template *t,
                                  const mdk_vm_word *witnesses) {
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

int mdk_vm_dictionary_field(mdk_vm_word value, uint32_t index, int method,
                             mdk_vm_word *result) {
  const mdk_vm_dictionary_template *t = layout(value);
  if (!t) return 0;
  uint64_t end = (uint64_t)t->supers + t->method_count;
  if (method ? index < t->supers || index >= end :
      index >= end + t->requirements || (index >= t->supers && index < end)) return 0;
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
