#ifndef MEDAKA_VM_EXTERNS_H
#define MEDAKA_VM_EXTERNS_H

#include "stack.h"
#include "../medaka_runtime.h"

typedef struct {
  const char *name;
  uint32_t arity;
  int (*invoke)(const mdk_vm_word *, mdk_vm_word *, const struct mdk_source_location *);
  int located;
  /* It gives a result for every argument of its type and has no effect, so a
     leaf run may call it (`totalCalls` in backend/extern_catalog.mdk). */
  int total;
} mdk_vm_extern;

const mdk_vm_extern *mdk_vm_extern_find(const unsigned char *, size_t);

#endif
