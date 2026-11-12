#ifndef MEDAKA_VM_EXPORTS_H
#define MEDAKA_VM_EXPORTS_H

#include "native.h"

typedef struct {
  const char *module, *name;
  uint32_t arity;
  mdk_vm_native_fn entry;
  mdk_vm_word closure;
  const mdk_vm_word *global;
} mdk_vm_native_export;

/* Each row sets exactly one of a trusted, captureless raw entry, an ordinary
   native closure of the row's arity, or the cell of a global value (arity 0).
   Names, entries and closures remain live during loading; executable code and
   global cells must outlive the program. A global cell holds 0 until the
   native initialiser stores its value. */
mdk_vm_program *mdk_vm_load_with_exports(const void *, size_t,
                                        const mdk_vm_native_export *, size_t, mdk_vm_fault *);

typedef struct {
  mdk_vm_native_export *entries;
  size_t count;
} mdk_vm_export_index;

const char *mdk_vm_exports_init(mdk_vm_export_index *, const mdk_vm_native_export *, size_t);
void mdk_vm_exports_destroy(mdk_vm_export_index *);
const mdk_vm_native_export *mdk_vm_exports_find(const mdk_vm_export_index *,
  const unsigned char *, size_t, const unsigned char *, size_t);

#endif
