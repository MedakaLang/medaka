#ifndef MEDAKA_VM_VALUE_H
#define MEDAKA_VM_VALUE_H

#include "stack.h"
#include "../medaka_abi.h"
#include <stdint.h>

/* Whether `value` is a word of an `Option` that names no cell and no immediate:
   `None`, or a `Some` of such a word (compiler/RUNTIME-DESIGN.md §8.8). */
static inline int mdk_vm_option_word(mdk_vm_word value) {
  return value > 0 && MDK_IS_OPTION_WORD(value);
}

mdk_vm_word *mdk_vm_heap_cell(mdk_vm_word, size_t minimum_words);
/* The same, with the words of the cell's block. */
mdk_vm_word *mdk_vm_heap_cell_words(mdk_vm_word, size_t minimum_words, size_t *words);
mdk_vm_word *mdk_vm_cell(mdk_vm_word, size_t minimum_words);
int mdk_vm_string(mdk_vm_word);
int mdk_vm_byteblock(mdk_vm_word, size_t *length);
int mdk_vm_array(mdk_vm_word, size_t *length);
size_t mdk_vm_storage_words(mdk_vm_word);
int mdk_vm_tuple(mdk_vm_word, uint32_t fields);
int mdk_vm_cons(mdk_vm_word);
int mdk_vm_list(mdk_vm_word);
/* `result` is what appending a proper list onto `right` gave, after
   `mdk_vm_list` accepted both operands: a long `right` makes `result` a list
   the next check need not walk. */
void mdk_vm_list_appended(mdk_vm_word result, mdk_vm_word right);
int mdk_vm_string_list(mdk_vm_word);
mdk_vm_word mdk_vm_make_cell(mdk_vm_word header, size_t count, const mdk_vm_word *fields);
mdk_vm_word mdk_vm_list_builder_new(void);
int mdk_vm_list_builder_append(mdk_vm_word builder, mdk_vm_word item);
int mdk_vm_list_builder_finish(mdk_vm_word builder, mdk_vm_word tail, mdk_vm_word *result);

#endif
