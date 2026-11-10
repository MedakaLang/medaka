#ifndef MEDAKA_VM_INTEGER_H
#define MEDAKA_VM_INTEGER_H

#include "stack.h"

/* Inputs remain rooted by the caller until the returned cell is published. */
int mdk_vm_integer(unsigned opcode, const mdk_vm_word *, mdk_vm_word *);

#endif
