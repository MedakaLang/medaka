#include "apply.h"
#include "value.h"
#include <gc.h>
#include <limits.h>
#include <string.h>

extern void *mdk_alloc(long long);

_Static_assert(MDK_PAP_ARGS_SLOT == MDK_CLOSURE_CAPTURE_START, "callable header size");

/* Ordinary native closures proven since the last collection, for the reason
   `closure.c` gives of its own rows: a program calls the same library functions
   again and again. The addresses are hidden, so a row keeps no closure alive. */
enum { PROVEN = 32 };
static _Thread_local struct { GC_hidden_pointer closure; GC_word collection; } proven[PROVEN];

static int proven_native(mdk_vm_word value, const mdk_vm_word *cell, mdk_vm_callable_info *info) {
  unsigned row = (unsigned)(((uintptr_t)value >> 4) ^ ((uintptr_t)value >> 9)) & (PROVEN - 1);
  GC_hidden_pointer hidden = GC_HIDE_POINTER((void *)(uintptr_t)value);
  GC_word collection = GC_get_gc_no();
  if (proven[row].closure == hidden && proven[row].collection == collection)
    info->arity = (uint32_t)((const mdk_vm_word *)(uintptr_t)value)[0];
  else if (cell && mdk_vm_native_cell_arity(cell, &info->arity)) {
    proven[row].closure = hidden;
    proven[row].collection = collection;
  } else return 0;
  info->target = MDK_VM_NATIVE_FRAME;
  info->native = mdk_vm_native_closure_call;
  return 1;
}

int mdk_vm_callable(mdk_vm_word value, const mdk_vm_program *current, mdk_vm_callable_info *info) {
  memset(info, 0, sizeof(*info));
  info->closure = value;
  if (value & 1) return 0;
  if (proven_native(value, NULL, info)) return 1;
  const mdk_vm_word *cell = mdk_vm_cell(value, MDK_CLOSURE_CAPTURE_START);
  if (!cell) return 0;
  const int partial = cell[0] == MDK_PAP_HEADER;
  if (partial) {
    mdk_vm_word count = cell[MDK_PAP_COUNT_SLOT];
    if (count < 0 || (uint64_t)count > UINT32_MAX ||
        !mdk_vm_cell(value, MDK_PAP_ARGS_SLOT + (size_t)count)) return 0;
    info->closure = cell[MDK_PAP_CLOSURE_SLOT];
    info->saved = (uint32_t)count;
    cell = mdk_vm_cell(info->closure, MDK_CLOSURE_CAPTURE_START);
    if (!cell) return 0;
  }
  mdk_vm_word vector = cell[MDK_CLOSURE_VECTOR_SLOT];
  if (vector == (mdk_vm_word)(uintptr_t)mdk_vm_enter_closure) {
    if (!mdk_vm_closure_target(info->closure, current, &info->owner, &info->target)) return 0;
    info->arity = info->owner->functions[info->target].arguments;
  } else if (vector == (mdk_vm_word)(uintptr_t)mdk_vm_enter_native) {
    if (!mdk_vm_native_target(info->closure, &info->owner, &info->arity, &info->native)) return 0;
    info->target = MDK_VM_NATIVE_FRAME;
  } else if (!proven_native(info->closure, cell, info)) return 0;
  return !partial || info->saved < info->arity;
}

mdk_vm_word mdk_vm_pap(mdk_vm_word closure, uint32_t count, const mdk_vm_word *arguments) {
  size_t words = MDK_PAP_ARGS_SLOT + (size_t)count;
  if (words > (size_t)LLONG_MAX / sizeof(mdk_vm_word)) return 0;
  mdk_vm_word *cell = mdk_alloc((long long)(words * sizeof(*cell)));
  if (!cell) return 0;
  cell[0] = MDK_PAP_HEADER;
  cell[MDK_PAP_CLOSURE_SLOT] = closure;
  cell[MDK_PAP_COUNT_SLOT] = count;
  if (count) memcpy(cell + MDK_PAP_ARGS_SLOT, arguments, (size_t)count * sizeof(*cell));
  return (mdk_vm_word)(uintptr_t)cell;
}
