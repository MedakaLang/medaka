#ifndef MEDAKA_VM_BUDGET_H
#define MEDAKA_VM_BUDGET_H

#include "object.h"

typedef struct {
  size_t depth;
  uint32_t caller;
  const mdk_vm_program *owner;
  struct mdk_source_location source;
} mdk_vm_call_site;

/* A caller suspended across an input boundary. Same-program calls use only
   the ordinary frame stack. Tail transfers at the same depth reuse the
   boundary, even when they alternate between inputs indefinitely. */
typedef struct program_return {
  struct program_return *outer;
  const mdk_vm_program *caller;
  uint32_t function;
} program_return;

enum { MDK_VM_FIRST_SITES = 16 };

typedef struct mdk_vm_budget {
  struct mdk_call_scope source_scope;
  struct mdk_vm_budget *parent, *root;
  mdk_vm_stack *stack;
  const mdk_vm_program *program, *current_program;
  program_return *boundary;
  /* A repeated tail transfer at the same depth already owns its saved site. */
  const unsigned char *last_tail;
  size_t tail_depth;
  /* `limit` is the step count this execution may not pass. `deadline` is where
     the next tick stops to ask (`mdk_vm_budget_extend`): the limit itself, or
     sooner while an interrupt may be requested. */
  uint64_t steps, start, deadline, limit;
  /* The free end of the parent's block, or a block of its own. */
  mdk_vm_call_site *sites;
  size_t site_count, site_capacity;
  int sites_owned;
} mdk_vm_budget;

/* The program whose code runs on this thread, or NULL. */
const mdk_vm_program *mdk_vm_budget_program(void);
/* A nested execution gets what its suspended parent's limits leave, and its
   empty stack borrows from its parent's. When it leaves, its peaks have
   become its parent's, whose stack was under it. */
int mdk_vm_budget_enter(mdk_vm_budget *, mdk_vm_stack *, const mdk_vm_program *, uint64_t);
int mdk_vm_budget_initializing(const mdk_vm_program *);
int mdk_vm_transfer_owns(const mdk_vm_word *, uint64_t);
/* Moves a deadline that fell short of the limit. 0 at the limit. Does not
   return when an interrupt was requested (`mdk_vm_interrupted`). */
int mdk_vm_budget_extend(mdk_vm_budget *);
static inline int mdk_vm_budget_tick(mdk_vm_budget *scope) {
  if (scope->root->steps >= scope->deadline && !mdk_vm_budget_extend(scope)) return 0;
  ++scope->root->steps;
  return 1;
}
int mdk_vm_budget_locate(mdk_vm_budget *, size_t, const struct mdk_source_location *, uint32_t);
int mdk_vm_budget_locate_package(mdk_vm_budget *, size_t, uint64_t);
int mdk_vm_budget_resume(mdk_vm_budget *, mdk_vm_frame *);
void mdk_vm_budget_leave(mdk_vm_budget *, mdk_vm_result *);
/* The innermost execution of the thread, and the abandonment of every
   execution entered since that checkpoint: their stacks are released. Their
   records are on the C stack, so it runs before a jump past them
   (`mdk_recover_scope.unwind`). `mdk_recover_leave` restores the call scope. */
mdk_vm_budget *mdk_vm_budget_checkpoint(void);
void mdk_vm_budget_abandon(void *checkpoint);
/* Between the two, SIGINT stops the thread's running execution at its next
   deadline with the abort `interrupted`, for a caller inside a recover scope.
   The pairs nest; the outermost restores the signal's earlier disposition. A
   signal that finds nothing running is dropped by the disarm. */
void mdk_vm_interrupt_arm(void);
void mdk_vm_interrupt_disarm(void);

#endif
