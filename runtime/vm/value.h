#ifndef MEDAKA_VM_VALUE_H
#define MEDAKA_VM_VALUE_H

#include "stack.h"
#include <stdint.h>

mdk_vm_word *mdk_vm_heap_cell(mdk_vm_word, size_t minimum_words);
mdk_vm_word *mdk_vm_cell(mdk_vm_word, size_t minimum_words);
int mdk_vm_string(mdk_vm_word);
int mdk_vm_byteblock(mdk_vm_word, size_t *length);
int mdk_vm_array(mdk_vm_word, size_t *length);
int mdk_vm_field(mdk_vm_word, uint32_t index, mdk_vm_word *result);
int mdk_vm_tuple(mdk_vm_word, uint32_t fields);
int mdk_vm_cons(mdk_vm_word);
int mdk_vm_list(mdk_vm_word);
int mdk_vm_string_list(mdk_vm_word);
mdk_vm_word mdk_vm_make_cell(mdk_vm_word header, size_t count, const mdk_vm_word *fields);
mdk_vm_word mdk_vm_list_builder_new(void);
int mdk_vm_list_builder_append(mdk_vm_word builder, mdk_vm_word item);
int mdk_vm_list_builder_finish(mdk_vm_word builder, mdk_vm_word tail, mdk_vm_word *result);

#endif
