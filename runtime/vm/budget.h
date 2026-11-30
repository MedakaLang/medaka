#ifndef MEDAKA_VM_BUDGET_H
#define MEDAKA_VM_BUDGET_H

#include "object.h"

typedef struct mdk_vm_budget {
  struct mdk_vm_budget *parent, *root;
  mdk_vm_stack *stack;
  const mdk_vm_program *program;
  uint64_t steps, start, deadline;
  size_t word_base, frame_base, word_ceiling, frame_ceiling;
  size_t peak_words, peak_frames;
} mdk_vm_budget;

int mdk_vm_budget_enter(mdk_vm_budget *, mdk_vm_stack *, const mdk_vm_program *, uint64_t);
int mdk_vm_budget_initializing(const mdk_vm_program *);
int mdk_vm_budget_borrows(const mdk_vm_word *);
static inline int mdk_vm_budget_tick(mdk_vm_budget *scope) {
  if (scope->root->steps >= scope->deadline) return 0;
  ++scope->root->steps;
  return 1;
}
void mdk_vm_budget_leave(mdk_vm_budget *, mdk_vm_result *);

#endif
