#include "exports.h"
#include <gc.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

static int compare_exports(const void *left, const void *right) {
  const mdk_vm_native_export *a = left, *b = right;
  int module = a->module == b->module ? 0 : strcmp(a->module, b->module);
  return module ? module : strcmp(a->name, b->name);
}

/* Closed hash tables of adapters, a power of two of places at most half full.
   An empty place has a zero key; a key is an address and never zero. */
static size_t places_for(size_t count) {
  size_t places = 8;
  while (places < 2 * count) places *= 2;
  return places;
}

static size_t first_place(mdk_vm_word key, size_t mask) {
  return (size_t)(((uint64_t)key * UINT64_C(0x9E3779B97F4A7C15)) >> 32) & mask;
}

/* What a native image registered, and its rows by code address, built by the
   first load of its export table: a process that loads no program needs none. */
struct code_table {
  size_t mask;
  mdk_vm_lifted_adapter rows[];
};

struct code_image {
  const struct code_image *next;
  const void *exports;
  const mdk_vm_lifted_adapter *rows;
  size_t count;
  _Atomic(const struct code_table *) table;
};
static _Atomic(struct code_image *) code_images;

typedef struct {
  mdk_vm_word closure;
  mdk_vm_native_fn entry;
} native_adapter;

struct mdk_vm_adapters {
  const struct code_table *code;
  size_t mask;
  native_adapter rows[];
};

void mdk_register_closure_adapters(const void *exports, const mdk_vm_lifted_adapter *rows, long long count) {
  if (!exports || !rows || count <= 0 || (uint64_t)count > SIZE_MAX / 8 / sizeof(*rows)) abort();
  struct code_image *image = malloc(sizeof(*image));
  if (!image) abort();
  image->exports = exports;
  image->rows = rows;
  image->count = (size_t)count;
  atomic_init(&image->table, NULL);
  image->next = atomic_load_explicit(&code_images, memory_order_relaxed);
  while (!atomic_compare_exchange_weak_explicit(&code_images, (struct code_image **)&image->next, image,
                                                memory_order_release, memory_order_relaxed)) {}
}

static const struct code_table *code_table_of(const void *exports) {
  struct code_image *image = atomic_load_explicit(&code_images, memory_order_acquire);
  while (image && image->exports != exports) image = (struct code_image *)image->next;
  if (!image) return NULL;
  const struct code_table *known = atomic_load_explicit(&image->table, memory_order_acquire);
  if (known) return known;
  size_t places = places_for(image->count);
  struct code_table *table = calloc(1, sizeof(*table) + places * sizeof(*table->rows));
  if (!table) abort();
  table->mask = places - 1;
  for (size_t i = 0; i < image->count; ++i) {
    const mdk_vm_lifted_adapter *row = &image->rows[i];
    if (!row->code || !row->vector || !row->entry || (uint64_t)row->arity > UINT32_MAX) abort();
    size_t at = first_place(row->code, table->mask);
    while (table->rows[at].code) {
      if (table->rows[at].code == row->code) abort();
      at = (at + 1) & table->mask;
    }
    table->rows[at] = *row;
  }
  if (atomic_compare_exchange_strong_explicit(&image->table, &known, table,
                                              memory_order_acq_rel, memory_order_acquire)) return table;
  free(table);
  return known;
}

/* 0 when the closure already has another adapter. */
static int add_adapter(struct mdk_vm_adapters *map, mdk_vm_word closure, mdk_vm_native_fn entry) {
  size_t at = first_place(closure, map->mask);
  while (map->rows[at].closure && map->rows[at].closure != closure) at = (at + 1) & map->mask;
  if (map->rows[at].closure) return map->rows[at].entry == entry;
  map->rows[at] = (native_adapter){closure, entry};
  return 1;
}

mdk_vm_native_fn mdk_vm_export_adapter(const struct mdk_vm_adapters *adapters, mdk_vm_word closure) {
  for (size_t at = first_place(closure, adapters->mask); adapters->rows[at].closure;
       at = (at + 1) & adapters->mask)
    if (adapters->rows[at].closure == closure) return adapters->rows[at].entry;
  const struct code_table *code = adapters->code;
  if (!code) return NULL;
  const mdk_vm_word *cell = (const void *)(uintptr_t)closure;
  mdk_vm_word key = cell[MDK_CLOSURE_CODE_SLOT];
  if (!key) return NULL;
  for (size_t at = first_place(key, code->mask); code->rows[at].code; at = (at + 1) & code->mask) {
    const mdk_vm_lifted_adapter *row = &code->rows[at];
    if (row->code == key)
      return row->vector == cell[MDK_CLOSURE_VECTOR_SLOT] && row->arity == cell[0] ? row->entry : NULL;
  }
  return NULL;
}

/* The rows a host wrote are checked in full before any is used. */
static const char *check_exports(const mdk_vm_native_export *exports, size_t count) {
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
    if (exports[i].slots && exports[i].slot_entries)
      for (uint32_t j = 0; j < exports[i].slot_count; ++j)
        if (exports[i].slot_entries[j] && !mdk_vm_native_closure(exports[i].slots[j], &arity))
          return "native slot adapter requires an ordinary closure";
  }
  return NULL;
}

static const char *index_adapters(mdk_vm_export_index *index, const mdk_vm_native_export *exports,
                                  size_t count) {
  const size_t most = SIZE_MAX / 8 / sizeof(native_adapter);
  size_t adapters = 0;
  for (size_t i = 0; i < count; ++i) {
    size_t added = 0;
    if (exports[i].slots && exports[i].slot_entries)
      for (uint32_t j = 0; j < exports[i].slot_count; ++j) added += !!exports[i].slot_entries[j];
    else added = exports[i].closure && exports[i].entry;
    if (added > most - adapters) return "native adapter table too large";
    adapters += added;
  }
  const struct code_table *code = code_table_of(exports);
  if (!adapters && !code) return NULL;
  /* Programs retain the index after a loader or session releases its table. */
  size_t places = places_for(adapters);
  struct mdk_vm_adapters *map = GC_malloc(sizeof(*map) + places * sizeof(*map->rows));
  if (!map) return "could not allocate native adapter index";
  map->code = code;
  map->mask = places - 1;
  int agree = 1;
  for (size_t i = 0; i < count; ++i)
    if (exports[i].slots && exports[i].slot_entries) {
      for (uint32_t j = 0; j < exports[i].slot_count; ++j)
        if (exports[i].slot_entries[j])
          agree &= add_adapter(map, exports[i].slots[j], exports[i].slot_entries[j]);
    } else if (exports[i].closure && exports[i].entry)
      agree &= add_adapter(map, exports[i].closure, exports[i].entry);
  if (!agree) return "conflicting native closure adapters";
  index->adapters = map;
  return NULL;
}

static int ascending(const mdk_vm_native_export *exports, size_t count) {
  for (size_t i = 1; i < count; ++i)
    if (compare_exports(exports + i - 1, exports + i) >= 0) return 0;
  return 1;
}

static const char *prepare(mdk_vm_export_index *index, const mdk_vm_native_export *exports,
                           size_t count, int package) {
  *index = (mdk_vm_export_index){0};
  if ((count && !exports) || count > SIZE_MAX / sizeof(*exports))
    return "invalid native export table";
  if (!count) return NULL;
  const char *reason = package ? NULL : check_exports(exports, count);
  if (!reason) reason = index_adapters(index, exports, count);
  if (reason) return reason;
  index->count = count;
  if (package && ascending(exports, count)) {
    index->entries = exports;
    return NULL;
  }
  mdk_vm_native_export *sorted = GC_malloc(count * sizeof(*exports));
  if (!sorted) return "could not allocate native export index";
  memcpy(sorted, exports, count * sizeof(*exports));
  qsort(sorted, count, sizeof(*exports), compare_exports);
  if (!ascending(sorted, count)) {
    *index = (mdk_vm_export_index){0};
    return "duplicate native export identity";
  }
  index->entries = sorted;
  return NULL;
}

const char *mdk_vm_exports_init(mdk_vm_export_index *index, const mdk_vm_native_export *exports, size_t count) {
  return prepare(index, exports, count, 0);
}

const char *mdk_vm_exports_package(mdk_vm_export_index *index, const mdk_vm_native_export *exports, size_t count) {
  return prepare(index, exports, count, 1);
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
