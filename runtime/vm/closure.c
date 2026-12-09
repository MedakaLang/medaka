#include "closure.h"
#include "value.h"
#include <gc.h>
#include <limits.h>
#include <string.h>

extern void *mdk_alloc(long long);

mdk_vm_word mdk_vm_closure_new(const mdk_vm_program *program, uint32_t target,
                              const mdk_vm_word *captures) {
  const mdk_vm_function *function = program->functions + target;
  size_t count = function->captures;
  if (count > (size_t)LLONG_MAX / sizeof(mdk_vm_word) - MDK_VM_CAPTURE_START) return 0;
  mdk_vm_word *cell = mdk_alloc((long long)((count + MDK_VM_CAPTURE_START) * sizeof(*cell)));
  if (!cell) return 0;
  cell[0] = function->arguments;
  /* ABI4 native consumers route a zero individual-word entry to the vector. */
  cell[MDK_CLOSURE_CODE_SLOT] = 0;
  cell[MDK_CLOSURE_VECTOR_SLOT] = (mdk_vm_word)(uintptr_t)mdk_vm_enter_closure;
  cell[MDK_CLOSURE_CAPTURE_START] = (mdk_vm_word)(uintptr_t)program;
  cell[MDK_CLOSURE_CAPTURE_START + 1] = target;
  if (count) memcpy(cell + MDK_VM_CAPTURE_START, captures, count * sizeof(*cell));
  return (mdk_vm_word)(uintptr_t)cell;
}

int mdk_vm_closure_target(mdk_vm_word value, const mdk_vm_program *current,
                          const mdk_vm_program **owner, uint32_t *target) {
  mdk_vm_word *cell = mdk_vm_heap_cell(value, MDK_VM_CAPTURE_START);
  if (!cell || cell[MDK_CLOSURE_CODE_SLOT] != 0 ||
      cell[MDK_CLOSURE_VECTOR_SLOT] != (mdk_vm_word)(uintptr_t)mdk_vm_enter_closure) return 0;
  mdk_vm_word stored_owner = cell[MDK_CLOSURE_CAPTURE_START];
  const mdk_vm_program *program = current;
  if (!current || stored_owner != (mdk_vm_word)(uintptr_t)current)
    program = (const mdk_vm_program *)mdk_vm_heap_cell(
      stored_owner, (sizeof(*program) + sizeof(*cell) - 1) / sizeof(*cell));
  mdk_vm_word index = cell[MDK_CLOSURE_CAPTURE_START + 1];
  if (!program || program->identity != &mdk_vm_program_identity || index < 0 ||
      (uint64_t)index >= program->function_count) return 0;
  const mdk_vm_function *function = program->functions + index;
  if (cell[0] != function->arguments ||
      (function->captures && function->captures > GC_size(cell) / sizeof(*cell) - MDK_VM_CAPTURE_START)) return 0;
  *owner = program;
  *target = (uint32_t)index;
  return 1;
}
