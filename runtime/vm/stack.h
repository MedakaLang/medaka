#ifndef MEDAKA_VM_STACK_H
#define MEDAKA_VM_STACK_H

#include <stddef.h>
#include <string.h>
#include <stdint.h>

#define MDK_VM_APPLY_FRAME UINT32_MAX
#define MDK_VM_ARRAY_FRAME (UINT32_MAX - 1)
#define MDK_VM_FILE_FRAME (UINT32_MAX - 2)
#define MDK_VM_NATIVE_FRAME (UINT32_MAX - 3)
#define MDK_VM_RESUME_FRAME (UINT32_MAX - 4)
#define MDK_VM_CALL_SITE_FRAME (UINT32_MAX - 5)

typedef long long mdk_vm_word;

typedef struct {
  uint32_t function;
  size_t pc;
  size_t base;
  size_t operands;
} mdk_vm_frame;

typedef struct {
  mdk_vm_word *words;
  size_t word_count;
  size_t word_capacity;
  size_t word_limit;
  mdk_vm_frame *frames;
  size_t frame_count;
  size_t frame_capacity;
  size_t frame_limit;
  size_t peak_words;
  size_t peak_frames;
  int limit_hit;
  /* The block is a lender's, from its first free entry on. */
  int words_lent, frames_lent;
} mdk_vm_stack;

static inline int mdk_vm_stack_init(mdk_vm_stack *stack, size_t words, size_t frames) {
  *stack = (mdk_vm_stack){.word_limit = words, .frame_limit = frames};
  return words && words <= SIZE_MAX / sizeof(mdk_vm_word) &&
         frames && frames <= SIZE_MAX / sizeof(mdk_vm_frame);
}

/* An empty stack starts in the free entries of `lender`, which neither runs
   nor moves its blocks until `stack` is destroyed. Past them, or when there
   are none, `stack` takes blocks of its own. */
static inline void mdk_vm_stack_borrow(mdk_vm_stack *stack, const mdk_vm_stack *lender) {
  size_t words = lender->word_capacity - lender->word_count;
  size_t frames = lender->frame_capacity - lender->frame_count;
  if (words) {
    stack->words = lender->words + lender->word_count;
    stack->word_capacity = words < stack->word_limit ? words : stack->word_limit;
    stack->words_lent = 1;
  }
  if (frames) {
    stack->frames = lender->frames + lender->frame_count;
    stack->frame_capacity = frames < stack->frame_limit ? frames : stack->frame_limit;
    stack->frames_lent = 1;
  }
}

void mdk_vm_stack_release(mdk_vm_stack *);
static inline void mdk_vm_stack_destroy(mdk_vm_stack *stack) {
  /* The words past the count are zero already. */
  if (stack->words_lent)
    for (size_t i = 0; i < stack->word_count; ++i) stack->words[i] = 0;
  if (!stack->words_lent || !stack->frames_lent) mdk_vm_stack_release(stack);
  *stack = (mdk_vm_stack){0};
}

static inline void mdk_vm_stack_peak(mdk_vm_stack *stack, size_t words, size_t frames) {
  if (words > stack->peak_words) stack->peak_words = words;
  if (frames > stack->peak_frames) stack->peak_frames = frames;
}

int mdk_vm_stack_resize(mdk_vm_stack *, size_t words);
int mdk_vm_stack_reserve(mdk_vm_stack *, size_t words);
/* A frame leaving the stack releases the scanned roots in its vacated words. */
static inline void mdk_vm_stack_shrink(mdk_vm_stack *stack, size_t words) {
  memset(stack->words + words, 0, (stack->word_count - words) * sizeof(*stack->words));
  stack->word_count = words;
}

static inline void mdk_vm_stack_grow_reserved(mdk_vm_stack *stack, size_t words) {
  stack->word_count = words;
  if (words > stack->peak_words) stack->peak_words = words;
}

/* Growth exposes already-cleared slots, including those in a new GC block. */
static inline int mdk_vm_stack_grow(mdk_vm_stack *stack, size_t words) {
  if (words > stack->word_capacity && !mdk_vm_stack_reserve(stack, words)) return 0;
  mdk_vm_stack_grow_reserved(stack, words);
  return 1;
}

static inline int mdk_vm_stack_push(mdk_vm_stack *stack, mdk_vm_word word) {
  size_t at = stack->word_count;
  if (at == stack->word_capacity && !mdk_vm_stack_reserve(stack, at + 1)) return 0;
  stack->words[at] = word;
  mdk_vm_stack_grow_reserved(stack, at + 1);
  return 1;
}
/* A wide load of words that were stored one at a time just before waits for
   those stores to leave the store buffer, which costs several times the copy
   itself. The words a call moves are such words, so a few of them move one
   by one. The barrier keeps the compiler from merging the loads again. */
#define MDK_VM_NARROW_LOADS() __asm__ volatile("" ::: "memory")
enum { MDK_VM_FEW_WORDS = 8 };

/* `to` may overlap `from` from below. */
static inline void mdk_vm_move_down(mdk_vm_word *to, const mdk_vm_word *from, size_t count) {
  if (count > MDK_VM_FEW_WORDS) {
    memmove(to, from, count * sizeof(*to));
    return;
  }
  for (size_t i = 0; i < count; ++i) {
    to[i] = from[i];
    MDK_VM_NARROW_LOADS();
  }
}

/* `to` may overlap `from` from above. */
static inline void mdk_vm_move_up(mdk_vm_word *to, const mdk_vm_word *from, size_t count) {
  if (count > MDK_VM_FEW_WORDS) {
    memmove(to, from, count * sizeof(*to));
    return;
  }
  for (size_t i = count; i-- > 0;) {
    to[i] = from[i];
    MDK_VM_NARROW_LOADS();
  }
}

static inline void mdk_vm_stack_frame_reserved(mdk_vm_stack *stack, mdk_vm_frame frame) {
  stack->frames[stack->frame_count++] = frame;
  if (stack->frame_count > stack->peak_frames)
    stack->peak_frames = stack->frame_count;
}

/* Room for one more frame: 0 at the frame limit and when no block is had. */
int mdk_vm_stack_frame_room(mdk_vm_stack *);

/* Always inline, so that a frame a caller builds from separate values is
   stored from them. Passed in memory it is copied with wide loads, and each of
   those waits for the narrow stores that built it, like the words above. */
static inline __attribute__((always_inline)) int mdk_vm_stack_frame(mdk_vm_stack *stack, mdk_vm_frame frame) {
  if (stack->frame_count == stack->frame_capacity && !mdk_vm_stack_frame_room(stack)) return 0;
  mdk_vm_stack_frame_reserved(stack, frame);
  return 1;
}

#endif
