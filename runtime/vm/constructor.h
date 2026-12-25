#ifndef MEDAKA_VM_CONSTRUCTOR_H
#define MEDAKA_VM_CONSTRUCTOR_H

#include "object.h"

unsigned mdk_vm_builtin_type(const unsigned char *, size_t, const unsigned char *, size_t);
int mdk_vm_link_constructor(unsigned, mdk_vm_constructor *);
mdk_vm_word mdk_vm_construct(const mdk_vm_constructor *, const mdk_vm_word *);
int mdk_vm_constructor_test(mdk_vm_word, const mdk_vm_constructor *);
const char *mdk_vm_constructor_registry(mdk_vm_program *);
int mdk_vm_project_field(const mdk_vm_program *, mdk_vm_word, uint32_t, mdk_vm_word *);
uint32_t mdk_vm_switch_target(const mdk_vm_switch *, mdk_vm_word);
/* The payload of a `Some`; 0 for the `None` word, which has none. */
int mdk_vm_some_payload(mdk_vm_word value, mdk_vm_word *result);

#endif
