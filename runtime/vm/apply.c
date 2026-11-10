#include "apply.h"
#include "value.h"
#include <limits.h>
#include <string.h>

extern void *mdk_alloc(long long);

int mdk_vm_callable(mdk_vm_word value, const mdk_vm_program **owner,
                    uint32_t *target, mdk_vm_word *closure, uint32_t *saved) {
  mdk_vm_word *cell = mdk_vm_cell(value, 1);
  if (!cell) return 0;
  *closure = value;
  *saved = 0;
  if (cell[0] == MDK_PAP_HEADER) {
    if (!mdk_vm_cell(value, MDK_PAP_ARGS_SLOT)) return 0;
    mdk_vm_word count = cell[MDK_PAP_COUNT_SLOT];
    if (count < 0 || (uint64_t)count > UINT32_MAX ||
        !mdk_vm_cell(value, MDK_PAP_ARGS_SLOT + (size_t)count)) return 0;
    *closure = cell[MDK_PAP_CLOSURE_SLOT];
    *saved = (uint32_t)count;
    if (!mdk_vm_closure_target(*closure, owner, target) ||
        *saved >= (*owner)->functions[*target].arguments) return 0;
    return 1;
  }
  return mdk_vm_closure_target(value, owner, target);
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
