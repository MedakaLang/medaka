#ifndef MEDAKA_VM_APPLY_H
#define MEDAKA_VM_APPLY_H

#include "closure.h"
#include "native.h"

typedef struct {
  const mdk_vm_program *owner;
  uint32_t target, arity, saved;
  mdk_vm_word closure;
  mdk_vm_native_fn native;
} mdk_vm_callable_info;

int mdk_vm_callable(mdk_vm_word, mdk_vm_callable_info *);
mdk_vm_word mdk_vm_pap(mdk_vm_word, uint32_t, const mdk_vm_word *);

#endif
