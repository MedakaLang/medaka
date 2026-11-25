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
#include "vm/vm.h"

typedef struct {
  mdk_vm_result *result; /* Allocated by malloc, deliberately outside the GC heap. */
  void **weak;
  int ok;
} result_test;

static void put_word(unsigned char *bytes, size_t *at, uint32_t word) {
  for (unsigned i = 0; i < 4; ++i) bytes[(*at)++] = (unsigned char)(word >> (8 * i));
}

static int register_worker(void) {
  struct GC_stack_base base;
  if (GC_get_stack_base(&base) != GC_SUCCESS) return GC_UNIMPLEMENTED;
  return GC_register_my_thread(&base);
}

static void *run_result(void *arg) {
  result_test *test = arg;
  int registered = register_worker();
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) return NULL;
  unsigned char bytes[128] = {'M', 'D', 'K', 'B'};
  size_t at = 4;
  put_word(bytes, &at, MDK_BCO_FORMAT_VERSION); put_word(bytes, &at, MDK_BC_ISA_VERSION);
  put_word(bytes, &at, MDK_ABI_VERSION);
  put_word(bytes, &at, 1); bytes[at++] = 'm'; bytes[at++] = 0; put_word(bytes, &at, 0);
  put_word(bytes, &at, 1); bytes[at++] = 0; bytes[at++] = 0;
  put_word(bytes, &at, 42); put_word(bytes, &at, 0);
  put_word(bytes, &at, 0); /* references */
  put_word(bytes, &at, 1); put_word(bytes, &at, 1); bytes[at++] = 'f';
  put_word(bytes, &at, 0); put_word(bytes, &at, 0); put_word(bytes, &at, 0);
  put_word(bytes, &at, 11);
  bytes[at++] = MDK_BC_CONST; put_word(bytes, &at, 0);
  bytes[at++] = MDK_BC_TUPLE; put_word(bytes, &at, 1);
  bytes[at++] = MDK_BC_RETURN;
  put_word(bytes, &at, 1); bytes[at++] = 0; bytes[at++] = 0;
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(bytes, at, &fault);
  if (program) {
    int ok = mdk_vm_run(program, 0, (mdk_vm_limits){100, 100, 100}, test->result, &fault);
    mdk_vm_program_destroy(program);
    if (ok) {
      void *object = (void *)(uintptr_t)test->result->value;
      *test->weak = object;
      test->ok = GC_general_register_disappearing_link(test->weak, object) == GC_SUCCESS;
    }
  }
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}

static void *inspect_result(void *arg) {
  result_test *test = arg;
  const long long *cell = *test->weak;
  test->ok = cell && (uintptr_t)cell == (uintptr_t)test->result->value &&
      cell[0] == MDK_TUPLE_TAG && cell[1] == 85;
  return NULL;
}

static void *inspect_weak(void *arg) {
  result_test *test = arg;
  test->ok = *test->weak != NULL;
  return NULL;
}

static void *release_result(void *arg) {
  result_test *test = arg;
  mdk_vm_result_destroy(test->result);
  test->ok = test->result->value == 0 && test->result->root == NULL &&
      test->result->steps == 0 && test->result->peak_words == 0 &&
      test->result->peak_frames == 0;
  return NULL;
}

static int worker(void *(*action)(void *), result_test *test) {
  pthread_t thread;
  if (pthread_create(&thread, NULL, action, test) != 0) return 0;
  return pthread_join(thread, NULL) == 0;
}

int vm_result_tests(void) {
  result_test test = {0};
  test.result = calloc(1, sizeof(*test.result));
  test.weak = GC_malloc_atomic_uncollectable(sizeof(*test.weak));
  if (!test.result || !test.weak) goto fail;
  *test.weak = NULL;
  GC_allow_register_threads();
  if (!worker(run_result, &test) || !test.ok) goto fail;
  GC_gcollect();
  if (!worker(inspect_result, &test) || !test.ok) goto fail;
  if (!worker(release_result, &test) || !test.ok) goto fail;
  int alive = 1;
  for (int i = 0; i < 8 && alive; ++i) {
    GC_gcollect();
    if (!worker(inspect_weak, &test)) goto fail;
    alive = test.ok;
  }
  if (alive) goto fail;
  GC_unregister_disappearing_link(test.weak);
  GC_free(test.weak);
  free(test.result);
  return 0;
fail:
  fprintf(stderr, "VM result ownership regression failed\n");
  if (test.weak) { GC_unregister_disappearing_link(test.weak); GC_free(test.weak); }
  if (test.result) { mdk_vm_result_destroy(test.result); free(test.result); }
  return 1;
}
