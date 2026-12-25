#include "native.h"
#include "value.h"
#include "apply.h"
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

/* An ordinary native closure is an ABI4 cell `[arity | code | vector | captures...]`
   built by compiled code: a registered static cell for a captureless closure, a GC
   allocation otherwise. Nothing in the cell names its producer, so the VM trusts the
   typed Core program that a word it calls is a function value, and checks only what
   that claim needs before control leaves the VM: the word is a live GC allocation
   base or a registered static cell of at least three words; the header is an arity
   in [0, UINT32_MAX], which excludes the PAP sentinel and every constructor, tuple
   and reference tag; and the vector is a code address, meaning above the unmapped
   zero page, outside the GC heap and the static-cell registry, and not one of the
   VM's own entries (a VM or bridge cell that failed its own validation is malformed,
   not native). A mistyped word whose header and third slot also pass these checks,
   such as a short Int array holding a large non-heap element, is outside what the
   checks can see; typing is what excludes it. The cell carries no owning program,
   so any program may call it. */
int mdk_vm_native_closure(mdk_vm_word value, uint32_t *arity) {
  const mdk_vm_word *cell = mdk_vm_cell(value, MDK_CLOSURE_CAPTURE_START);
  return cell && mdk_vm_native_cell_arity(cell, arity);
}

int mdk_vm_native_cell_arity(const mdk_vm_word *cell, uint32_t *arity) {
  if (cell[0] < 0 || (uint64_t)cell[0] > UINT32_MAX) return 0;
  mdk_vm_word vector = cell[MDK_CLOSURE_VECTOR_SLOT];
  void *code = (void *)(uintptr_t)vector;
  if ((uint64_t)vector < 4096 || GC_base(code) || mdk_static_cell_bytes(code) > 0 ||
      vector == (mdk_vm_word)(uintptr_t)mdk_vm_enter_native ||
      vector == (mdk_vm_word)(uintptr_t)mdk_vm_enter_closure) return 0;
  *arity = (uint32_t)cell[0];
  return 1;
}

/* The raw entry for an ordinary native closure: the vector borrows the frame's
   argument words for this call and returns a language value, never a transfer. */
void mdk_vm_native_closure_call(mdk_vm_word closure, const mdk_vm_word *arguments,
                                mdk_vm_native_result *result) {
  mdk_vm_word *cell = (mdk_vm_word *)(uintptr_t)closure;
  mdk_vm_word (*vector)(mdk_vm_word, const mdk_vm_word *) =
    (mdk_vm_word (*)(mdk_vm_word, const mdk_vm_word *))(uintptr_t)cell[MDK_CLOSURE_VECTOR_SLOT];
  mdk_vm_word value = vector(closure, arguments);
  GC_reachable_here(cell);
  mdk_vm_native_value(result, value);
}

void mdk_vm_native_value(mdk_vm_native_result *result, mdk_vm_word value) {
  *result = (mdk_vm_native_result){.kind = MDK_VM_NATIVE_VALUE, .value = value};
}

void mdk_vm_native_transfer(mdk_vm_native_result *result, mdk_vm_word closure,
                            uint32_t count, const mdk_vm_word *arguments) {
  mdk_vm_native_transfer_at(result, closure, count, arguments, 0);
}

void mdk_vm_native_transfer_at(mdk_vm_native_result *result, mdk_vm_word closure,
                               uint32_t count, const mdk_vm_word *arguments, uint64_t site) {
  *result = (mdk_vm_native_result){0};
  uint64_t words = (uint64_t)count + (site != 0);
  if ((count && !arguments) || words > SIZE_MAX / sizeof(*arguments) ||
      words > LLONG_MAX / sizeof(*arguments)) return;
  mdk_vm_word *copy = words ? mdk_alloc(words * sizeof(*copy)) : NULL;
  if (words && !copy) return;
  if (count) memcpy(copy, arguments, (size_t)count * sizeof(*copy));
  if (site) memcpy(copy + count, &site, sizeof(site));
  *result = (mdk_vm_native_result){
    site ? MDK_VM_NATIVE_TRANSFER_AT : MDK_VM_NATIVE_TRANSFER, closure, count, copy
  };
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
  int ok = mdk_vm_apply_resolved(program, MDK_VM_NATIVE_FRAME, closure, arguments, arity,
                                 (mdk_vm_limits){MDK_VM_LANGUAGE_WORDS, MDK_VM_LANGUAGE_FRAMES, 0}, &result, &fault);
  if (program->arguments) mdk_args_scope_leave(&scope);
  if (!ok) mdk_panic_source(mdk_runtime_string(fault.reason), NULL);
  mdk_vm_word value = result.value;
  mdk_vm_result_destroy(&result);
  GC_reachable_here((void *)(uintptr_t)closure);
  GC_reachable_here((void *)(uintptr_t)value);
  return value;
}
