#ifndef MEDAKA_VM_STACK_H
#define MEDAKA_VM_STACK_H

#include <stddef.h>
#include <stdint.h>

#define MDK_VM_APPLY_FRAME UINT32_MAX
#define MDK_VM_ARRAY_FRAME (UINT32_MAX - 1)
#define MDK_VM_FILE_FRAME (UINT32_MAX - 2)
#define MDK_VM_NATIVE_FRAME (UINT32_MAX - 3)

typedef long long mdk_vm_word;

typedef struct {
  uint32_t function;
  size_t pc;
  size_t base;
  size_t operands;
} mdk_vm_frame;

typedef struct {
  mdk_vm_word *words;
  size_t word_count;
  size_t word_capacity;
  size_t word_limit;
  mdk_vm_frame *frames;
  size_t frame_count;
  size_t frame_capacity;
  size_t frame_limit;
  size_t peak_words;
  size_t peak_frames;
} mdk_vm_stack;

int mdk_vm_stack_init(mdk_vm_stack *, size_t word_limit, size_t frame_limit);
void mdk_vm_stack_destroy(mdk_vm_stack *);
int mdk_vm_stack_resize(mdk_vm_stack *, size_t words);
int mdk_vm_stack_push(mdk_vm_stack *, mdk_vm_word);
int mdk_vm_stack_frame(mdk_vm_stack *, mdk_vm_frame);

#endif
