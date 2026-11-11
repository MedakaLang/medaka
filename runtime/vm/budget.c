#include "budget.h"
#include <string.h>

static _Thread_local mdk_vm_budget *active;

static size_t ceiling(size_t base, size_t local, size_t parent) {
  return local > parent - base ? parent : base + local;
}

int mdk_vm_budget_enter(mdk_vm_budget *scope, mdk_vm_stack *stack,
                         const mdk_vm_program *program, uint64_t steps) {
  memset(scope, 0, sizeof(*scope));
  scope->parent = active;
  scope->root = active ? active->root : scope;
  scope->stack = stack;
  scope->program = program;
  scope->start = scope->root->steps;
  scope->deadline = steps && steps < UINT64_MAX - scope->start
    ? scope->start + steps : UINT64_MAX;
  scope->word_ceiling = stack->word_limit;
  scope->frame_ceiling = stack->frame_limit;
  if (active) {
    /* Ancestor stacks remain suspended until this execution returns. */
    scope->word_base = active->word_base + active->stack->word_count;
    scope->frame_base = active->frame_base + active->stack->frame_count;
    if (scope->word_base >= active->word_ceiling ||
        scope->frame_base >= active->frame_ceiling) return 0;
    scope->word_ceiling = ceiling(scope->word_base, stack->word_limit, active->word_ceiling);
    scope->frame_ceiling = ceiling(scope->frame_base, stack->frame_limit, active->frame_ceiling);
    if (active->deadline < scope->deadline) scope->deadline = active->deadline;
  }
  stack->word_limit = scope->word_ceiling - scope->word_base;
  stack->frame_limit = scope->frame_ceiling - scope->frame_base;
  active = scope;
  return 1;
}

int mdk_vm_budget_initializing(const mdk_vm_program *program) {
  if (program->init_state != MDK_VM_INITIALIZING) return 0;
  for (mdk_vm_budget *scope = active; scope; scope = scope->parent)
    if (scope->program == program) return 1;
  return 0;
}

int mdk_vm_budget_borrows(const mdk_vm_word *arguments) {
  for (mdk_vm_budget *scope = active; scope; scope = scope->parent)
    if (scope->stack->words == arguments) return 1;
  return 0;
}

int mdk_vm_budget_tick(mdk_vm_budget *scope) {
  if (scope->root->steps >= scope->deadline) return 0;
  ++scope->root->steps;
  return 1;
}

void mdk_vm_budget_leave(mdk_vm_budget *scope, mdk_vm_result *result) {
  size_t words = scope->word_base + scope->stack->peak_words;
  size_t frames = scope->frame_base + scope->stack->peak_frames;
  if (words > scope->peak_words) scope->peak_words = words;
  if (frames > scope->peak_frames) scope->peak_frames = frames;
  if (scope->parent) {
    if (scope->peak_words > scope->parent->peak_words) scope->parent->peak_words = scope->peak_words;
    if (scope->peak_frames > scope->parent->peak_frames) scope->parent->peak_frames = scope->peak_frames;
  }
  if (result) {
    result->steps = scope->root->steps - scope->start;
    result->peak_words = scope->peak_words - scope->word_base;
    result->peak_frames = scope->peak_frames - scope->frame_base;
  }
  active = scope->parent;
}
