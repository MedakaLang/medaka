#ifndef GC_THREADS
#define GC_THREADS
#endif
#include <gc.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include "fail.h"
#include "vm/stack.h"

/* Keep the referent off the invoking thread's conservative C stack. */
typedef struct {
  mdk_vm_stack *stack;
  void **weak;
  int ok;
} weak_test;

static void *install_root(void *arg) {
  weak_test *test = arg;
  struct GC_stack_base base;
  int registered = GC_get_stack_base(&base) == GC_SUCCESS
      ? GC_register_my_thread(&base) : GC_UNIMPLEMENTED;
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) return NULL;
  void *object = GC_malloc(32);
  if (object) {
    *test->weak = object;
    if (GC_general_register_disappearing_link(test->weak, object) == GC_SUCCESS)
      test->ok = mdk_vm_stack_push(test->stack, (mdk_vm_word)(uintptr_t)object);
  }
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}

static void *check_weak(void *arg) {
  weak_test *test = arg;
  test->ok = *test->weak != NULL;
  return NULL;
}

static int weak_alive(weak_test *test) {
  pthread_t thread;
  if (pthread_create(&thread, NULL, check_weak, test) != 0) return -1;
  if (pthread_join(thread, NULL) != 0) return -1;
  return test->ok;
}

static int root_test(void) {
  mdk_vm_stack stack;
  weak_test test = {&stack, NULL, 0};
  pthread_t thread;
  if (!mdk_vm_stack_init(&stack, 256, 8)) return 0;
  test.weak = GC_malloc_atomic_uncollectable(sizeof(*test.weak));
  if (!test.weak) { mdk_vm_stack_destroy(&stack); return 0; }
  *test.weak = NULL;
  GC_allow_register_threads();
  int created = pthread_create(&thread, NULL, install_root, &test) == 0;
  if (created) pthread_join(thread, NULL);
  int ok = created && test.ok;
  /* Force a move to a larger scanned buffer while the referent is live. */
  for (int i = 0; ok && i < 100; ++i)
    ok = mdk_vm_stack_push(&stack, (mdk_vm_word)i);
  GC_gcollect();
  if (weak_alive(&test) != 1) ok = 0;
  if (!mdk_vm_stack_resize(&stack, 0)) ok = 0;
  /* Weak-pointer observations live only on short-lived worker stacks. */
  int alive = 1;
  for (int i = 0; i < 8 && alive == 1; ++i) {
    GC_gcollect();
    alive = weak_alive(&test);
  }
  if (alive != 0) ok = 0;
  GC_unregister_disappearing_link(test.weak);
  GC_free(test.weak);
  mdk_vm_stack_destroy(&stack);
  return ok;
}

/* A released block of the first capacity is the next stack's, and comes back
   cleared: the collector scans it, and a stale word would hold its referent.
   A stack that outgrew the first capacity, or whose limit is below it, neither
   leaves a spare nor takes one. */
static int reuse_test(void) {
  mdk_vm_stack first, second, small, large;
  mdk_vm_frame frame = {7, 11, 13, 17};
  if (!mdk_vm_stack_init(&first, 256, 64) || !mdk_vm_stack_push(&first, 41) ||
      !mdk_vm_stack_push(&first, 43) || !mdk_vm_stack_frame(&first, frame)) return 0;
  mdk_vm_word *words = first.words;
  mdk_vm_frame *frames = first.frames;
  mdk_vm_stack_destroy(&first);
  if (!mdk_vm_stack_init(&small, 8, 2) || !mdk_vm_stack_push(&small, 5) ||
      !mdk_vm_stack_frame(&small, frame)) return 0;
  int ok = small.words != words && small.word_capacity == 8 && small.frames != frames;
  if (!mdk_vm_stack_init(&second, 256, 64) || !mdk_vm_stack_push(&second, 7) ||
      !mdk_vm_stack_frame(&second, frame)) return 0;
  ok = ok && second.words == words && second.frames == frames && second.words[0] == 7;
  for (size_t i = 1; ok && i < second.word_capacity; ++i) ok = second.words[i] == 0;
  if (!mdk_vm_stack_init(&large, 256, 8)) return 0;
  for (int i = 0; ok && i < 100; ++i) ok = mdk_vm_stack_push(&large, i + 1);
  mdk_vm_word *grown = large.words;
  mdk_vm_stack_destroy(&large);
  mdk_vm_stack_destroy(&second);
  mdk_vm_stack_destroy(&small);
  if (!mdk_vm_stack_init(&first, 256, 8) || !mdk_vm_stack_push(&first, 1)) return 0;
  ok = ok && first.words == words && first.words != grown;
  mdk_vm_stack_destroy(&first);
  return ok;
}

/* A few words move one at a time and many in one call; either way the
   regions may overlap in the stated direction. */
static int move_test(void) {
  enum { MANY = 3 * MDK_VM_FEW_WORDS };
  for (size_t count = 0; count <= MANY; ++count) {
    mdk_vm_word down[MANY + 2], up[MANY + 2];
    for (size_t i = 0; i < MANY + 2; ++i) down[i] = up[i] = (mdk_vm_word)(100 + i);
    mdk_vm_move_down(down, down + 1, count);
    mdk_vm_move_up(up + 1, up, count);
    for (size_t i = 0; i < count; ++i)
      if (down[i] != (mdk_vm_word)(101 + i) || up[i + 1] != (mdk_vm_word)(100 + i)) return 0;
    if (down[count] != (mdk_vm_word)(100 + count) || up[0] != 100 ||
        up[count + 1] != (mdk_vm_word)(101 + count)) return 0;
  }
  return 1;
}

int vm_stack_tests(void) {
  mdk_vm_stack stack;
  mdk_vm_frame frame = {7, 11, 13, 17};
  if (!mdk_vm_stack_init(&stack, 130, 2)) FAIL();
  for (int i = 0; i < 130; ++i)
    if (!mdk_vm_stack_push(&stack, i + 1)) goto fail_stack;
  if (mdk_vm_stack_push(&stack, 999) || mdk_vm_stack_resize(&stack, 131) ||
      stack.word_count != 130 || stack.words[0] != 1 || stack.words[129] != 130)
    goto fail_stack;
  if (!mdk_vm_stack_resize(&stack, 3) || !mdk_vm_stack_resize(&stack, 130))
    goto fail_stack;
  if (stack.words[2] != 3 || stack.words[3] != 0 || stack.words[129] != 0)
    goto fail_stack;
  if (!mdk_vm_stack_frame(&stack, frame) || !mdk_vm_stack_frame(&stack, frame) ||
      mdk_vm_stack_frame(&stack, frame) || stack.frame_count != 2 ||
      stack.frames[0].function != 7 || stack.frames[1].operands != 17)
    goto fail_stack;
  mdk_vm_stack_destroy(&stack);
  if (!root_test() || !reuse_test() || !move_test()) FAIL();
  return 0;
fail_stack:
  mdk_vm_stack_destroy(&stack);
fail:
  fprintf(stderr, "VM stack regression failed\n");
  return 1;
}
