#ifndef MEDAKA_VM_LEAF_H
#define MEDAKA_VM_LEAF_H

#include "object.h"

/* A leaf run of a function reads and builds values and returns one: it calls
   nothing but total runtime externs, writes nothing that outlives it, and runs
   each instruction at most once. A callback that can go this way runs on the C
   stack of the library function that calls it, without an execution of its own.

   Whatever a leaf run cannot finish it gives up: a call, a loop, a trap, a
   limit, a value of an unexpected shape. It has had no effect, so the callback
   then starts over as an ordinary execution, which makes the call, reports the
   fault, or stops at the limit, where it always did. A function that keeps
   giving up is not tried again. */

/* Whether a leaf run gets past the instruction at `code`, as it was before the
   loader marked sequences. */
int mdk_vm_leaf_instruction(const mdk_vm_program *, const unsigned char *code);
/* The locals, the closure and the deepest operands of a leaf fit here. */
enum { MDK_VM_LEAF_WORDS = 32 };
/* Runs a function whose `leaf_words` is set with all its arguments under the thread's
   running execution, and charges that what an execution of its own would have
   been charged. 0 when it gave up. */
int mdk_vm_leaf_run(const mdk_vm_program *, mdk_vm_function *, mdk_vm_word closure,
                    const mdk_vm_word *arguments, mdk_vm_word *result);

#endif
