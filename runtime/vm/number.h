#ifndef MEDAKA_VM_NUMBER_H
#define MEDAKA_VM_NUMBER_H

#include "stack.h"
#include "../medaka_runtime.h"

int mdk_vm_number_fits(unsigned kind, uint64_t bits);
mdk_vm_word mdk_vm_number(unsigned kind, uint64_t bits);
int mdk_vm_number_bits(unsigned kind, mdk_vm_word, uint64_t *);
int mdk_vm_number_binary(unsigned opcode, unsigned kind, mdk_vm_word, mdk_vm_word, mdk_vm_word *);
int mdk_vm_number_binary_source(unsigned opcode, unsigned kind, mdk_vm_word, mdk_vm_word,
                                mdk_vm_word *, const struct mdk_source_location *);
int mdk_vm_number_negate(unsigned kind, mdk_vm_word, mdk_vm_word *);
int mdk_vm_number_conversion(unsigned opcode, mdk_vm_word, mdk_vm_word *);

#endif
