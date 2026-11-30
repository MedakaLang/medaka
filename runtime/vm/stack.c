#include "stack.h"
#include <gc.h>
#include <stdlib.h>
#include <string.h>

static size_t capacity_for(size_t have, size_t need, size_t limit) {
  size_t next = have ? have : (limit < 64 ? limit : 64);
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

static int reserve_words(mdk_vm_stack *stack, size_t need) {
  if (need > stack->word_limit) return 0;
  if (need <= stack->word_capacity) return 1;
  size_t capacity = capacity_for(stack->word_capacity, need, stack->word_limit);
  mdk_vm_word *words = GC_malloc_uncollectable(capacity * sizeof(*words));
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
  if (!reserve_words(stack, words)) return 0;
  if (words < stack->word_count)
    memset(stack->words + words, 0,
           (stack->word_count - words) * sizeof(*stack->words));
  else if (words > stack->word_count)
    memset(stack->words + stack->word_count, 0,
           (words - stack->word_count) * sizeof(*stack->words));
  stack->word_count = words;
  if (words > stack->peak_words) stack->peak_words = words;
  return 1;
}

int mdk_vm_stack_push(mdk_vm_stack *stack, mdk_vm_word word) {
  size_t at = stack->word_count;
  if (at == stack->word_limit || !reserve_words(stack, at + 1)) return 0;
  stack->words[at] = word;
  stack->word_count = at + 1;
  if (stack->word_count > stack->peak_words) stack->peak_words = stack->word_count;
  return 1;
}

int mdk_vm_stack_frame(mdk_vm_stack *stack, mdk_vm_frame frame) {
  if (stack->frame_count == stack->frame_limit) return 0;
  if (stack->frame_count == stack->frame_capacity) {
    size_t capacity = capacity_for(stack->frame_capacity,
                                  stack->frame_count + 1, stack->frame_limit);
    mdk_vm_frame *frames = realloc(stack->frames, capacity * sizeof(*frames));
    if (!frames) return 0;
    stack->frames = frames;
    stack->frame_capacity = capacity;
  }
  stack->frames[stack->frame_count++] = frame;
  if (stack->frame_count > stack->peak_frames)
    stack->peak_frames = stack->frame_count;
  return 1;
}

void mdk_vm_stack_destroy(mdk_vm_stack *stack) {
  if (stack->words) {
    GC_free(stack->words);
  }
  free(stack->frames);
  memset(stack, 0, sizeof(*stack));
}
