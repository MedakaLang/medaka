#ifndef MEDAKA_VM_BUDGET_H
#define MEDAKA_VM_BUDGET_H

#include "object.h"

typedef struct mdk_vm_budget {
  struct mdk_vm_budget *parent, *root;
  mdk_vm_stack *stack;
  uint64_t steps, start, deadline;
  size_t word_base, frame_base, word_ceiling, frame_ceiling;
  size_t peak_words, peak_frames;
} mdk_vm_budget;

int mdk_vm_budget_enter(mdk_vm_budget *, mdk_vm_stack *, uint64_t);
int mdk_vm_budget_borrows(const mdk_vm_word *);
int mdk_vm_budget_tick(mdk_vm_budget *);
void mdk_vm_budget_leave(mdk_vm_budget *, mdk_vm_result *);

#endif
