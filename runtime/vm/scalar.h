#ifndef MEDAKA_VM_SCALAR_H
#define MEDAKA_VM_SCALAR_H

#include "opcodes.h"
#include "stack.h"

#define MDK_VM_INT_LOW (-(INT64_C(1) << 62))
#define MDK_VM_INT_HIGH ((INT64_C(1) << 62) - 1)

static inline mdk_vm_word mdk_vm_tag(long long value) {
  uint64_t bits = (uint64_t)value << 1 | 1;
  mdk_vm_word word;
  memcpy(&word, &bits, sizeof(word));
  return word;
}

/* The Bool word of a comparison opcode, of two tagged words or a three-way
   result and zero. */
static inline mdk_vm_word mdk_vm_compare(unsigned opcode, long long a, long long b) {
  switch (opcode) {
    case MDK_BC_EQ: return a == b ? 3 : 1;
    case MDK_BC_NE: return a != b ? 3 : 1;
    case MDK_BC_LT: return a < b ? 3 : 1;
    case MDK_BC_LE: return a <= b ? 3 : 1;
    case MDK_BC_GT: return a > b ? 3 : 1;
    default: return a >= b ? 3 : 1;
  }
}

#endif
