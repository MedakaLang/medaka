#include "closure.h"
#include "value.h"
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern void *mdk_alloc(long long);

static mdk_vm_word unavailable_vector(mdk_vm_word closure, const mdk_vm_word *args) {
  (void)closure; (void)args;
  fputs("VM closure native bridge is not linked\n", stderr);
  abort();
}

mdk_vm_word mdk_vm_closure_new(const mdk_vm_program *program, uint32_t target,
                              const mdk_vm_word *captures) {
  const mdk_vm_function *function = program->functions + target;
  size_t count = function->captures;
  if (count > (size_t)LLONG_MAX / sizeof(mdk_vm_word) - MDK_VM_CAPTURE_START) return 0;
  mdk_vm_word *cell = mdk_alloc((long long)((count + MDK_VM_CAPTURE_START) * sizeof(*cell)));
  if (!cell) return 0;
  cell[0] = function->arguments;
  /* No native tailcc entry exists yet. The fixed-signature vector slot marks
     VM closures, but they must not enter a native exact-call fast path. */
  cell[MDK_CLOSURE_CODE_SLOT] = 0;
  cell[MDK_CLOSURE_VECTOR_SLOT] = (mdk_vm_word)(uintptr_t)unavailable_vector;
  cell[MDK_CLOSURE_CAPTURE_START] = (mdk_vm_word)(uintptr_t)program;
  cell[MDK_CLOSURE_CAPTURE_START + 1] = target;
  if (count) memcpy(cell + MDK_VM_CAPTURE_START, captures, count * sizeof(*cell));
  return (mdk_vm_word)(uintptr_t)cell;
}

int mdk_vm_closure_target(mdk_vm_word value, const mdk_vm_program **owner, uint32_t *target) {
  mdk_vm_word *cell = mdk_vm_cell(value, MDK_VM_CAPTURE_START);
  if (!cell || cell[MDK_CLOSURE_CODE_SLOT] != 0 ||
      cell[MDK_CLOSURE_VECTOR_SLOT] != (mdk_vm_word)(uintptr_t)unavailable_vector) return 0;
  const mdk_vm_program *program = (const mdk_vm_program *)mdk_vm_cell(
    cell[MDK_CLOSURE_CAPTURE_START], (sizeof(*program) + sizeof(*cell) - 1) / sizeof(*cell));
  mdk_vm_word index = cell[MDK_CLOSURE_CAPTURE_START + 1];
  if (!program || program->identity != &mdk_vm_program_identity || index < 0 ||
      (uint64_t)index >= program->function_count) return 0;
  const mdk_vm_function *function = program->functions + index;
  if (cell[0] != function->arguments ||
      !mdk_vm_cell(value, MDK_VM_CAPTURE_START + (size_t)function->captures)) return 0;
  *owner = program;
  *target = (uint32_t)index;
  return 1;
}
