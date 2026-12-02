#include "exports.h"
#include <gc.h>
#include <stdlib.h>
#include <string.h>

static int compare_exports(const void *left, const void *right) {
  const mdk_vm_native_export *a = left, *b = right;
  int module = strcmp(a->module, b->module);
  return module ? module : strcmp(a->name, b->name);
}

typedef struct {
  mdk_vm_word closure;
  mdk_vm_native_fn entry;
} native_adapter;

struct mdk_vm_adapters {
  size_t count;
  native_adapter rows[];
};

static int compare_adapters(const void *left, const void *right) {
  const native_adapter *a = left, *b = right;
  return (a->closure > b->closure) - (a->closure < b->closure);
}

mdk_vm_native_fn mdk_vm_export_adapter(const struct mdk_vm_adapters *adapters, mdk_vm_word closure) {
  const native_adapter key = {.closure = closure};
  const native_adapter *row = bsearch(&key, adapters->rows, adapters->count,
                                      sizeof(*adapters->rows), compare_adapters);
  return row ? row->entry : NULL;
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
  if (adapters) {
    /* Programs retain the index after a loader or session releases its table. */
    struct mdk_vm_adapters *map = GC_malloc(sizeof(*map) + adapters * sizeof(*map->rows));
    if (!map) return "could not allocate native adapter index";
    map->count = adapters;
    for (size_t i = 0, j = 0; i < count; ++i) {
      if (exports[i].slots && exports[i].slot_entries) {
        for (uint32_t k = 0; k < exports[i].slot_count; ++k)
          if (exports[i].slot_entries[k])
            map->rows[j++] = (native_adapter){exports[i].slots[k], exports[i].slot_entries[k]};
      } else if (exports[i].closure && exports[i].entry)
        map->rows[j++] = (native_adapter){exports[i].closure, exports[i].entry};
    }
    qsort(map->rows, adapters, sizeof(*map->rows), compare_adapters);
    for (size_t i = 1; i < adapters; ++i)
      if (map->rows[i].closure == map->rows[i - 1].closure &&
          map->rows[i].entry != map->rows[i - 1].entry)
        return "conflicting native closure adapters";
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
