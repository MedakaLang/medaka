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
  mdk_vm_move_down(cell + MDK_VM_CAPTURE_START, captures, count);
  return (mdk_vm_word)(uintptr_t)cell;
}

mdk_vm_word mdk_vm_closure_of(const mdk_vm_program *program, mdk_vm_reference *ref,
                              const mdk_vm_word *captures) {
  mdk_vm_word known = __atomic_load_n(&ref->native, __ATOMIC_ACQUIRE);
  if (known) return known;
  mdk_vm_word closure = mdk_vm_closure_new(program, ref->function, captures);
  if (!program->functions[ref->function].captures)
    __atomic_store_n(&ref->native, closure, __ATOMIC_RELEASE);
  return closure;
}

/* Closures proven since the last collection. A closure is not written once it
   is built, and its block is neither freed nor reused before a collection, as
   `value.c` says of the sizes it keeps; a library loop calls the same one for
   every element. The addresses are hidden, so a row keeps no closure alive. */
enum { PROVEN = 16 };
static _Thread_local struct { GC_hidden_pointer closure; GC_word collection; } proven[PROVEN];

int mdk_vm_closure_target(mdk_vm_word value, const mdk_vm_program *current,
                          const mdk_vm_program **owner, uint32_t *target) {
  GC_hidden_pointer hidden = GC_HIDE_POINTER((void *)(uintptr_t)value);
  GC_word collection = GC_get_gc_no();
  unsigned row = (unsigned)(((uintptr_t)value >> 4) ^ ((uintptr_t)value >> 8)) & (PROVEN - 1);
  if (proven[row].closure == hidden && proven[row].collection == collection) {
    const mdk_vm_word *known = (const mdk_vm_word *)(uintptr_t)value;
    *owner = (const mdk_vm_program *)(uintptr_t)known[MDK_CLOSURE_CAPTURE_START];
    *target = (uint32_t)known[MDK_CLOSURE_CAPTURE_START + 1];
    return 1;
  }
  size_t words;
  mdk_vm_word *cell = mdk_vm_heap_cell_words(value, MDK_VM_CAPTURE_START, &words);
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
      (function->captures && function->captures > words - MDK_VM_CAPTURE_START)) return 0;
  *owner = program;
  *target = (uint32_t)index;
  proven[row].closure = hidden;
  proven[row].collection = collection;
  return 1;
}
