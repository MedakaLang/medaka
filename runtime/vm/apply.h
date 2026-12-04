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

int mdk_vm_callable(mdk_vm_word, const mdk_vm_program *current, mdk_vm_callable_info *);
/* The caller has resolved this closure and its owning program. The original
   closure is needed when applying a PAP's saved arguments. */
int mdk_vm_apply_resolved(const mdk_vm_program *, uint32_t target, mdk_vm_word closure,
                          const mdk_vm_word *, uint32_t count, mdk_vm_limits,
                          mdk_vm_result *, mdk_vm_fault *);
mdk_vm_word mdk_vm_pap(mdk_vm_word, uint32_t, const mdk_vm_word *);

#endif
