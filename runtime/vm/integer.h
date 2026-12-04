#ifndef MEDAKA_VM_INTEGER_H
#define MEDAKA_VM_INTEGER_H

#include "number.h"

static inline uint64_t mdk_vm_u64_shift(uint64_t value, uint64_t count, int left) {
  if (count >= 64) return 0;
  return left ? value << count : value >> count;
}

/* Inputs remain rooted by the caller until the returned cell is published. */
int mdk_vm_integer_cached(unsigned opcode, const mdk_vm_word *, mdk_vm_word *, mdk_vm_u64_cache *);
int mdk_vm_integer(unsigned opcode, const mdk_vm_word *, mdk_vm_word *);

#endif
