#include "exports.h"
#include <gc.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

static int compare_exports(const void *left, const void *right) {
  const mdk_vm_native_export *a = left, *b = right;
  int module = strcmp(a->module, b->module);
  return module ? module : strcmp(a->name, b->name);
}

/* Most ordinary native closures have no adapter. An absent bit rules out the
   key; a present bit still requires an exact match in the sorted rows. */
enum { FILTER_BITS = 2048 };
typedef struct { uint64_t bits[FILTER_BITS / 64]; } adapter_filter;

static unsigned adapter_bit(mdk_vm_word key) {
  uint64_t address = (uint64_t)key;
  return (unsigned)((address >> 4) ^ (address >> 12) ^ (address >> 20)) & (FILTER_BITS - 1);
}

static void filter_add(adapter_filter *filter, mdk_vm_word key) {
  unsigned bit = adapter_bit(key);
  filter->bits[bit >> 6] |= UINT64_C(1) << (bit & 63);
}

static int filter_maybe(const adapter_filter *filter, mdk_vm_word key) {
  unsigned bit = adapter_bit(key);
  return (filter->bits[bit >> 6] & (UINT64_C(1) << (bit & 63))) != 0;
}

struct code_image {
  const struct code_image *next;
  const void *exports;
  size_t count;
  adapter_filter filter;
  mdk_vm_lifted_adapter rows[];
};
static _Atomic(const struct code_image *) code_images;

typedef struct {
  mdk_vm_word closure;
  mdk_vm_native_fn entry;
} native_adapter;

struct mdk_vm_adapters {
  const struct code_image *code;
  size_t count;
  adapter_filter filter;
  native_adapter rows[];
};

/* Each sorted row starts with its lookup key. */
static int compare_adapters(const void *left, const void *right) {
  const mdk_vm_word *a = left, *b = right;
  return (*a > *b) - (*a < *b);
}

void mdk_register_closure_adapters(const void *exports, const mdk_vm_lifted_adapter *rows, long long count) {
  if (!exports || !rows || count <= 0 ||
      (uint64_t)count > (SIZE_MAX - sizeof(struct code_image)) / sizeof(*rows)) abort();
  struct code_image *image = malloc(sizeof(*image) + count * sizeof(*rows));
  if (!image) abort();
  image->exports = exports;
  image->count = (size_t)count;
  image->filter = (adapter_filter){0};
  memcpy(image->rows, rows, image->count * sizeof(*rows));
  qsort(image->rows, image->count, sizeof(*rows), compare_adapters);
  for (size_t i = 0; i < image->count; ++i) {
    const mdk_vm_lifted_adapter *row = &image->rows[i];
    if (!row->code || !row->vector || !row->entry || (uint64_t)row->arity > UINT32_MAX ||
        (i && row->code == image->rows[i - 1].code)) abort();
    filter_add(&image->filter, row->code);
  }
  image->next = atomic_load_explicit(&code_images, memory_order_relaxed);
  while (!atomic_compare_exchange_weak_explicit(&code_images, &image->next, image,
                                                memory_order_release, memory_order_relaxed)) {}
}

mdk_vm_native_fn mdk_vm_export_adapter(const struct mdk_vm_adapters *adapters, mdk_vm_word closure) {
  if (filter_maybe(&adapters->filter, closure)) {
    const native_adapter *exact = bsearch(&closure, adapters->rows, adapters->count,
                                          sizeof(*exact), compare_adapters);
    if (exact) return exact->entry;
  }
  const struct code_image *code = adapters->code;
  if (!code) return NULL;
  const mdk_vm_word *cell = (const void *)(uintptr_t)closure;
  if (!filter_maybe(&code->filter, cell[MDK_CLOSURE_CODE_SLOT])) return NULL;
  const mdk_vm_lifted_adapter *row = bsearch(cell + MDK_CLOSURE_CODE_SLOT, code->rows, code->count,
                                             sizeof(*row), compare_adapters);
  return row && row->vector == cell[MDK_CLOSURE_VECTOR_SLOT] && row->arity == cell[0]
           ? row->entry : NULL;
}

static const char *prepare(mdk_vm_export_index *index, const mdk_vm_native_export *exports,
                           size_t count, int managed) {
  *index = (mdk_vm_export_index){0};
  if ((count && !exports) || count > SIZE_MAX / sizeof(*exports))
    return "invalid native export table";
  if (!count) return NULL;
  const size_t max_adapters = (SIZE_MAX - sizeof(struct mdk_vm_adapters)) / sizeof(native_adapter);
  size_t adapters = 0;
  for (size_t i = 0; i < count; ++i) {
    uint32_t arity;
    if (!exports[i].module || !*exports[i].module || !exports[i].name ||
        !*exports[i].name ||
        ((!exports[i].slots && exports[i].entry) || exports[i].closure) +
                !!exports[i].global + !!exports[i].slots != 1 ||
        (exports[i].closure && !mdk_vm_native_closure(exports[i].closure, &arity)))
      return "invalid native export";
    if ((exports[i].global || exports[i].slots) && exports[i].arity)
      return "native export global has an arity";
    if (!exports[i].slots && (exports[i].supers || exports[i].requirements ||
                              exports[i].slot_count))
      return "invalid native export instance counts";
    if (exports[i].closure && arity != exports[i].arity)
      return "native export closure arity mismatch";
    size_t added = 0;
    if (exports[i].slots && exports[i].slot_entries) {
      for (uint32_t j = 0; j < exports[i].slot_count; ++j) {
        if (!exports[i].slot_entries[j]) continue;
        if (!mdk_vm_native_closure(exports[i].slots[j], &arity))
          return "native slot adapter requires an ordinary closure";
        ++added;
      }
    } else if (exports[i].closure && exports[i].entry) {
      added = 1;
    }
    if (added > max_adapters - adapters) return "native adapter table too large";
    adapters += added;
  }
  const struct code_image *code = atomic_load_explicit(&code_images, memory_order_acquire);
  while (code && code->exports != exports) code = code->next;
  if (adapters || code) {
    /* Programs retain the index after a loader or session releases its table. */
    struct mdk_vm_adapters *map = GC_malloc(sizeof(*map) + adapters * sizeof(*map->rows));
    if (!map) return "could not allocate native adapter index";
    map->count = adapters;
    map->code = code;
    map->filter = (adapter_filter){0};
    for (size_t i = 0, j = 0; i < count; ++i) {
      if (exports[i].slots && exports[i].slot_entries) {
        for (uint32_t k = 0; k < exports[i].slot_count; ++k)
          if (exports[i].slot_entries[k])
            map->rows[j++] = (native_adapter){exports[i].slots[k], exports[i].slot_entries[k]};
      } else if (exports[i].closure && exports[i].entry)
        map->rows[j++] = (native_adapter){exports[i].closure, exports[i].entry};
    }
    qsort(map->rows, adapters, sizeof(*map->rows), compare_adapters);
    for (size_t i = 0; i < adapters; ++i) {
      if (i && map->rows[i].closure == map->rows[i - 1].closure &&
          map->rows[i].entry != map->rows[i - 1].entry)
        return "conflicting native closure adapters";
      filter_add(&map->filter, map->rows[i].closure);
    }
    index->adapters = map;
  }
  index->entries = managed ? GC_malloc(count * sizeof(*exports)) : malloc(count * sizeof(*exports));
  if (!index->entries) return "could not allocate native export index";
  index->count = count;
  memcpy(index->entries, exports, count * sizeof(*exports));
  qsort(index->entries, count, sizeof(*exports), compare_exports);
  for (size_t i = 1; i < count; ++i)
    if (!compare_exports(index->entries + i - 1, index->entries + i)) {
      if (!managed) mdk_vm_exports_destroy(index);
      else *index = (mdk_vm_export_index){0};
      return "duplicate native export identity";
    }
  return NULL;
}

const char *mdk_vm_exports_init(mdk_vm_export_index *index, const mdk_vm_native_export *exports, size_t count) {
  return prepare(index, exports, count, 0);
}

const char *mdk_vm_exports_managed(mdk_vm_export_index *index, const mdk_vm_native_export *exports, size_t count) {
  return prepare(index, exports, count, 1);
}

void mdk_vm_exports_destroy(mdk_vm_export_index *index) {
  free(index->entries);
  *index = (mdk_vm_export_index){0};
}

/* A linear scan: the index is sorted by (module, name), not by key. The caller
   asks once per kind-5 reference at load, so the cost is references times rows. */
const mdk_vm_native_export *mdk_vm_exports_find_instance(const mdk_vm_export_index *index,
  const unsigned char *key, size_t key_size) {
  for (size_t i = 0; i < index->count; ++i) {
    const mdk_vm_native_export *entry = index->entries + i;
    if (entry->slots && strlen(entry->name) == key_size && !memcmp(entry->name, key, key_size))
      return entry;
  }
  return NULL;
}

static int compare_name(const unsigned char *bytes, size_t length, const char *name) {
  size_t other = strlen(name), common = length < other ? length : other;
  int order = memcmp(bytes, name, common);
  return order ? order : length < other ? -1 : length > other;
}

const mdk_vm_native_export *mdk_vm_exports_find(const mdk_vm_export_index *index,
  const unsigned char *module, size_t module_size, const unsigned char *name, size_t name_size) {
  size_t low = 0, high = index->count;
  while (low < high) {
    size_t mid = low + (high - low) / 2;
    const mdk_vm_native_export *entry = index->entries + mid;
    int order = compare_name(module, module_size, entry->module);
    if (!order) order = compare_name(name, name_size, entry->name);
    if (!order) return entry;
    if (order < 0) high = mid;
    else low = mid + 1;
  }
  return NULL;
}
