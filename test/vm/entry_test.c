#ifndef GC_THREADS
#define GC_THREADS
#endif
#include "medaka_runtime.h"
#include "vm/enter.h"
#include "vm/object.h"
#include "vm/opcodes.h"
#include "vm/value.h"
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

static long long scalar_fixture(unsigned number_kind, uint64_t bits, const char *text, size_t length) {
  unsigned char bytes[256] = {'M', 'D', 'K', 'B'};
  size_t at = 4;
  word(bytes, &at, MDK_BCO_FORMAT_VERSION); word(bytes, &at, MDK_BC_ISA_VERSION);
  word(bytes, &at, MDK_ABI_VERSION);
  word(bytes, &at, 1); bytes[at++] = 'm';
  word(bytes, &at, 1);
  if (text) {
    bytes[at++] = 1; word(bytes, &at, (uint32_t)length);
    memcpy(bytes + at, text, length); at += length;
  } else {
    bytes[at++] = 0; bytes[at++] = (unsigned char)number_kind;
    word(bytes, &at, (uint32_t)bits); word(bytes, &at, (uint32_t)(bits >> 32));
  }
  word(bytes, &at, 0);
  word(bytes, &at, 1); word(bytes, &at, 1); bytes[at++] = 'f';
  word(bytes, &at, 0); word(bytes, &at, 0); word(bytes, &at, 0);
  word(bytes, &at, 6);
  bytes[at++] = MDK_BC_CONST; word(bytes, &at, 0); bytes[at++] = MDK_BC_RETURN;
  word(bytes, &at, 1); bytes[at++] = 0; bytes[at++] = 0;
  long long *block = mdk_alloc((long long)(16 + at));
  block[0] = MDK_BYTEBLOCK_TAG; block[1] = (long long)at;
  memcpy(block + 2, bytes, at);
  return (long long)(uintptr_t)block;
}

static long long scalar_handle(unsigned number_kind, uint64_t bits, const char *text, size_t length) {
  long long *loaded = (long long *)(uintptr_t)mdk_vm_load_object(scalar_fixture(number_kind, bits, text, length));
  return loaded && loaded[0] == MDK_TAG_OK ? loaded[1] : 0;
}

static int scalar_render(long long handle, unsigned kind, const char *expected, size_t length) {
  void **root = GC_malloc_uncollectable(sizeof(*root));
  if (!root) return 0;
  *root = (void *)(uintptr_t)mdk_vm_run_scalar(handle, 1, (long long)(kind * 2 + 1));
  GC_gcollect();
  long long *result = *root;
  long long *text = result && result[0] == MDK_TAG_OK ? mdk_vm_cell(result[1], 3) : NULL;
  int ok = text && mdk_vm_string(result[1]) && text[1] == (long long)length &&
      !memcmp((unsigned char *)text + MDK_STRING_BYTES_OFFSET, expected, length);
  *root = NULL;
  GC_free(root);
  return ok;
}

static int is_error(long long result, const char *message) {
  long long *cell = (long long *)(uintptr_t)result;
  long long *text = (long long *)(uintptr_t)cell[1];
  return cell[0] == MDK_TAG_ERR && text[0] == MDK_STR_TAG &&
      strstr((const char *)(text + 3), message) != NULL;
}

static int scalar_boundaries(void) {
  const struct { unsigned stored, result; uint64_t bits; const char *text; } cases[] = {
    {MDK_BC_KIND_INT, MDK_BC_KIND_INT, UINT64_C(0xffffffffffffffd6), "-42"},
    {MDK_BC_KIND_INT, MDK_BC_KIND_INT, UINT64_C(0x3fffffffffffffff), "4611686018427387903"},
    {MDK_BC_KIND_INT, MDK_BC_KIND_INT, UINT64_C(0xc000000000000000), "-4611686018427387904"},
    {MDK_BC_KIND_U8, MDK_BC_KIND_U8, 255, "255"},
    {MDK_BC_KIND_U16, MDK_BC_KIND_U16, 65535, "65535"},
    {MDK_BC_KIND_U32, MDK_BC_KIND_U32, UINT32_MAX, "4294967295"},
    {MDK_BC_KIND_U64, MDK_BC_KIND_U64, UINT64_MAX, "18446744073709551615"},
    {MDK_BC_KIND_I32, MDK_BC_KIND_I32, UINT32_C(0x80000000), "-2147483648"},
    {MDK_BC_KIND_I64, MDK_BC_KIND_I64, UINT64_C(0x8000000000000000), "-9223372036854775808"},
    {MDK_BC_KIND_FLOAT, MDK_BC_KIND_FLOAT, UINT64_C(0x7ff8000000000000), "nan"},
    {MDK_BC_KIND_FLOAT, MDK_BC_KIND_FLOAT, UINT64_C(0x8000000000000000), "-0.0"},
    {MDK_BC_KIND_FLOAT, MDK_BC_KIND_FLOAT, 0, "0.0"},
    {MDK_BC_KIND_FLOAT, MDK_BC_KIND_FLOAT, UINT64_C(0x7ff0000000000000), "inf"},
    {MDK_BC_KIND_FLOAT, MDK_BC_KIND_FLOAT, UINT64_C(0xfff0000000000000), "-inf"},
    {MDK_BC_KIND_INT, MDK_BC_KIND_BOOL, 0, "false"},
    {MDK_BC_KIND_INT, MDK_BC_KIND_BOOL, 1, "true"},
    {MDK_BC_KIND_INT, MDK_BC_KIND_UNIT, 0, "()"},
    {MDK_BC_KIND_INT, MDK_BC_KIND_CHAR, 0x1f41f, "\xf0\x9f\x90\x9f"},
  };
  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
    long long handle = scalar_handle(cases[i].stored, cases[i].bits, NULL, 0);
    if (!handle || !scalar_render(handle, cases[i].result, cases[i].text, strlen(cases[i].text))) return 0;
  }
  long long nul_char = scalar_handle(MDK_BC_KIND_INT, 0, NULL, 0);
  if (!nul_char || !scalar_render(nul_char, MDK_BC_KIND_CHAR, "\0", 1)) return 0;
  const char embedded[] = {'a', '\0', 'b'};
  long long string_handle = scalar_handle(0, 0, embedded, sizeof(embedded));
  if (!string_handle || !scalar_render(string_handle, MDK_BC_KIND_STRING, embedded, sizeof(embedded))) return 0;
  long long handle = scalar_handle(MDK_BC_KIND_INT, 42, NULL, 0);
  long long surrogate = scalar_handle(MDK_BC_KIND_INT, 0xd800, NULL, 0);
  long long too_large = scalar_handle(MDK_BC_KIND_INT, 0x110000, NULL, 0);
  long long negative = scalar_handle(MDK_BC_KIND_INT, UINT64_MAX, NULL, 0);
  long long wide = scalar_handle(MDK_BC_KIND_INT, 256, NULL, 0);
  if (!handle || !surrogate || !too_large || !negative || !wide) return 0;
  const char *bad_scalar = "invalid scalar representation";
  if (!is_error(mdk_vm_run_scalar(handle, 1, MDK_BC_KIND_BOOL * 2 + 1), bad_scalar) ||
      !is_error(mdk_vm_run_scalar(handle, 1, MDK_BC_KIND_STRING * 2 + 1), bad_scalar) ||
      !is_error(mdk_vm_run_scalar(handle, 1, MDK_BC_KIND_FLOAT * 2 + 1), bad_scalar) ||
      !is_error(mdk_vm_run_scalar(handle, 1, MDK_BC_KIND_UNIT * 2 + 1), bad_scalar) ||
      !is_error(mdk_vm_run_scalar(wide, 1, MDK_BC_KIND_U8 * 2 + 1), bad_scalar) ||
      !is_error(mdk_vm_run_scalar(surrogate, 1, MDK_BC_KIND_CHAR * 2 + 1), bad_scalar) ||
      !is_error(mdk_vm_run_scalar(too_large, 1, MDK_BC_KIND_CHAR * 2 + 1), bad_scalar) ||
      !is_error(mdk_vm_run_scalar(negative, 1, MDK_BC_KIND_CHAR * 2 + 1), bad_scalar) ||
      !is_error(mdk_vm_run_scalar(handle, 1, 0), "invalid VM result kind") ||
      !is_error(mdk_vm_run_scalar(handle, 1, -1), "invalid VM result kind") ||
      !is_error(mdk_vm_run_scalar(handle, 1, (MDK_BC_KIND_UNIT + 1) * 2 + 1), "invalid VM result kind") ||
      !is_error(mdk_vm_run_scalar(handle, 0, 1), "invalid VM entry index") ||
      !is_error(mdk_vm_run_scalar(handle, -1, 1), "invalid VM entry index") ||
      !is_error(mdk_vm_run_scalar(handle, INT64_C(8589934593), 1), "invalid VM entry index") ||
      !is_error(mdk_vm_run_scalar(handle, 3, 1), "entry") ||
      !is_error(mdk_vm_run_scalar(1, 1, 1), "invalid VM program handle")) return 0;
  return 1;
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
  if (!handle_lifetime() || !scalar_boundaries()) goto failed;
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
