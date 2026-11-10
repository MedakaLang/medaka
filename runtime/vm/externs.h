#ifndef MEDAKA_VM_EXTERNS_H
#define MEDAKA_VM_EXTERNS_H

#include "stack.h"

typedef struct {
  const char *name;
  uint32_t arity;
  int (*invoke)(const mdk_vm_word *, mdk_vm_word *);
} mdk_vm_extern;

const mdk_vm_extern *mdk_vm_extern_find(const unsigned char *, size_t);

#endif
