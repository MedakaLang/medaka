#ifndef GC_THREADS
#define GC_THREADS
#endif
#include "medaka_runtime.h"
#include "vm/enter.h"
#include "vm/closure.h"
#include "vm/externs.h"
#include "vm/object.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include <gc.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static long long no_args(void) { return MDK_TAG_NIL * 2 + 1; }

static void word(unsigned char *bytes, size_t *at, uint32_t value) {
  for (unsigned i = 0; i < 4; ++i) bytes[(*at)++] = (unsigned char)(value >> (8 * i));
}

static long long fixture(int tuple) {
  unsigned char bytes[128] = {'M', 'D', 'K', 'B'};
  size_t at = 4;
  word(bytes, &at, MDK_BCO_FORMAT_VERSION); word(bytes, &at, MDK_BC_ISA_VERSION);
  word(bytes, &at, MDK_ABI_VERSION);
  word(bytes, &at, 1); bytes[at++] = 'm'; bytes[at++] = 0; word(bytes, &at, 0);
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
  word(bytes, &at, 1); bytes[at++] = 'm'; bytes[at++] = 0; word(bytes, &at, 0);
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
  long long *loaded = (long long *)(uintptr_t)mdk_vm_load_object(scalar_fixture(number_kind, bits, text, length), no_args());
  return loaded && loaded[0] == MDK_TAG_OK ? loaded[1] : 0;
}

static int scalar_render_at(long long handle, unsigned index, unsigned kind, const char *expected, size_t length) {
  void **root = GC_malloc_uncollectable(sizeof(*root));
  if (!root) return 0;
  *root = (void *)(uintptr_t)mdk_vm_run_scalar(handle, (long long)(index * 2 + 1), (long long)(kind * 2 + 1));
  GC_gcollect();
  long long *result = *root;
  long long *text = result && result[0] == MDK_TAG_OK ? mdk_vm_cell(result[1], 3) : NULL;
  int ok = text && mdk_vm_string(result[1]) && text[1] == (long long)length &&
      !memcmp((unsigned char *)text + MDK_STRING_BYTES_OFFSET, expected, length);
  *root = NULL;
  GC_free(root);
  return ok;
}

static int scalar_render(long long handle, unsigned kind, const char *expected, size_t length) {
  return scalar_render_at(handle, 0, kind, expected, length);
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
  /* A Unit result carries no value, whatever word the entry returned. */
  if (!scalar_render(handle, MDK_BC_KIND_UNIT, "()", 2)) return 0;
  const char *bad_scalar = "invalid scalar representation";
  if (!is_error(mdk_vm_run_scalar(handle, 1, MDK_BC_KIND_BOOL * 2 + 1), bad_scalar) ||
      !is_error(mdk_vm_run_scalar(handle, 1, MDK_BC_KIND_STRING * 2 + 1), bad_scalar) ||
      !is_error(mdk_vm_run_scalar(handle, 1, MDK_BC_KIND_FLOAT * 2 + 1), bad_scalar) ||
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

static void args_function(unsigned char *bytes, size_t *at, const char *name,
                          const unsigned char *code, size_t length) {
  word(bytes, at, (uint32_t)strlen(name));
  memcpy(bytes + *at, name, strlen(name)); *at += strlen(name);
  word(bytes, at, 0); word(bytes, at, 0); word(bytes, at, 0);
  word(bytes, at, (uint32_t)length);
  memcpy(bytes + *at, code, length); *at += length;
}
/* mode 0 captures args in initialization, 1 faults, 2 stores Nil instead. */
static long long args_fixture(unsigned mode) {
  unsigned char bytes[512] = {'M', 'D', 'K', 'B'};
  size_t at = 4;
  word(bytes, &at, MDK_BCO_FORMAT_VERSION); word(bytes, &at, MDK_BC_ISA_VERSION);
  word(bytes, &at, MDK_ABI_VERSION); word(bytes, &at, 1); bytes[at++] = 'm'; bytes[at++] = 0; word(bytes, &at, 0);
  word(bytes, &at, 1); bytes[at++] = 4; /* Unit constant */
  word(bytes, &at, 2);
  bytes[at++] = 2; word(bytes, &at, 4); memcpy(bytes + at, "args", 4); at += 4;
  bytes[at++] = 6; word(bytes, &at, 5); memcpy(bytes + at, "saved", 5); at += 5;
  word(bytes, &at, 8);
  const unsigned char dynamic_first[] = {
    MDK_BC_CONST, 0,0,0,0, MDK_BC_EXTERN_CALL, 0,0,0,0, 1,0,0,0, 0,0,0,0,
    MDK_BC_FIELD_GET, 0,0,0,0, MDK_BC_RETURN,
  };
  const unsigned char init_capture[] = {
    MDK_BC_CONST, 0,0,0,0, MDK_BC_EXTERN_CALL, 0,0,0,0, 1,0,0,0, 0,0,0,0,
    MDK_BC_GLOBAL_INIT, 1,0,0,0, MDK_BC_CONST, 0,0,0,0, MDK_BC_RETURN,
  };
  const unsigned char init_failure[] = {
    MDK_BC_CONST, 0,0,0,0, MDK_BC_FIELD_GET, 0,0,0,0, MDK_BC_RETURN,
  };
  const unsigned char init_nil[] = {
    MDK_BC_NIL, MDK_BC_GLOBAL_INIT, 1,0,0,0, MDK_BC_CONST, 0,0,0,0, MDK_BC_RETURN,
  };
  const unsigned char captured_first[] = {
    MDK_BC_GLOBAL_GET, 1,0,0,0, MDK_BC_FIELD_GET, 0,0,0,0, MDK_BC_RETURN,
  };
  const unsigned char dynamic_empty[] = {
    MDK_BC_CONST, 0,0,0,0, MDK_BC_EXTERN_CALL, 0,0,0,0, 1,0,0,0, 0,0,0,0,
    MDK_BC_TEST_NIL, MDK_BC_RETURN,
  };
  const unsigned char failure[] = {
    MDK_BC_CONST, 0,0,0,0, MDK_BC_FIELD_GET, 0,0,0,0, MDK_BC_RETURN,
  };
  const unsigned char dynamic_second[] = {
    MDK_BC_CONST, 0,0,0,0, MDK_BC_EXTERN_CALL, 0,0,0,0, 1,0,0,0, 0,0,0,0,
    MDK_BC_FIELD_GET, 1,0,0,0, MDK_BC_FIELD_GET, 0,0,0,0, MDK_BC_RETURN,
  };
  const unsigned char captured_second[] = {
    MDK_BC_GLOBAL_GET, 1,0,0,0, MDK_BC_FIELD_GET, 1,0,0,0,
    MDK_BC_FIELD_GET, 0,0,0,0, MDK_BC_RETURN,
  };
  const unsigned char captured_empty[] = {
    MDK_BC_GLOBAL_GET, 1,0,0,0, MDK_BC_TEST_NIL, MDK_BC_RETURN,
  };
  args_function(bytes, &at, "main", dynamic_first, sizeof(dynamic_first));
  if (mode == 1) args_function(bytes, &at, "init", init_failure, sizeof(init_failure));
  else if (mode == 2) args_function(bytes, &at, "init", init_nil, sizeof(init_nil));
  else args_function(bytes, &at, "init", init_capture, sizeof(init_capture));
  args_function(bytes, &at, "captured", captured_first, sizeof(captured_first));
  args_function(bytes, &at, "empty", dynamic_empty, sizeof(dynamic_empty));
  args_function(bytes, &at, "failure", failure, sizeof(failure));
  args_function(bytes, &at, "second", dynamic_second, sizeof(dynamic_second));
  args_function(bytes, &at, "captured2", captured_second, sizeof(captured_second));
  args_function(bytes, &at, "savedEmpty", captured_empty, sizeof(captured_empty));
  word(bytes, &at, 1); bytes[at++] = 0; bytes[at++] = 1; word(bytes, &at, 1);
  long long *block = mdk_alloc((long long)(16 + at));
  block[0] = MDK_BYTEBLOCK_TAG; block[1] = (long long)at;
  memcpy(block + 2, bytes, at);
  return (long long)(uintptr_t)block;
}
static long long args_list(const char *first, const char *second) {
  long long tail = no_args();
  if (second) {
    long long fields[] = {mdk_runtime_string(second), tail};
    tail = mdk_vm_make_cell(MDK_TAG_CONS, 2, fields);
  }
  if (!first) return tail;
  long long fields[] = {mdk_runtime_string(first), tail};
  return mdk_vm_make_cell(MDK_TAG_CONS, 2, fields);
}
static long long args_handle(long long args, unsigned mode) {
  long long *result = (long long *)(uintptr_t)mdk_vm_load_object(args_fixture(mode), args);
  return result && result[0] == MDK_TAG_OK ? result[1] : 0;
}
static int is_error_tag(long long result) {
  mdk_vm_word *cell = mdk_vm_cell(result, 2);
  return cell && cell[0] == MDK_TAG_ERR;
}

static mdk_vm_word ok_payload(mdk_vm_word result) {
  const mdk_vm_word *cell = mdk_vm_cell(result, 2);
  return cell && cell[0] == MDK_TAG_OK ? cell[1] : 0;
}

typedef struct {
  void **handle_root;
  void **weak_owner;
  int use_session;
  int ok;
} handle_test;

static void *install_handle(void *arg) {
  handle_test *test = arg;
  struct GC_stack_base base;
  if (GC_get_stack_base(&base) != GC_SUCCESS) return NULL;
  int registered = GC_register_my_thread(&base);
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) return NULL;
  mdk_vm_word handle;
  if (test->use_session) {
    mdk_vm_word session = ok_payload(mdk_vm_open_session(no_args()));
    handle = ok_payload(mdk_vm_load_input(session, fixture(0), mdk_vm_make_cell(0, 0, NULL)));
    *test->handle_root = (void *)(uintptr_t)ok_payload(mdk_vm_run_value(handle, 1));
  } else {
    handle = ok_payload(mdk_vm_load_object(fixture(0), no_args()));
    *test->handle_root = (void *)(uintptr_t)handle;
  }
  if (handle && *test->handle_root) {
    const mdk_vm_word *words = (const mdk_vm_word *)(uintptr_t)handle;
    mdk_vm_program *program = (mdk_vm_program *)(uintptr_t)words[1];
    void *owner = test->use_session ? (void *)program->session : (void *)program;
    *test->weak_owner = owner;
    test->ok = owner && !program->root &&
        GC_general_register_disappearing_link(test->weak_owner, owner) == GC_SUCCESS;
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
  mdk_vm_word handle = (mdk_vm_word)(uintptr_t)*test->handle_root;
  if (test->use_session) {
    mdk_vm_word text = ok_payload(mdk_vm_value_scalar(handle, MDK_BC_KIND_INT * 2 + 1));
    test->ok = *test->weak_owner && mdk_vm_string(text) &&
        !strcmp((const char *)(uintptr_t)text + MDK_STRING_BYTES_OFFSET, "42");
  } else test->ok = *test->weak_owner && ok_payload(mdk_vm_run_int(handle, 1)) == 85;
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}

static void *check_owner(void *arg) {
  handle_test *test = arg;
  test->ok = *test->weak_owner != NULL;
  return NULL;
}

static int handle_worker(void *(*action)(void *), handle_test *test) {
  pthread_t thread;
  return pthread_create(&thread, NULL, action, test) == 0 && pthread_join(thread, NULL) == 0;
}

static int handle_lifetime(int use_session) {
  handle_test test = {.use_session = use_session};
  test.handle_root = GC_malloc_uncollectable(sizeof(*test.handle_root));
  test.weak_owner = GC_malloc_atomic_uncollectable(sizeof(*test.weak_owner));
  if (!test.handle_root || !test.weak_owner) goto fail;
  *test.handle_root = NULL;
  *test.weak_owner = NULL;
  GC_allow_register_threads();
  if (!handle_worker(install_handle, &test) || !test.ok) goto fail;
  GC_gcollect();
  if (!handle_worker(check_handle, &test) || !test.ok) goto fail;
  *test.handle_root = NULL;
  int alive = 1;
  for (int i = 0; i < 8 && alive; ++i) {
    GC_gcollect();
    if (!handle_worker(check_owner, &test)) goto fail;
    alive = test.ok;
  }
  if (alive) goto fail;
  GC_unregister_disappearing_link(test.weak_owner);
  GC_free(test.weak_owner);
  GC_free(test.handle_root);
  return 1;
fail:
  if (test.weak_owner) { GC_unregister_disappearing_link(test.weak_owner); GC_free(test.weak_owner); }
  if (test.handle_root) GC_free(test.handle_root);
  return 0;
}

extern long long mdk_args(long long);
extern long long __mdk_apply(long long, long long, const long long *);

typedef struct { void **closure; void **weak_args; int ok; } callback_args_test;

static void *create_argument_callback(void *raw) {
  callback_args_test *test = raw;
  struct GC_stack_base base;
  if (GC_get_stack_base(&base) != GC_SUCCESS) return NULL;
  int registered = GC_register_my_thread(&base);
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) return NULL;
  long long args = args_list("callback owner", NULL);
  long long *handle = (long long *)(uintptr_t)args_handle(args, 2);
  if (handle) {
    mdk_vm_program *program = (mdk_vm_program *)(uintptr_t)handle[1];
    *test->closure = (void *)(uintptr_t)mdk_vm_closure_new(program, 0, NULL);
    *test->weak_args = (void *)(uintptr_t)args;
    test->ok = *test->closure && *test->weak_args &&
        GC_general_register_disappearing_link(test->weak_args, *test->weak_args) == GC_SUCCESS;
  }
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}

static int callback_text(long long value) {
  const mdk_vm_word *text = mdk_vm_cell(value, 3);
  return text && mdk_vm_string(value) && text[MDK_STRING_BYTE_LENGTH_SLOT] == 14 &&
      !memcmp((const unsigned char *)text + MDK_STRING_BYTES_OFFSET, "callback owner", 14);
}

static void *check_argument_callback(void *raw) {
  callback_args_test *test = raw;
  struct GC_stack_base base;
  if (GC_get_stack_base(&base) != GC_SUCCESS) { test->ok = 0; return NULL; }
  int registered = GC_register_my_thread(&base);
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) { test->ok = 0; return NULL; }
  test->ok = *test->weak_args && !mdk_args_scope_active() &&
      callback_text(__mdk_apply((long long)(uintptr_t)*test->closure, 0, NULL)) &&
      !mdk_args_scope_active();
  if (test->ok) {
    long long outer_args = args_list("different outer", NULL);
    struct mdk_args_scope outer;
    mdk_args_scope_enter(&outer, outer_args);
    test->ok = callback_text(__mdk_apply((long long)(uintptr_t)*test->closure, 0, NULL)) &&
        mdk_args_scope_active() && mdk_args(1) == outer_args;
    mdk_args_scope_leave(&outer);
    test->ok = test->ok && !mdk_args_scope_active();
  }
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}

static int callback_argument_lifetime(void) {
  callback_args_test test = {0}; pthread_t thread;
  test.closure = GC_malloc_uncollectable(sizeof(*test.closure));
  test.weak_args = GC_malloc_atomic_uncollectable(sizeof(*test.weak_args));
  if (!test.closure || !test.weak_args) goto fail;
  *test.closure = NULL; *test.weak_args = NULL;
  GC_allow_register_threads();
  if (pthread_create(&thread, NULL, create_argument_callback, &test) != 0 ||
      pthread_join(thread, NULL) != 0 || !test.ok) goto fail;
  GC_gcollect();
  if (pthread_create(&thread, NULL, check_argument_callback, &test) != 0 ||
      pthread_join(thread, NULL) != 0 || !test.ok) goto fail;
  GC_unregister_disappearing_link(test.weak_args);
  GC_free(test.weak_args); GC_free(test.closure);
  return 1;
fail:
  if (test.weak_args) { GC_unregister_disappearing_link(test.weak_args); GC_free(test.weak_args); }
  if (test.closure) GC_free(test.closure);
  return 0;
}
typedef struct { void **root; int ok; } args_root_test;
static void *install_argument_handle(void *raw) {
  args_root_test *test = raw;
  struct GC_stack_base base;
  if (GC_get_stack_base(&base) != GC_SUCCESS) return NULL;
  int registered = GC_register_my_thread(&base);
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) return NULL;
  long long list = args_list("worker", "\xf0\x9f\x8d\xa3");
  *test->root = (void *)(uintptr_t)args_handle(list, 2);
  test->ok = *test->root != NULL;
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}
static int argument_lifetime(void) {
  args_root_test test = {0}; pthread_t worker;
  test.root = GC_malloc_uncollectable(sizeof(*test.root));
  if (!test.root) return 0;
  *test.root = NULL;
  GC_allow_register_threads();
  int ok = pthread_create(&worker, NULL, install_argument_handle, &test) == 0;
  if (ok) ok = pthread_join(worker, NULL) == 0 && test.ok;
  if (ok) {
    GC_gcollect();
    long long handle = (long long)(uintptr_t)*test.root;
    ok = scalar_render_at(handle, 0, MDK_BC_KIND_STRING, "worker", 6) &&
      scalar_render_at(handle, 5, MDK_BC_KIND_STRING, "\xf0\x9f\x8d\xa3", 4);
  }
  *test.root = NULL; GC_free(test.root);
  return ok;
}
static int argument_boundaries(void) {
  const mdk_vm_extern *adapter = mdk_vm_extern_find((const unsigned char *)"args", 4);
  long long unit = 1, value;
  if (!adapter || adapter->arity != 1 || mdk_args_scope_active() || adapter->invoke(&unit, &value, NULL)) return 0;
  long long outer_args = args_list("outer", NULL);
  struct mdk_args_scope outer;
  mdk_args_scope_enter(&outer, outer_args);
  int ok = 0;
  if (!mdk_args_scope_active() || mdk_args(1) != outer_args ||
      !adapter->invoke(&unit, &value, NULL) || value != outer_args) goto done;
  long long a = args_list("\xf0\x9f\x8d\xa3", "alpha");
  long long b = args_list("other", "beta");
  long long handle_a = args_handle(a, 0), handle_b = args_handle(b, 0);
  long long handle_empty = args_handle(no_args(), 0);
  if (!handle_a || !handle_b || !handle_empty || mdk_args(1) != outer_args) goto done;
  if (!scalar_render_at(handle_a, 0, MDK_BC_KIND_STRING, "\xf0\x9f\x8d\xa3", 4) ||
      !scalar_render_at(handle_a, 2, MDK_BC_KIND_STRING, "\xf0\x9f\x8d\xa3", 4) ||
      !scalar_render_at(handle_a, 5, MDK_BC_KIND_STRING, "alpha", 5) ||
      !scalar_render_at(handle_a, 6, MDK_BC_KIND_STRING, "alpha", 5) ||
      !scalar_render_at(handle_b, 0, MDK_BC_KIND_STRING, "other", 5) ||
      !scalar_render_at(handle_b, 2, MDK_BC_KIND_STRING, "other", 5) ||
      !scalar_render_at(handle_b, 5, MDK_BC_KIND_STRING, "beta", 4) ||
      !scalar_render_at(handle_a, 0, MDK_BC_KIND_STRING, "\xf0\x9f\x8d\xa3", 4) ||
      !scalar_render_at(handle_empty, 3, MDK_BC_KIND_BOOL, "true", 4) ||
      !scalar_render_at(handle_empty, 7, MDK_BC_KIND_BOOL, "true", 4) ||
      mdk_args(1) != outer_args) goto done;
  if (!is_error_tag(mdk_vm_run_scalar(handle_a, 9, 1)) || mdk_args(1) != outer_args ||
      !is_error_tag(mdk_vm_load_object(args_fixture(1), a)) || mdk_args(1) != outer_args) goto done;
  long long fields[] = {3, no_args()};
  long long non_string = mdk_vm_make_cell(MDK_TAG_CONS, 2, fields);
  fields[0] = mdk_runtime_string("valid"); fields[1] = 3;
  long long improper = mdk_vm_make_cell(MDK_TAG_CONS, 2, fields);
  long long cyclic = args_list("cycle", NULL);
  mdk_vm_word *cycle = mdk_vm_cell(cyclic, 3);
  if (!cycle) goto done;
  cycle[2] = cyclic;
  const long long invalid[] = {0, 2, 3, non_string, improper, cyclic};
  for (size_t i = 0; i < sizeof(invalid) / sizeof(invalid[0]); ++i)
    if (!is_error_tag(mdk_vm_load_object(fixture(0), invalid[i])) || mdk_args(1) != outer_args) goto done;
  if (!argument_lifetime() || mdk_args(1) != outer_args) goto done;
  ok = 1;
done:
  mdk_args_scope_leave(&outer);
  if (mdk_args_scope_active() || adapter->invoke(&unit, &value, NULL)) return 0;
  return ok;
}

static int session_handles(void) {
  mdk_vm_word bytes = fixture(0), empty = mdk_vm_make_cell(0, 0, NULL);
  mdk_vm_word session = ok_payload(mdk_vm_open_session(no_args()));
  mdk_vm_word program = ok_payload(mdk_vm_load_input(session, bytes, empty));
  mdk_vm_word value = ok_payload(mdk_vm_run_value(program, 1));
  if (!session || !program || !value) return 0;
  GC_gcollect();
  mdk_vm_word result = ok_payload(mdk_vm_value_scalar(value, MDK_BC_KIND_INT * 2 + 1));
  if (!mdk_vm_string(result) || strcmp((const char *)(uintptr_t)result + MDK_STRING_BYTES_OFFSET, "42"))
    return 0;
  const mdk_vm_word fields[] = {mdk_runtime_string("m"), mdk_runtime_string("x"), program};
  mdk_vm_word row = mdk_vm_make_cell(MDK_TUPLE_TAG, 3, fields);
  mdk_vm_word bad = mdk_vm_make_cell(1, 1, &row);
  return is_error(mdk_vm_open_session(0), "invalid VM program arguments") &&
         is_error(mdk_vm_load_input(program, bytes, empty), "invalid VM session handle") &&
         is_error(mdk_vm_load_input(session, 1, empty), "invalid VM bytecode buffer") &&
         is_error(mdk_vm_load_input(session, bytes, 1), "invalid VM input bindings") &&
         is_error(mdk_vm_load_input(session, bytes, bad), "invalid VM input binding") &&
         is_error(mdk_vm_read_binding(value, 1), "invalid VM program handle") &&
         is_error(mdk_vm_read_binding(program, 0), "invalid VM binding reference") &&
         is_error(mdk_vm_read_binding(program, -1), "invalid VM binding reference") &&
         is_error(mdk_vm_read_binding(program, 1), "invalid VM binding reference") &&
         is_error(mdk_vm_run_value(value, 1), "invalid VM program handle") &&
         is_error(mdk_vm_value_scalar(program, 1), "invalid VM value handle") &&
         is_error(mdk_vm_value_scalar(value, -1), "invalid VM result kind");
}

int vm_entry_tests(void) {
  if (!session_handles() || !handle_lifetime(0) || !handle_lifetime(1) || !scalar_boundaries() || !argument_boundaries() ||
      !callback_argument_lifetime()) goto failed;
  long long bytes = fixture(0);
  long long *loaded = (long long *)(uintptr_t)mdk_vm_load_object(bytes, no_args());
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
      !is_error(mdk_vm_load_object(1, no_args()), "invalid VM bytecode buffer") ||
      !is_error(mdk_vm_load_object(bytes, no_args()), "load:")) goto failed;
  loaded = (long long *)(uintptr_t)mdk_vm_load_object(fixture(1), no_args());
  if (loaded[0] != MDK_TAG_OK ||
      !is_error(mdk_vm_run_int(loaded[1], 1), "did not return an Int")) goto failed;
  return 0;
failed:
  fputs("VM entry boundary failed\n", stderr);
  return 1;
}
