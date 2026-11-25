#ifndef GC_THREADS
#define GC_THREADS
#endif
#include <gc.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "medaka_abi.h"
#include "vm/opcodes.h"
#include "vm/stack.h"
#include "vm/vm.h"

extern mdk_vm_word __mdk_apply(mdk_vm_word, mdk_vm_word, const mdk_vm_word *);

typedef struct {
  unsigned char bytes[160];
  size_t size, count_at, capture_at;
} fixture;

static void word(fixture *f, uint32_t value) {
  for (unsigned i = 0; i < 4; ++i) f->bytes[f->size++] = (unsigned char)(value >> (8 * i));
}

static fixture make_fixture(void) {
  fixture f = {{'M', 'D', 'K', 'B'}, 4, 0, 0};
  word(&f, MDK_BCO_FORMAT_VERSION); word(&f, MDK_BC_ISA_VERSION); word(&f, MDK_ABI_VERSION);
  word(&f, 1); f.bytes[f.size++] = 'm'; f.bytes[f.size++] = 0; word(&f, 0);
  word(&f, 1); f.bytes[f.size++] = 1; word(&f, 5);
  memcpy(f.bytes + f.size, "hello", 5); f.size += 5;
  word(&f, 1); f.bytes[f.size++] = 0; word(&f, 1);
  word(&f, 2);
  word(&f, 1); f.bytes[f.size++] = 'f';
  word(&f, 0); word(&f, 0); word(&f, 0); word(&f, 20);
  f.bytes[f.size++] = MDK_BC_CONST; word(&f, 0);
  f.bytes[f.size++] = MDK_BC_CLOSURE; word(&f, 0);
  f.count_at = f.size; word(&f, 1);
  f.bytes[f.size++] = MDK_BC_TUPLE; word(&f, 1);
  f.bytes[f.size++] = MDK_BC_RETURN;
  word(&f, 1); f.bytes[f.size++] = 'g';
  word(&f, 0); word(&f, 0); word(&f, 1); word(&f, 6);
  f.bytes[f.size++] = MDK_BC_LOAD_CAPTURE; f.capture_at = f.size; word(&f, 0);
  f.bytes[f.size++] = MDK_BC_RETURN;
  word(&f, 1); f.bytes[f.size++] = 0; f.bytes[f.size++] = 0;
  return f;
}

typedef struct {
  mdk_vm_result *result;
  void **weak;
  int ok;
} closure_test;

static int register_worker(void) {
  struct GC_stack_base base;
  if (GC_get_stack_base(&base) != GC_SUCCESS) return GC_UNIMPLEMENTED;
  return GC_register_my_thread(&base);
}

static void *create_result(void *arg) {
  closure_test *test = arg;
  int registered = register_worker();
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) return NULL;
  fixture f = make_fixture();
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(f.bytes, f.size, &fault);
  if (program) {
    if (mdk_vm_run(program, 0, (mdk_vm_limits){100, 100, 100}, test->result, &fault)) {
      mdk_vm_word *tuple = (void *)(uintptr_t)test->result->value;
      void *closure = (void *)(uintptr_t)tuple[1];
      test->weak[0] = closure;
      test->weak[1] = program;
      test->ok = GC_general_register_disappearing_link(&test->weak[0], closure) == GC_SUCCESS &&
                 GC_general_register_disappearing_link(&test->weak[1], program) == GC_SUCCESS;
    }
    mdk_vm_program_destroy(program);
  }
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}

static void *apply_result(void *arg) {
  closure_test *test = arg;
  int registered = register_worker();
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) { test->ok = 0; return NULL; }
  mdk_vm_result result = {0};
  mdk_vm_fault fault;
  mdk_vm_word *tuple = (void *)(uintptr_t)test->result->value;
  test->ok = test->weak[0] && test->weak[1] && tuple[0] == MDK_TUPLE_TAG &&
      (void *)(uintptr_t)tuple[1] == test->weak[0] &&
      mdk_vm_apply(tuple[1], NULL, 0, (mdk_vm_limits){100, 100, 100}, &result, &fault);
  if (test->ok) {
    const unsigned char *cell = (void *)(uintptr_t)result.value;
    const mdk_vm_word *header = (const void *)cell;
    test->ok = header[0] == MDK_STR_TAG && header[MDK_STRING_BYTE_LENGTH_SLOT] == 5 &&
        !memcmp(cell + MDK_STRING_BYTES_OFFSET, "hello", 5);
  }
  if (test->ok) {
    /* Enter through the native vector after the program owner was destroyed and
       the collector ran; the escaped closure must retain its capture and owner. */
    mdk_vm_word value = __mdk_apply(tuple[1], 0, NULL);
    GC_gcollect();
    const unsigned char *cell = (void *)(uintptr_t)value;
    const mdk_vm_word *header = (const void *)cell;
    test->ok = header && header[0] == MDK_STR_TAG &&
        header[MDK_STRING_BYTE_LENGTH_SLOT] == 5 &&
        !memcmp(cell + MDK_STRING_BYTES_OFFSET, "hello", 5);
    GC_reachable_here((void *)(uintptr_t)value);
  }
  mdk_vm_result_destroy(&result);
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}

static void *release_result(void *arg) {
  closure_test *test = arg;
  mdk_vm_result_destroy(test->result);
  return NULL;
}

static void *check_weak(void *arg) {
  closure_test *test = arg;
  test->ok = test->weak[0] != NULL || test->weak[1] != NULL;
  return NULL;
}

static int worker(void *(*action)(void *), closure_test *test) {
  pthread_t thread;
  if (pthread_create(&thread, NULL, action, test) != 0) return 0;
  return pthread_join(thread, NULL) == 0;
}

static int rejects(fixture *f, const char *reason) {
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(f->bytes, f->size, &fault);
  if (program) { mdk_vm_program_destroy(program); return 0; }
  return fault.reason && !strcmp(fault.reason, reason);
}

int vm_closure_tests(void) {
  fixture f = make_fixture();
  f.bytes[f.count_at] = 0;
  if (!rejects(&f, "closure capture count disagrees with target")) goto fail_early;
  f = make_fixture(); f.bytes[f.capture_at] = 1;
  if (!rejects(&f, "capture index out of bounds")) goto fail_early;
  f = make_fixture(); f.bytes[f.count_at - 5] = MDK_BC_CALL_EXACT; f.bytes[f.count_at] = 0;
  if (!rejects(&f, "direct call targets capturing function")) goto fail_early;

  closure_test test = {0};
  test.result = calloc(1, sizeof(*test.result));
  test.weak = GC_malloc_atomic_uncollectable(2 * sizeof(*test.weak));
  if (!test.result || !test.weak) goto fail;
  test.weak[0] = NULL; test.weak[1] = NULL;
  GC_allow_register_threads();
  if (!worker(create_result, &test) || !test.ok) goto fail;
  GC_gcollect();
  if (!worker(apply_result, &test) || !test.ok) goto fail;
  if (!worker(release_result, &test)) goto fail;
  int alive = 1;
  for (int i = 0; i < 8 && alive; ++i) {
    GC_gcollect();
    if (!worker(check_weak, &test)) goto fail;
    alive = test.ok;
  }
  if (alive) goto fail;
  GC_unregister_disappearing_link(&test.weak[0]);
  GC_unregister_disappearing_link(&test.weak[1]);
  GC_free(test.weak); free(test.result);
  return 0;
fail:
  if (test.weak) {
    GC_unregister_disappearing_link(&test.weak[0]);
    GC_unregister_disappearing_link(&test.weak[1]);
    GC_free(test.weak);
  }
  if (test.result) { mdk_vm_result_destroy(test.result); free(test.result); }
fail_early:
  fprintf(stderr, "VM closure lifetime regression failed\n");
  return 1;
}
