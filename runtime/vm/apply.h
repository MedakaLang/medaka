#ifndef MEDAKA_VM_APPLY_H
#define MEDAKA_VM_APPLY_H

#include "closure.h"

int mdk_vm_callable(mdk_vm_word, const mdk_vm_program **, uint32_t *, mdk_vm_word *, uint32_t *);
mdk_vm_word mdk_vm_pap(mdk_vm_word, uint32_t, const mdk_vm_word *);

#endif
