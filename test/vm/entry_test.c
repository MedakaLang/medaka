#ifndef GC_THREADS
#define GC_THREADS
#endif
#include "medaka_runtime.h"
#include "vm/enter.h"
#include "vm/object.h"
#include "vm/opcodes.h"
#include <gc.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static void word(unsigned char *bytes, size_t *at, uint32_t value) {
  for (unsigned i = 0; i < 4; ++i) bytes[(*at)++] = (unsigned char)(value >> (8 * i));
}

static long long fixture(int tuple) {
  unsigned char bytes[128] = {'M', 'D', 'K', 'B'};
  size_t at = 4;
  word(bytes, &at, MDK_BCO_FORMAT_VERSION); word(bytes, &at, MDK_BC_ISA_VERSION);
  word(bytes, &at, MDK_ABI_VERSION);
  word(bytes, &at, 1); bytes[at++] = 'm';
  word(bytes, &at, 1); bytes[at++] = 0; bytes[at++] = 0;
  word(bytes, &at, 42); word(bytes, &at, 0);
  word(bytes, &at, 0);
  word(bytes, &at, 1); word(bytes, &at, 1); bytes[at++] = 'f';
  word(bytes, &at, 0); word(bytes, &at, 0); word(bytes, &at, 0);
  word(bytes, &at, tuple ? 11 : 6);
  bytes[at++] = MDK_BC_CONST; word(bytes, &at, 0);
  if (tuple) { bytes[at++] = MDK_BC_TUPLE; word(bytes, &at, 1); }
  bytes[at++] = MDK_BC_RETURN;
  word(bytes, &at, 1); bytes[at++] = 0; bytes[at++] = 0;
  long long *block = mdk_alloc((long long)(16 + at));
  block[0] = MDK_BYTEBLOCK_TAG; block[1] = (long long)at;
  memcpy(block + 2, bytes, at);
  return (long long)(uintptr_t)block;
}

static int is_error(long long result, const char *message) {
  long long *cell = (long long *)(uintptr_t)result;
  long long *text = (long long *)(uintptr_t)cell[1];
  return cell[0] == MDK_TAG_ERR && text[0] == MDK_STR_TAG &&
      strstr((const char *)(text + 3), message) != NULL;
}

typedef struct {
  void **handle_root;
  void **weak_program;
  int ok;
} handle_test;

static void *install_handle(void *arg) {
  handle_test *test = arg;
  struct GC_stack_base base;
  if (GC_get_stack_base(&base) != GC_SUCCESS) return NULL;
  int registered = GC_register_my_thread(&base);
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) return NULL;
  long long *loaded = (long long *)(uintptr_t)mdk_vm_load_object(fixture(0));
  if (loaded && loaded[0] == MDK_TAG_OK) {
    long long *handle = (long long *)(uintptr_t)loaded[1];
    mdk_vm_program *program = (mdk_vm_program *)(uintptr_t)handle[1];
    *test->handle_root = handle;
    *test->weak_program = program;
    test->ok = program && program->root == NULL &&
        GC_general_register_disappearing_link(test->weak_program, program) == GC_SUCCESS;
  }
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}

static void *check_handle(void *arg) {
  handle_test *test = arg;
  struct GC_stack_base base;
  if (GC_get_stack_base(&base) != GC_SUCCESS) { test->ok = 0; return NULL; }
  int registered = GC_register_my_thread(&base);
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) { test->ok = 0; return NULL; }
  long long *result = (long long *)(uintptr_t)mdk_vm_run_int((long long)(uintptr_t)*test->handle_root, 1);
  test->ok = *test->weak_program && result && result[0] == MDK_TAG_OK && result[1] == 85;
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}

static void *check_program(void *arg) {
  handle_test *test = arg;
  test->ok = *test->weak_program != NULL;
  return NULL;
}

static int handle_worker(void *(*action)(void *), handle_test *test) {
  pthread_t thread;
  return pthread_create(&thread, NULL, action, test) == 0 && pthread_join(thread, NULL) == 0;
}

static int handle_lifetime(void) {
  handle_test test = {0};
  test.handle_root = GC_malloc_uncollectable(sizeof(*test.handle_root));
  test.weak_program = GC_malloc_atomic_uncollectable(sizeof(*test.weak_program));
  if (!test.handle_root || !test.weak_program) goto fail;
  *test.handle_root = NULL;
  *test.weak_program = NULL;
  GC_allow_register_threads();
  if (!handle_worker(install_handle, &test) || !test.ok) goto fail;
  GC_gcollect();
  if (!handle_worker(check_handle, &test) || !test.ok) goto fail;
  *test.handle_root = NULL;
  int alive = 1;
  for (int i = 0; i < 8 && alive; ++i) {
    GC_gcollect();
    if (!handle_worker(check_program, &test)) goto fail;
    alive = test.ok;
  }
  if (alive) goto fail;
  GC_unregister_disappearing_link(test.weak_program);
  GC_free(test.weak_program);
  GC_free(test.handle_root);
  return 1;
fail:
  if (test.weak_program) { GC_unregister_disappearing_link(test.weak_program); GC_free(test.weak_program); }
  if (test.handle_root) GC_free(test.handle_root);
  return 0;
}

int vm_entry_tests(void) {
  if (!handle_lifetime()) goto failed;
  long long bytes = fixture(0);
  long long *loaded = (long long *)(uintptr_t)mdk_vm_load_object(bytes);
  if (loaded[0] != MDK_TAG_OK) goto failed;
  long long handle = loaded[1];
  /* The loader copies bytes and the handle owns the program after C-root release. */
  memset((void *)((uintptr_t)bytes + 16), 0, (size_t)((long long *)(uintptr_t)bytes)[1]);
  GC_gcollect();
  long long *result = (long long *)(uintptr_t)mdk_vm_run_int(handle, 1);
  if (result[0] != MDK_TAG_OK || result[1] != 85) goto failed;
  if (!is_error(mdk_vm_run_int(handle, -1), "invalid VM entry index") ||
      !is_error(mdk_vm_run_int(handle, 0), "invalid VM entry index") ||
      !is_error(mdk_vm_run_int(handle, 3), "entry") ||
      !is_error(mdk_vm_run_int(bytes, 1), "invalid VM program handle") ||
      !is_error(mdk_vm_load_object(1), "invalid VM bytecode buffer") ||
      !is_error(mdk_vm_load_object(bytes), "load:")) goto failed;
  loaded = (long long *)(uintptr_t)mdk_vm_load_object(fixture(1));
  if (loaded[0] != MDK_TAG_OK ||
      !is_error(mdk_vm_run_int(loaded[1], 1), "did not return an Int")) goto failed;
  return 0;
failed:
  fputs("VM entry boundary failed\n", stderr);
  return 1;
}
