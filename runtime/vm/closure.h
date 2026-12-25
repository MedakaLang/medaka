#ifndef MEDAKA_VM_CLOSURE_H
#define MEDAKA_VM_CLOSURE_H

#include "object.h"

#define MDK_VM_CAPTURE_START (MDK_CLOSURE_CAPTURE_START + 2)
mdk_vm_word mdk_vm_closure_new(const mdk_vm_program *, uint32_t, const mdk_vm_word *);
/* The closure of a function reference (kind 0 or 1) over `captures`. One that
   captures nothing is made once: programs cannot tell two of them apart. */
mdk_vm_word mdk_vm_closure_of(const mdk_vm_program *, mdk_vm_reference *, const mdk_vm_word *captures);
mdk_vm_word mdk_vm_enter_closure(mdk_vm_word, const mdk_vm_word *);
int mdk_vm_closure_target(mdk_vm_word, const mdk_vm_program *current,
                          const mdk_vm_program **owner, uint32_t *target);

#endif
