#ifndef MEDAKA_VM_EXPORTS_H
#define MEDAKA_VM_EXPORTS_H

#include "native.h"

typedef struct {
  const char *module, *name;
  uint32_t arity;
  union {
    mdk_vm_native_fn entry;
    const mdk_vm_native_fn *slot_entries;
  };
  mdk_vm_word closure;
  const mdk_vm_word *global;
  const mdk_vm_word *slots;
  uint32_t supers, requirements, slot_count;
} mdk_vm_native_export;

/* A function exports a raw entry, an ordinary native closure, or both. With
   both, the closure remains the language value and the VM uses the raw entry
   to execute it. A global exports its cell (arity 0). An instance exports
   its slot closure words and optional parallel raw entry pointers (arity 0; the row's name is
   the instance key and its module the owner of the impl). An instance row
   carries the instance's super, `requires` and slot counts; `slots` points at
   `slot_count` closure words (possibly none).
   Function and global rows leave the instance fields zero.
   Names, entries and closures remain live during loading; executable code and
   global cells must outlive the program. A global cell holds 0 until the
   native initialiser stores its value. */
mdk_vm_program *mdk_vm_load_with_exports(const void *, size_t,
                                        const mdk_vm_native_export *, size_t, mdk_vm_fault *);

/* `entries` ascends by module, then name. */
typedef struct {
  const mdk_vm_native_export *entries;
  size_t count;
  const struct mdk_vm_adapters *adapters;
} mdk_vm_export_index;

/* An index of a host's table: every row is checked, and the rows are copied. The
   collector owns what an index holds. */
const char *mdk_vm_exports_init(mdk_vm_export_index *, const mdk_vm_native_export *, size_t);
/* An index of a package's table, which outlives it. The compiler wrote the rows,
   in order; the loader checks each row a program uses, and no other. */
const char *mdk_vm_exports_package(mdk_vm_export_index *, const mdk_vm_native_export *, size_t);
/* A native image registers its lifted code once, keyed by its static export
   table. Every closure of a lifted function shares this ABI and carries its
   own environment. The rows, and the image, outlive all programs that use its
   code. */
typedef struct {
  mdk_vm_word code, vector, arity;
  mdk_vm_native_fn entry;
} mdk_vm_lifted_adapter;
void mdk_register_closure_adapters(const void *, const mdk_vm_lifted_adapter *, long long);
/* The caller has validated closure as an ordinary native closure. */
mdk_vm_native_fn mdk_vm_export_adapter(const struct mdk_vm_adapters *, mdk_vm_word);
static inline mdk_vm_native_fn mdk_vm_resolve_native_entry(
    const struct mdk_vm_adapters *adapters, mdk_vm_word closure, mdk_vm_native_fn entry) {
  if (entry == mdk_vm_native_closure_call && adapters) {
    mdk_vm_native_fn adapter = mdk_vm_export_adapter(adapters, closure);
    if (adapter) return adapter;
  }
  return entry;
}
/* The instance row whose key is `key`, whatever module owns it. */
const mdk_vm_native_export *mdk_vm_exports_find_instance(const mdk_vm_export_index *,
  const unsigned char *key, size_t key_size);
const mdk_vm_native_export *mdk_vm_exports_find(const mdk_vm_export_index *,
  const unsigned char *, size_t, const unsigned char *, size_t);

#endif
