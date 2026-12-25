#ifndef MEDAKA_VM_LEAF_H
#define MEDAKA_VM_LEAF_H

#include "object.h"

/* A leaf function reads and builds values and returns one: it calls nothing,
   writes nothing that outlives it, and runs each instruction at most once. A
   callback of this kind runs on the C stack of the library function that
   calls it, without an execution of its own.

   Whatever a leaf run cannot finish it gives up: a trap, a limit, a value of
   an unexpected shape. It has had no effect, so the callback then starts over
   as an ordinary execution, which reports the fault, or stops at the limit,
   where it always did. */

/* Whether the instruction at `code`, before the loader marks sequences, may be
   part of a leaf. */
int mdk_vm_leaf_instruction(const mdk_vm_program *, const unsigned char *code);
/* The locals, the closure and the deepest operands of a leaf fit here. */
enum { MDK_VM_LEAF_WORDS = 16 };
/* Runs a leaf (`leaf_words` is set) with all its arguments under the thread's
   running execution, and charges that what an execution of its own would have
   been charged. 0 when it gave up. */
int mdk_vm_leaf_run(const mdk_vm_program *, const mdk_vm_function *, mdk_vm_word closure,
                    const mdk_vm_word *arguments, mdk_vm_word *result);

#endif
