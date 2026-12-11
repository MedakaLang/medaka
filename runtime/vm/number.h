#ifndef MEDAKA_VM_NUMBER_H
#define MEDAKA_VM_NUMBER_H

#include "stack.h"
#include "../medaka_runtime.h"

/* An execution keeps strong references to boxes it allocated. A hit therefore
   proves the cell's address and capacity even across a collection. The slots
   mean nothing until `live` is set: an execution starts with `live` clear and
   the first box clears them, so one that boxes no U64 never pays for it. */
enum { MDK_VM_U64_CACHE_SLOTS = 32 };
typedef struct {
  int live;
  mdk_vm_word boxes[MDK_VM_U64_CACHE_SLOTS];
  mdk_vm_word zero_one[2];
} mdk_vm_u64_cache;

mdk_vm_word mdk_vm_box_u64(mdk_vm_u64_cache *, uint64_t);
int mdk_vm_u64_bits(const mdk_vm_u64_cache *, mdk_vm_word, uint64_t *);
int mdk_vm_number_fits(unsigned kind, uint64_t bits);
mdk_vm_word mdk_vm_number(unsigned kind, uint64_t bits);
int mdk_vm_number_bits(unsigned kind, mdk_vm_word, uint64_t *);
int mdk_vm_number_binary(unsigned opcode, unsigned kind, mdk_vm_word, mdk_vm_word, mdk_vm_word *);
int mdk_vm_number_binary_source(unsigned opcode, unsigned kind, mdk_vm_word, mdk_vm_word,
                                mdk_vm_word *, const struct mdk_source_location *, mdk_vm_u64_cache *);
int mdk_vm_number_negate(unsigned kind, mdk_vm_word, mdk_vm_word *);
int mdk_vm_number_conversion(unsigned opcode, mdk_vm_word, mdk_vm_word *);

#endif
