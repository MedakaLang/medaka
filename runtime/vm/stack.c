#include "stack.h"
#include <gc.h>
#include <stdlib.h>
#include <string.h>

/* A library function that takes a callback enters the interpreter once for
   each call of it, and every entry needs a block of words the collector scans
   and a block of frames. Allocating and releasing the word block takes the
   collector's lock twice, which costs more than a short callback runs. So a
   block of the first capacity, all a short execution uses, goes back to a few
   spares of its thread and not to its allocator. A spare word block is still
   scanned, so it is kept zero throughout. */
enum { FIRST_CAPACITY = 64, SPARES = 4 };
static _Thread_local mdk_vm_word *spare_words[SPARES];
static _Thread_local unsigned spare_word_count;
static _Thread_local mdk_vm_frame *spare_frames[SPARES];
static _Thread_local unsigned spare_frame_count;

static size_t capacity_for(size_t have, size_t need, size_t limit) {
  size_t next = have ? have : (limit < FIRST_CAPACITY ? limit : FIRST_CAPACITY);
  while (next < need) next = next > limit / 2 ? limit : next * 2;
  return next;
}

int mdk_vm_stack_init(mdk_vm_stack *stack, size_t words, size_t frames) {
  memset(stack, 0, sizeof(*stack));
  if (!words || words > SIZE_MAX / sizeof(mdk_vm_word) ||
      !frames || frames > SIZE_MAX / sizeof(mdk_vm_frame)) return 0;
  stack->word_limit = words;
  stack->frame_limit = frames;
  return 1;
}

int mdk_vm_stack_reserve(mdk_vm_stack *stack, size_t need) {
  if (need <= stack->word_capacity) return 1;
  if (need > stack->word_limit) {
    stack->limit_hit = 1;
    return 0;
  }
  size_t capacity = capacity_for(stack->word_capacity, need, stack->word_limit);
  mdk_vm_word *words = !stack->words && capacity == FIRST_CAPACITY && spare_word_count
    ? spare_words[--spare_word_count]
    : GC_malloc_uncollectable(capacity * sizeof(*words));
  if (!words) return 0;
  /* Uncollectable blocks are cleared and scanned even without an ordinary
     root. Both buffers stay live during the copy; frames retain only indices.
     Explicit root ranges can merge, so remove_roots cannot safely free one. */
  if (stack->words) {
    memcpy(words, stack->words, stack->word_count * sizeof(*words));
    GC_free(stack->words);
  }
  stack->words = words;
  stack->word_capacity = capacity;
  return 1;
}

int mdk_vm_stack_resize(mdk_vm_stack *stack, size_t words) {
  if (words >= stack->word_count) return mdk_vm_stack_grow(stack, words);
  mdk_vm_stack_shrink(stack, words);
  return 1;
}

int mdk_vm_stack_frame_room(mdk_vm_stack *stack) {
  if (stack->frame_count < stack->frame_capacity) return 1;
  if (stack->frame_count == stack->frame_limit) {
    stack->limit_hit = 1;
    return 0;
  }
  size_t capacity = capacity_for(stack->frame_capacity,
                                stack->frame_count + 1, stack->frame_limit);
  mdk_vm_frame *frames = !stack->frames && capacity == FIRST_CAPACITY && spare_frame_count
    ? spare_frames[--spare_frame_count]
    : realloc(stack->frames, capacity * sizeof(*frames));
  if (!frames) return 0;
  stack->frames = frames;
  stack->frame_capacity = capacity;
  return 1;
}

void mdk_vm_stack_destroy(mdk_vm_stack *stack) {
  if (stack->words && stack->word_capacity == FIRST_CAPACITY && spare_word_count < SPARES) {
    /* The block came in zero and no word past the peak was written. */
    size_t used = stack->peak_words < FIRST_CAPACITY ? stack->peak_words : FIRST_CAPACITY;
    memset(stack->words, 0, used * sizeof(*stack->words));
    spare_words[spare_word_count++] = stack->words;
  } else if (stack->words) {
    GC_free(stack->words);
  }
  if (stack->frames && stack->frame_capacity == FIRST_CAPACITY && spare_frame_count < SPARES)
    spare_frames[spare_frame_count++] = stack->frames;
  else
    free(stack->frames);
  memset(stack, 0, sizeof(*stack));
}
