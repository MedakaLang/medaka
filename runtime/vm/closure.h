#ifndef MEDAKA_VM_CLOSURE_H
#define MEDAKA_VM_CLOSURE_H

#include "object.h"

#define MDK_VM_CAPTURE_START (MDK_CLOSURE_CAPTURE_START + 2)
mdk_vm_word mdk_vm_closure_new(const mdk_vm_program *, uint32_t, const mdk_vm_word *);
mdk_vm_word mdk_vm_enter_closure(mdk_vm_word, const mdk_vm_word *);
int mdk_vm_closure_target(mdk_vm_word, const mdk_vm_program *current,
                          const mdk_vm_program **owner, uint32_t *target);

#endif
