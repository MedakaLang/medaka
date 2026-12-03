#ifndef MEDAKA_VM_NATIVE_H
#define MEDAKA_VM_NATIVE_H

#include "object.h"

#define MDK_VM_NATIVE_CAPTURE_START (MDK_CLOSURE_CAPTURE_START + 3)

typedef enum {
  MDK_VM_NATIVE_INVALID, MDK_VM_NATIVE_VALUE, MDK_VM_NATIVE_TRANSFER, MDK_VM_NATIVE_TRANSFER_AT
} mdk_vm_native_kind;

struct mdk_vm_native_result {
  mdk_vm_native_kind kind;
  mdk_vm_word value;
  uint32_t count;
  mdk_vm_word *arguments;
};

/* Trusted raw vectors borrow arguments for this invocation. Construct transfers
   with the transfer helpers. A located transfer stores the packed callback
   site in the word following its owned argument vector. */
mdk_vm_word mdk_vm_native_new(const mdk_vm_program *, uint32_t, mdk_vm_native_fn,
                              uint32_t, const mdk_vm_word *);
int mdk_vm_native_target(mdk_vm_word, const mdk_vm_program **, uint32_t *, mdk_vm_native_fn *);
void mdk_vm_native_value(mdk_vm_native_result *, mdk_vm_word);
void mdk_vm_native_transfer(mdk_vm_native_result *, mdk_vm_word, uint32_t, const mdk_vm_word *);
void mdk_vm_native_transfer_at(mdk_vm_native_result *, mdk_vm_word, uint32_t,
                               const mdk_vm_word *, uint64_t);
mdk_vm_word mdk_vm_enter_native(mdk_vm_word, const mdk_vm_word *);
int mdk_vm_native_closure(mdk_vm_word, uint32_t *);
/* The caller has established the cell contains the full closure header. */
int mdk_vm_native_cell_arity(const mdk_vm_word *, uint32_t *);
void mdk_vm_native_closure_call(mdk_vm_word, const mdk_vm_word *, mdk_vm_native_result *);

#endif
