#ifndef MEDAKA_VM_DICTIONARY_H
#define MEDAKA_VM_DICTIONARY_H

#include "object.h"

mdk_vm_word mdk_vm_dictionary_new(const mdk_vm_dictionary_template *, const mdk_vm_word *);
int mdk_vm_dictionary(mdk_vm_word);
int mdk_vm_dictionary_field(mdk_vm_word, uint32_t, int method, mdk_vm_word *);
mdk_vm_word mdk_vm_dictionary_hash(const unsigned char *, size_t);

#endif
