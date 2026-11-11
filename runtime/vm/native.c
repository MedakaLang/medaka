#include "native.h"
#include "value.h"
#include "../medaka_runtime.h"
#include <gc.h>
#include <limits.h>
#include <string.h>

mdk_vm_word mdk_vm_native_new(const mdk_vm_program *program, uint32_t arity,
                              mdk_vm_native_fn entry, uint32_t count,
                              const mdk_vm_word *captures) {
  size_t words = (size_t)count + MDK_VM_NATIVE_CAPTURE_START;
  if (!program || program->identity != &mdk_vm_program_identity || !entry ||
      (count && !captures) ||
      words > (size_t)LLONG_MAX / sizeof(mdk_vm_word)) return 0;
  mdk_vm_word *cell = mdk_alloc(words * sizeof(*cell));
  if (!cell) return 0;
  cell[0] = arity;
  cell[MDK_CLOSURE_CODE_SLOT] = 0;
  cell[MDK_CLOSURE_VECTOR_SLOT] = (mdk_vm_word)(uintptr_t)mdk_vm_enter_native;
  cell[MDK_CLOSURE_CAPTURE_START] = (mdk_vm_word)(uintptr_t)program;
  cell[MDK_CLOSURE_CAPTURE_START + 1] = (mdk_vm_word)(uintptr_t)entry;
  cell[MDK_CLOSURE_CAPTURE_START + 2] = count;
  if (count) memcpy(cell + MDK_VM_NATIVE_CAPTURE_START, captures, (size_t)count * sizeof(*cell));
  return (mdk_vm_word)(uintptr_t)cell;
}

int mdk_vm_native_target(mdk_vm_word value, const mdk_vm_program **owner,
                         uint32_t *arity, mdk_vm_native_fn *entry) {
  mdk_vm_word *cell = mdk_vm_heap_cell(value, MDK_VM_NATIVE_CAPTURE_START);
  if (!cell || cell[MDK_CLOSURE_CODE_SLOT] || cell[0] < 0 || (uint64_t)cell[0] > UINT32_MAX ||
      cell[MDK_CLOSURE_VECTOR_SLOT] != (mdk_vm_word)(uintptr_t)mdk_vm_enter_native ||
      !cell[MDK_CLOSURE_CAPTURE_START + 1]) return 0;
  const mdk_vm_program *program = (const void *)mdk_vm_heap_cell(
    cell[MDK_CLOSURE_CAPTURE_START], (sizeof(*program) + sizeof(*cell) - 1) / sizeof(*cell));
  mdk_vm_word count = cell[MDK_CLOSURE_CAPTURE_START + 2];
  if (!program || program->identity != &mdk_vm_program_identity || count < 0 ||
      (uint64_t)count > UINT32_MAX ||
      !mdk_vm_heap_cell(value, MDK_VM_NATIVE_CAPTURE_START + (size_t)count)) return 0;
  *owner = program;
  *arity = (uint32_t)cell[0];
  *entry = (mdk_vm_native_fn)(uintptr_t)cell[MDK_CLOSURE_CAPTURE_START + 1];
  return 1;
}

void mdk_vm_native_value(mdk_vm_native_result *result, mdk_vm_word value) {
  *result = (mdk_vm_native_result){.kind = MDK_VM_NATIVE_VALUE, .value = value};
}

void mdk_vm_native_transfer(mdk_vm_native_result *result, mdk_vm_word closure,
                            uint32_t count, const mdk_vm_word *arguments) {
  *result = (mdk_vm_native_result){0};
  size_t words = count;
  if ((count && !arguments) || words > (size_t)LLONG_MAX / sizeof(*arguments)) return;
  mdk_vm_word *copy = count ? mdk_alloc((size_t)count * sizeof(*copy)) : NULL;
  if (count && !copy) return;
  if (count) memcpy(copy, arguments, (size_t)count * sizeof(*copy));
  *result = (mdk_vm_native_result){MDK_VM_NATIVE_TRANSFER, closure, count, copy};
}

mdk_vm_word mdk_vm_enter_native(mdk_vm_word closure, const mdk_vm_word *arguments) {
  const mdk_vm_program *program;
  uint32_t arity;
  mdk_vm_native_fn entry;
  if (!mdk_vm_native_target(closure, &program, &arity, &entry))
    mdk_panic_source(mdk_runtime_string("invalid native VM bridge closure"), NULL);
  struct mdk_args_scope scope;
  if (program->arguments) mdk_args_scope_enter(&scope, program->arguments);
  mdk_vm_result result = {0};
  mdk_vm_fault fault;
  int ok = mdk_vm_apply(closure, arguments, arity,
                        (mdk_vm_limits){64000000, 4000000, 0}, &result, &fault);
  if (program->arguments) mdk_args_scope_leave(&scope);
  if (!ok) mdk_panic_source(mdk_runtime_string(fault.reason), NULL);
  mdk_vm_word value = result.value;
  mdk_vm_result_destroy(&result);
  GC_reachable_here((void *)(uintptr_t)closure);
  GC_reachable_here((void *)(uintptr_t)value);
  return value;
}
