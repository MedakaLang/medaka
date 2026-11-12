#ifndef MEDAKA_VM_DICTIONARY_H
#define MEDAKA_VM_DICTIONARY_H

#include "object.h"

mdk_vm_word mdk_vm_dictionary_new(const mdk_vm_dictionary_template *, const mdk_vm_word *);
/* A VM cell is recognised by its private prefix; a native cell by the
   program's instance table, which a NULL program leaves empty. */
int mdk_vm_dictionary(const mdk_vm_program *, mdk_vm_word);
int mdk_vm_dictionary_field(const mdk_vm_program *, mdk_vm_word, uint32_t, int method,
                            mdk_vm_word *);
mdk_vm_word mdk_vm_dictionary_hash(const unsigned char *, size_t);

#endif
