#ifndef GC_THREADS
#define GC_THREADS
#endif
#include "medaka_abi.h"
#include "vm/apply.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include "vm/vm.h"
#include <gc.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { unsigned char data[256]; size_t n; } object;
static void word(object *o, uint32_t v) {
  for (unsigned i = 0; i < 4; ++i) o->data[o->n++] = (unsigned char)(v >> (8 * i));
}
static void function(object *o, char name, unsigned arity, const unsigned char *code, size_t n) {
  word(o, 1); o->data[o->n++] = (unsigned char)name;
  word(o, arity); word(o, arity); word(o, 0); word(o, (uint32_t)n);
  memcpy(o->data + o->n, code, n); o->n += n;
}
static object make_object(void) {
  object o = {{'M', 'D', 'K', 'B'}, 4};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  word(&o, 1); o.data[o.n++] = 'm';
  word(&o, 1); o.data[o.n++] = 0; o.data[o.n++] = 0; word(&o, 42); word(&o, 0);
  word(&o, 2); o.data[o.n++] = 0; word(&o, 1); o.data[o.n++] = 0; word(&o, 2);
  word(&o, 5);
  const unsigned char entry[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char tuple[] = {MDK_BC_LOAD_SLOT, 0, 0, 0, 0,
    MDK_BC_LOAD_SLOT, 1, 0, 0, 0, MDK_BC_LOAD_SLOT, 2, 0, 0, 0,
    MDK_BC_TUPLE, 3, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char self[] = {MDK_BC_CLOSURE, 1, 0, 0, 0, 0, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char factory[] = {MDK_BC_CLOSURE, 0, 0, 0, 0, 0, 0, 0, 0, MDK_BC_RETURN};
  function(&o, 'e', 0, entry, sizeof(entry));
  function(&o, 't', 3, tuple, sizeof(tuple));
  function(&o, 's', 0, self, sizeof(self));
  function(&o, 'v', 0, entry, sizeof(entry));
  function(&o, 'f', 0, factory, sizeof(factory));
  word(&o, 1); o.data[o.n++] = 0; o.data[o.n++] = 0;
  return o;
}

static int apply_error(mdk_vm_word target, const mdk_vm_word *args, uint32_t count,
                       mdk_vm_limits limits, const char *reason) {
  mdk_vm_result result = {0}; mdk_vm_fault fault;
  int ok = mdk_vm_apply(target, args, count, limits, &result, &fault);
  if (ok) { mdk_vm_result_destroy(&result); return 0; }
  return fault.reason && !strcmp(fault.reason, reason);
}

typedef struct {
  mdk_vm_result *result;
  void **weak;
  int ok;
} lifetime;

static int register_worker(void) {
  struct GC_stack_base base;
  return GC_get_stack_base(&base) == GC_SUCCESS ? GC_register_my_thread(&base) : GC_UNIMPLEMENTED;
}

static void *create_escaped(void *arg) {
  lifetime *test = arg;
  int registered = register_worker();
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) return NULL;
  object o = make_object(); mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(o.data, o.n, &fault);
  if (program) {
    mdk_vm_word closure = mdk_vm_closure_new(program, 1, NULL);
    mdk_vm_word value = 85;
    mdk_vm_word heap = mdk_vm_make_cell(MDK_TUPLE_TAG, 1, &value);
    if (closure && heap && mdk_vm_apply(closure, &heap, 1,
                                       (mdk_vm_limits){256, 32, 1000}, test->result, &fault)) {
      test->weak[0] = (void *)(uintptr_t)test->result->value;
      test->weak[1] = (void *)(uintptr_t)closure;
      test->weak[2] = program;
      test->weak[3] = (void *)(uintptr_t)heap;
      test->ok = 1;
      for (int i = 0; i < 4; ++i)
        if (GC_general_register_disappearing_link(&test->weak[i], test->weak[i]) != GC_SUCCESS)
          test->ok = 0;
    }
    mdk_vm_program_destroy(program);
  }
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}

static void *apply_escaped(void *arg) {
  lifetime *test = arg;
  int registered = register_worker();
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) { test->ok = 0; return NULL; }
  mdk_vm_result result = {0}; mdk_vm_fault fault;
  const mdk_vm_word args[] = {5, 7};
  test->ok = test->weak[0] && test->weak[1] && test->weak[2] && test->weak[3] &&
      mdk_vm_apply(test->result->value, args, 2, (mdk_vm_limits){256, 32, 1000}, &result, &fault);
  if (test->ok) {
    mdk_vm_word *tuple = mdk_vm_cell(result.value, 4);
    mdk_vm_word *saved = tuple ? mdk_vm_cell(tuple[1], 2) : NULL;
    test->ok = tuple && tuple[0] == MDK_TUPLE_TAG && tuple[2] == 5 && tuple[3] == 7 &&
        saved && (void *)saved == test->weak[3] && saved[0] == MDK_TUPLE_TAG && saved[1] == 85;
  }
  mdk_vm_result_destroy(&result);
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}

static void *release_escaped(void *arg) {
  lifetime *test = arg;
  mdk_vm_result_destroy(test->result);
  return NULL;
}

static void *check_weak(void *arg) {
  lifetime *test = arg;
  test->ok = 0;
  for (int i = 0; i < 4; ++i) if (test->weak[i]) test->ok = 1;
  return NULL;
}

static int worker(void *(*fn)(void *), lifetime *test) {
  pthread_t thread;
  return pthread_create(&thread, NULL, fn, test) == 0 && pthread_join(thread, NULL) == 0;
}

static int escaped_lifetime(void) {
  lifetime test = {0};
  test.result = calloc(1, sizeof(*test.result));
  test.weak = GC_malloc_atomic_uncollectable(4 * sizeof(*test.weak));
  if (!test.result || !test.weak) goto fail;
  memset(test.weak, 0, 4 * sizeof(*test.weak));
  GC_allow_register_threads();
  if (!worker(create_escaped, &test) || !test.ok) goto fail;
  GC_gcollect();
  if (!worker(apply_escaped, &test) || !test.ok) goto fail;
  if (!worker(release_escaped, &test)) goto fail;
  int alive = 1;
  for (int i = 0; i < 8 && alive; ++i) {
    GC_gcollect();
    if (!worker(check_weak, &test)) goto fail;
    alive = test.ok;
  }
  if (alive) goto fail;
  for (int i = 0; i < 4; ++i) GC_unregister_disappearing_link(&test.weak[i]);
  GC_free(test.weak); free(test.result);
  return 1;
fail:
  if (test.weak) {
    for (int i = 0; i < 4; ++i) GC_unregister_disappearing_link(&test.weak[i]);
    GC_free(test.weak);
  }
  if (test.result) { mdk_vm_result_destroy(test.result); free(test.result); }
  return 0;
}

int vm_apply_tests(void) {
  object o = make_object(); mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(o.data, o.n, &fault);
  mdk_vm_result r1 = {0}, r2 = {0}, r3 = {0}, r4 = {0};
  if (!program) goto fail;
  const mdk_vm_limits limits = {256, 32, 1000};
  mdk_vm_word values[] = {3, 5, 7};
  const mdk_vm_word factory_args[] = {3, 5, 7};
  mdk_vm_word original = mdk_vm_closure_new(program, 1, NULL);
  mdk_vm_word loop = mdk_vm_closure_new(program, 2, NULL);
  mdk_vm_word scalar = mdk_vm_closure_new(program, 3, NULL);
  mdk_vm_word factory = mdk_vm_closure_new(program, 4, NULL);
  if (!original || !loop || !scalar || !factory) goto fail;
  if (!mdk_vm_apply(original, values, 1, limits, &r1, &fault)) goto fail;
  values[0] = 99;
  mdk_vm_word *pap = mdk_vm_cell(r1.value, MDK_PAP_ARGS_SLOT + 1);
  if (!pap || pap[0] != MDK_PAP_HEADER || pap[MDK_PAP_CLOSURE_SLOT] != original ||
      pap[MDK_PAP_COUNT_SLOT] != 1 || pap[MDK_PAP_ARGS_SLOT] != 3) goto fail;
  if (!mdk_vm_apply(r1.value, values + 1, 1, limits, &r2, &fault)) goto fail;
  values[1] = 99;
  pap = mdk_vm_cell(r2.value, MDK_PAP_ARGS_SLOT + 2);
  if (!pap || pap[0] != MDK_PAP_HEADER || pap[MDK_PAP_CLOSURE_SLOT] != original ||
      pap[MDK_PAP_COUNT_SLOT] != 2 || pap[MDK_PAP_ARGS_SLOT] != 3 ||
      pap[MDK_PAP_ARGS_SLOT + 1] != 5) goto fail;
  mdk_vm_program_destroy(program);
  program = NULL;
  GC_gcollect();
  if (!mdk_vm_apply(r2.value, values + 2, 1, limits, &r3, &fault)) goto fail;
  mdk_vm_word *tuple = mdk_vm_cell(r3.value, 4);
  if (!tuple || tuple[0] != MDK_TUPLE_TAG || tuple[1] != 3 || tuple[2] != 5 || tuple[3] != 7) goto fail;
  if (!mdk_vm_apply(factory, factory_args, 3, limits, &r4, &fault)) goto fail;
  tuple = mdk_vm_cell(r4.value, 4);
  if (!tuple || tuple[0] != MDK_TUPLE_TAG || tuple[1] != 3 || tuple[2] != 5 || tuple[3] != 7) goto fail;
  if (!apply_error(loop, values, 1, (mdk_vm_limits){256, 32, 100}, "VM instruction limit reached") ||
      !apply_error(scalar, values, 1, limits, "dynamic target is not a local VM callable") ||
      !apply_error(original, values, 3, (mdk_vm_limits){2, 32, 100}, "VM stack limit or allocation failure") ||
      !apply_error(factory, values, 3, (mdk_vm_limits){256, 1, 100}, "VM stack limit or allocation failure")) goto fail;
  mdk_vm_word bad = mdk_vm_pap(original, 1, values);
  pap = mdk_vm_cell(bad, MDK_PAP_ARGS_SLOT + 1);
  if (!pap) goto fail;
  pap[MDK_PAP_COUNT_SLOT] = -1;
  if (!apply_error(bad, values, 1, limits, "target is not a VM callable")) goto fail;
  pap[MDK_PAP_COUNT_SLOT] = 3;
  if (!apply_error(bad, values, 1, limits, "target is not a VM callable")) goto fail;
  pap[MDK_PAP_COUNT_SLOT] = 1; pap[MDK_PAP_CLOSURE_SLOT] = 3;
  if (!apply_error(bad, values, 1, limits, "target is not a VM callable")) goto fail;
  pap[0] = 123;
  if (!apply_error(bad, values, 1, limits, "target is not a VM callable")) goto fail;
  mdk_vm_result_destroy(&r1); mdk_vm_result_destroy(&r2);
  mdk_vm_result_destroy(&r3); mdk_vm_result_destroy(&r4);
  mdk_vm_program_destroy(program);
  if (!escaped_lifetime()) goto fail;
  return 0;
fail:
  mdk_vm_result_destroy(&r1); mdk_vm_result_destroy(&r2);
  mdk_vm_result_destroy(&r3); mdk_vm_result_destroy(&r4);
  mdk_vm_program_destroy(program);
  fprintf(stderr, "VM application regression failed\n");
  return 1;
}
