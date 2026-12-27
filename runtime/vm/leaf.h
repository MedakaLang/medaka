#ifndef MEDAKA_VM_LEAF_H
#define MEDAKA_VM_LEAF_H

#include "object.h"

/* A leaf run of a function reads and builds values and returns one: it calls
   nothing but total runtime externs, writes nothing that outlives it, and runs
   each instruction at most once. A callback that can go this way runs on the C
   stack of the library function that calls it, without an execution of its own.

   A leaf run stops before the first instruction it cannot do: a call, a loop, a
   trap, a value of an unexpected shape. An ordinary execution then goes on from
   that instruction, with the locals and operands the run left, and makes the
   call or reports the fault where it always did. Nothing is done twice: a run
   may have built a long string before it stopped. A function whose runs keep
   stopping is not tried again. */

/* Whether a leaf run gets past the instruction at `code`, as it was before the
   loader marked sequences. */
int mdk_vm_leaf_instruction(const mdk_vm_program *, const unsigned char *code);
/* The locals, the closure and the deepest operands of a leaf fit here. */
enum { MDK_VM_LEAF_WORDS = 32 };
typedef struct {
  size_t pc, count;
  mdk_vm_word words[MDK_VM_LEAF_WORDS];
} mdk_vm_leaf_stop;
typedef enum { MDK_VM_LEAF_REFUSED, MDK_VM_LEAF_FINISHED, MDK_VM_LEAF_STOPPED } mdk_vm_leaf_outcome;
/* Runs a function whose `leaf_words` is set with all its arguments under the thread's
   running execution, and charges that what an execution of its own would have
   been charged up to there. After a stop the caller starts an execution of the
   function at once, whose stack `mdk_vm_leaf_resume` fills. A refused run has
   charged nothing, and the callback starts from its arguments. */
mdk_vm_leaf_outcome mdk_vm_leaf_run(const mdk_vm_program *, mdk_vm_function *, mdk_vm_word closure,
                    const mdk_vm_word *arguments, mdk_vm_word *result);

/* Puts what the thread's stopped run left on an empty stack, as the frame of
   `entry`, which has `slots` locals. 0 when the stack has no room. */
int mdk_vm_leaf_resume(mdk_vm_stack *, uint32_t entry, uint32_t slots);

#endif
