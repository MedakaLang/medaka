#ifndef GC_THREADS
#define GC_THREADS
#endif
#include <gc.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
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

int vm_stack_tests(void) {
  mdk_vm_stack stack;
  mdk_vm_frame frame = {7, 11, 13, 17};
  if (!mdk_vm_stack_init(&stack, 130, 2)) goto fail;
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
  if (!root_test()) goto fail;
  return 0;
fail_stack:
  mdk_vm_stack_destroy(&stack);
fail:
  fprintf(stderr, "VM stack regression failed\n");
  return 1;
}
