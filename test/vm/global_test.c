#ifndef GC_THREADS
#define GC_THREADS
#endif
#include "medaka_abi.h"
#include "vm/closure.h"
#include "vm/object.h"
#include "vm/opcodes.h"
#include "vm/vm.h"
#include <gc.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
  unsigned char bytes[256]; size_t size, second_name, function_ref, initializer_arity, initializer_tag, main_code;
} object;
static void byte(object *o, unsigned x) { o->bytes[o->size++] = (unsigned char)x; }
static void word(object *o, unsigned x) {
  for (unsigned i = 0; i < 4; ++i) byte(o, x >> (8 * i));
}
static void function(object *o, char name, const unsigned char *code, size_t n) {
  word(o, 1); byte(o, (unsigned char)name);
  if (name == 'i') o->initializer_arity = o->size;
  word(o, 0); word(o, 0); word(o, 0); word(o, (unsigned)n);
  if (name == 'm') o->main_code = o->size;
  memcpy(o->bytes + o->size, code, n); o->size += n;
}
static object fixture(const unsigned char *init, size_t n) {
  object o = {{'M', 'D', 'K', 'B'}, 4, 0, 0, 0, 0, 0};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  word(&o, 1); byte(&o, 'm'); byte(&o, 0); word(&o, 0);
  word(&o, 2); byte(&o, 0); byte(&o, 0); word(&o, 42); word(&o, 0); byte(&o, 4);
  word(&o, 3);
  byte(&o, 6); word(&o, 1); byte(&o, 'a');
  byte(&o, 6); word(&o, 1); o.second_name = o.size; byte(&o, 'b');
  byte(&o, 0); o.function_ref = o.size; word(&o, 1);
  word(&o, 3);
  const unsigned char main_code[] = {MDK_BC_GLOBAL_GET, 1, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char read_code[] = {MDK_BC_GLOBAL_GET, 0, 0, 0, 0, MDK_BC_RETURN};
  function(&o, 'm', main_code, sizeof(main_code));
  function(&o, 'r', read_code, sizeof(read_code));
  function(&o, 'i', init, n);
  word(&o, 1); byte(&o, 0); o.initializer_tag = o.size; byte(&o, 1); word(&o, 2);
  return o;
}

static int rejected(object o, const char *reason) {
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(o.bytes, o.size, &fault);
  if (p) { mdk_vm_program_destroy(p); return 0; }
  return fault.reason && !strcmp(fault.reason, reason);
}
static int init_failure(const unsigned char *code, size_t n, mdk_vm_limits limits, const char *reason) {
  object o = fixture(code, n); mdk_vm_fault fault; mdk_vm_result result = {0};
  mdk_vm_program *p = mdk_vm_load(o.bytes, o.size, &fault);
  if (!p) return 0;
  int ok = !mdk_vm_initialize(p, limits, &fault) && fault.reason && !strcmp(fault.reason, reason) &&
      !p->references[0].global->written && !p->references[1].global->written &&
      p->references[0].global->value == 0 && p->references[1].global->value == 0 &&
      !mdk_vm_initialize(p, limits, &fault) && fault.reason &&
      !strcmp(fault.reason, "VM initialization is running or failed") &&
      !mdk_vm_run(p, 0, limits, &result, &fault) && fault.reason &&
      !strcmp(fault.reason, "VM program is not initialized");
  mdk_vm_program_destroy(p); return ok;
}

typedef struct { mdk_vm_result *result; void **weak; int ok; } lifetime;
static int register_worker(void) {
  struct GC_stack_base base;
  return GC_get_stack_base(&base) == GC_SUCCESS ? GC_register_my_thread(&base) : GC_UNIMPLEMENTED;
}
static void *create_escaped(void *arg) {
  lifetime *t = arg; int registered = register_worker();
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) return NULL;
  const unsigned char init[] = {
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_TUPLE, 1, 0, 0, 0, MDK_BC_GLOBAL_INIT, 0, 0, 0, 0,
    MDK_BC_CLOSURE, 2, 0, 0, 0, 0, 0, 0, 0, MDK_BC_GLOBAL_INIT, 1, 0, 0, 0,
    MDK_BC_CONST, 1, 0, 0, 0, MDK_BC_RETURN
  };
  object o = fixture(init, sizeof(init)); mdk_vm_fault fault;
  mdk_vm_program *p = mdk_vm_load(o.bytes, o.size, &fault);
  if (p) {
    if (mdk_vm_initialize(p, (mdk_vm_limits){100, 32, 1000}, &fault) &&
        mdk_vm_run(p, 0, (mdk_vm_limits){100, 32, 1000}, t->result, &fault)) {
      t->weak[0] = (void *)(uintptr_t)t->result->value;
      t->weak[1] = p;
      t->weak[2] = (void *)(uintptr_t)p->references[0].global->value;
      t->ok = 1;
      for (int i = 0; i < 3; ++i)
        if (!t->weak[i] || GC_general_register_disappearing_link(&t->weak[i], t->weak[i]) != GC_SUCCESS)
          t->ok = 0;
    }
    mdk_vm_program_destroy(p);
  }
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}
static void *verify_escaped(void *arg) {
  lifetime *t = arg; int registered = register_worker();
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) { t->ok = 0; return NULL; }
  mdk_vm_result result = {0}; mdk_vm_fault fault;
  t->ok = t->weak[0] && t->weak[1] && t->weak[2] &&
      mdk_vm_apply(t->result->value, NULL, 0, (mdk_vm_limits){100, 32, 1000}, &result, &fault);
  if (t->ok) {
    const mdk_vm_word *tuple = (const void *)(uintptr_t)result.value;
    t->ok = (const void *)tuple == t->weak[2] && tuple[0] == MDK_TUPLE_TAG && tuple[1] == 85;
  }
  mdk_vm_result_destroy(&result);
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}
static void *release_escaped(void *arg) { lifetime *t = arg; mdk_vm_result_destroy(t->result); return NULL; }
static void *check_weak(void *arg) {
  lifetime *t = arg; t->ok = 0;
  for (int i = 0; i < 3; ++i) if (t->weak[i]) t->ok = 1;
  return NULL;
}
static int worker(void *(*fn)(void *), lifetime *t) {
  pthread_t thread;
  return pthread_create(&thread, NULL, fn, t) == 0 && pthread_join(thread, NULL) == 0;
}
int vm_global_ownership_test(void) {
  lifetime t = {0}; t.result = calloc(1, sizeof(*t.result));
  t.weak = GC_malloc_atomic_uncollectable(3 * sizeof(*t.weak));
  if (!t.result || !t.weak) goto fail;
  memset(t.weak, 0, 3 * sizeof(*t.weak)); GC_allow_register_threads();
  if (!worker(create_escaped, &t) || !t.ok) goto fail;
  GC_gcollect();
  if (!worker(verify_escaped, &t) || !t.ok || !worker(release_escaped, &t)) goto fail;
  int alive = 1;
  for (int i = 0; i < 8 && alive; ++i) {
    GC_gcollect(); if (!worker(check_weak, &t)) goto fail; alive = t.ok;
  }
  if (alive) {
    fputs("escaped global still reachable after destroying its result\n", stderr);
    goto fail;
  }
  for (int i = 0; i < 3; ++i) GC_unregister_disappearing_link(&t.weak[i]);
  GC_free(t.weak); free(t.result); return 0;
fail:
  if (t.weak) {
    for (int i = 0; i < 3; ++i) GC_unregister_disappearing_link(&t.weak[i]);
    GC_free(t.weak);
  }
  if (t.result) { mdk_vm_result_destroy(t.result); free(t.result); }
  return 1;
}

int vm_global_tests(void) {
  const unsigned char init[] = {
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_GLOBAL_INIT, 0, 0, 0, 0,
    MDK_BC_CALL_EXACT, 2, 0, 0, 0, 0, 0, 0, 0, MDK_BC_GLOBAL_INIT, 1, 0, 0, 0,
    MDK_BC_CONST, 1, 0, 0, 0, MDK_BC_RETURN
  };
  const mdk_vm_limits limits = {100, 32, 1000};
  object o = fixture(init, sizeof(init)); mdk_vm_fault fault; mdk_vm_result result = {0};
  mdk_vm_program *p = mdk_vm_load(o.bytes, o.size, &fault);
  if (!p) goto fail;
  mdk_vm_word closure = mdk_vm_closure_new(p, 1, NULL);
  if (!closure || mdk_vm_run(p, 0, limits, &result, &fault) ||
      !fault.reason || strcmp(fault.reason, "VM program is not initialized") ||
      mdk_vm_apply(closure, NULL, 0, limits, &result, &fault) ||
      !fault.reason || strcmp(fault.reason, "VM program is not initialized") ||
      !mdk_vm_initialize(p, limits, &fault) || !mdk_vm_initialize(p, limits, &fault) ||
      mdk_vm_run(p, 2, limits, &result, &fault) ||
      !fault.reason || strcmp(fault.reason, "initializer is not a public entry") ||
      !mdk_vm_run(p, 0, limits, &result, &fault) || result.value != 85) goto fail;
  mdk_vm_result_destroy(&result);
  if (!mdk_vm_apply(closure, NULL, 0, limits, &result, &fault) || result.value != 85) goto fail;
  mdk_vm_result_destroy(&result); mdk_vm_program_destroy(p); p = NULL;

  o = fixture(init, sizeof(init)); o.bytes[o.second_name] = 'a';
  if (!rejected(o, "duplicate global identity")) goto fail;
  o = fixture(init, sizeof(init)); o.bytes[o.initializer_tag] = 0; o.size -= 4;
  if (!rejected(o, "globals require a module initializer")) goto fail;
  o = fixture(init, sizeof(init)); o.bytes[o.initializer_arity] = 1; o.bytes[o.initializer_arity + 4] = 1;
  if (!rejected(o, "initializer must be closed and nullary")) goto fail;
  o = fixture(init, sizeof(init)); o.bytes[o.function_ref] = 2;
  if (!rejected(o, "initializer cannot be a function reference")) goto fail;
  o = fixture(init, sizeof(init)); o.bytes[o.main_code + 1] = 2;
  if (!rejected(o, "reference is not a global definition")) goto fail;
  o = fixture(init, sizeof(init)); o.bytes[o.main_code] = MDK_BC_GLOBAL_INIT;
  if (!rejected(o, "global write outside module initializer")) goto fail;

  const unsigned char read_first[] = {MDK_BC_GLOBAL_GET, 0, 0, 0, 0, MDK_BC_DROP, MDK_BC_CONST, 1, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char duplicate[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_GLOBAL_INIT, 0, 0, 0, 0,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_GLOBAL_INIT, 0, 0, 0, 0, MDK_BC_CONST, 1, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char unset[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_GLOBAL_INIT, 0, 0, 0, 0,
    MDK_BC_CONST, 1, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char not_unit[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_RETURN};
  if (!init_failure(read_first, sizeof(read_first), limits, "global read before initialization") ||
      !init_failure(duplicate, sizeof(duplicate), limits, "invalid or repeated global initialization") ||
      !init_failure(unset, sizeof(unset), limits, "initializer left a global unset") ||
      !init_failure(not_unit, sizeof(not_unit), limits, "initializer did not return Unit") ||
      !init_failure(init, sizeof(init), (mdk_vm_limits){100, 32, 2}, "VM instruction limit reached")) goto fail;
  const unsigned char null_witness[] = {MDK_BC_NULL_DICT, MDK_BC_GLOBAL_INIT, 0, 0, 0, 0,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_GLOBAL_INIT, 1, 0, 0, 0,
    MDK_BC_CONST, 1, 0, 0, 0, MDK_BC_RETURN};
  o = fixture(null_witness, sizeof(null_witness)); p = mdk_vm_load(o.bytes, o.size, &fault);
  if (!p || !mdk_vm_initialize(p, limits, &fault) || !p->references[0].global->written ||
      p->references[0].global->value != 0) goto fail;
  mdk_vm_program_destroy(p); p = NULL;
  const unsigned char heap_init[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_TUPLE, 1, 0, 0, 0,
    MDK_BC_GLOBAL_INIT, 0, 0, 0, 0, MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_GLOBAL_INIT, 1, 0, 0, 0,
    MDK_BC_CONST, 1, 0, 0, 0, MDK_BC_RETURN};
  o = fixture(heap_init, sizeof(heap_init)); p = mdk_vm_load(o.bytes, o.size, &fault);
  if (!p || !mdk_vm_initialize(p, limits, &fault)) goto fail;
  closure = mdk_vm_closure_new(p, 1, NULL);
  if (!closure) goto fail;
  mdk_vm_program_destroy(p); p = NULL; GC_gcollect();
  if (!mdk_vm_apply(closure, NULL, 0, limits, &result, &fault)) goto fail;
  mdk_vm_word *tuple = (void *)(uintptr_t)result.value;
  if (!tuple || tuple[0] != MDK_TUPLE_TAG || tuple[1] != 85) goto fail;
  mdk_vm_result_destroy(&result);
  return 0;
fail:
  mdk_vm_result_destroy(&result); mdk_vm_program_destroy(p);
  fprintf(stderr, "VM global initialization regression failed\n"); return 1;
}
