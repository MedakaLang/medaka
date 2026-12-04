#ifndef MEDAKA_VM_INTEGER_H
#define MEDAKA_VM_INTEGER_H

#include "number.h"

/* Inputs remain rooted by the caller until the returned cell is published. */
int mdk_vm_integer_cached(unsigned opcode, const mdk_vm_word *, mdk_vm_word *, mdk_vm_u64_cache *);
int mdk_vm_integer(unsigned opcode, const mdk_vm_word *, mdk_vm_word *);

#endif
