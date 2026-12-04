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
#include "vm/closure.h"
#include "vm/dictionary.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include "vm/vm.h"

typedef struct {
  unsigned char data[420]; size_t n, method, witness_count, captures, make_ref;
} object;
static void word(object *o, uint32_t x) {
  for (unsigned i = 0; i < 4; ++i) o->data[o->n++] = (unsigned char)(x >> (8 * i));
}
static void name(object *o, const char *s, size_t n) {
  word(o, (uint32_t)n); memcpy(o->data + o->n, s, n); o->n += n;
}
static void function(object *o, char id, unsigned arity, const unsigned char *code, size_t n) {
  name(o, &id, 1); word(o, arity); word(o, arity);
  if (id == 'm') o->captures = o->n;
  word(o, 0); word(o, (uint32_t)n);
  memcpy(o->data + o->n, code, n); o->n += n;
}
static object fixture(void) {
  object o = {{'M', 'D', 'K', 'B'}, 4, 0, 0, 0, 0};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  name(&o, "m", 1); o.data[o.n++] = 0; word(&o, 0);
  word(&o, 1); o.data[o.n++] = 0; o.data[o.n++] = 0; word(&o, 42); word(&o, 0);
  word(&o, 4);
  o.data[o.n++] = 0; word(&o, 1); /* method function */
  o.data[o.n++] = 9; name(&o, "I", 1); name(&o, "\xc3\xa9", 2);
  word(&o, 1); o.method = o.n; word(&o, 0); word(&o, 1); word(&o, 1);
  o.data[o.n++] = 9; name(&o, "S", 1); name(&o, "sub", 3);
  word(&o, 0); word(&o, 0); word(&o, 0);
  o.data[o.n++] = 9; name(&o, "W", 1); name(&o, "wrapped", 7);
  word(&o, 0); word(&o, 1); word(&o, 0);
  word(&o, 6);
  const unsigned char main_code[] = {
    MDK_BC_MAKE_DICT, 2, 0, 0, 0, 0, 0, 0, 0, MDK_BC_DUP,
    MDK_BC_MAKE_DICT, 1, 0, 0, 0, 2, 0, 0, 0,
    MDK_BC_TUPLE, 1, 0, 0, 0, MDK_BC_RETURN
  };
  /* Capture offsets inside the encoded entry's code for invalid controls. */
  o.make_ref = o.n + 4 + 1 + 16 + 11;
  o.witness_count = o.make_ref + 4;
  function(&o, 'e', 0, main_code, sizeof(main_code));
  const unsigned char method[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char call[] = {
    MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_DICT_SLOT, 1, 0, 0, 0,
    MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_CALL_DYNAMIC, 1, 0, 0, 0,
    MDK_BC_RETURN
  };
  const unsigned char super[] = {MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_FIELD_GET, 0, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char req[] = {MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_FIELD_GET, 2, 0, 0, 0, MDK_BC_RETURN};
  function(&o, 'm', 1, method, sizeof(method));
  function(&o, 'c', 1, call, sizeof(call));
  function(&o, 's', 1, super, sizeof(super));
  function(&o, 'r', 1, req, sizeof(req));
  /* Both paths reach the same wrapper. Only the fallthrough at byte 29
     receives the dictionary made by the preceding instruction. */
  const unsigned char wrap[] = {
    MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_BRANCH_FALSE, 20, 0, 0, 0,
    MDK_BC_LOAD_SLOT, 1, 0, 0, 0, MDK_BC_JUMP, 29, 0, 0, 0,
    MDK_BC_MAKE_DICT, 2, 0, 0, 0, 0, 0, 0, 0,
    MDK_BC_MAKE_DICT, 3, 0, 0, 0, 1, 0, 0, 0, MDK_BC_RETURN
  };
  function(&o, 'w', 2, wrap, sizeof(wrap));
  word(&o, 1); o.data[o.n++] = 0; o.data[o.n++] = 0;
  return o;
}

static int refused(object *o, const char *reason) {
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(o->data, o->n, &fault);
  if (!p && fault.reason && !strcmp(fault.reason, reason)) return 1;
  fprintf(stderr, "dictionary loader: expected %s, got %s\n", reason,
          p ? "success" : fault.reason ? fault.reason : "no reason");
  if (p) mdk_vm_program_destroy(p);
  return 0;
}

typedef struct { mdk_vm_result *result; void **weak; int ok; } lifetime;
static int register_worker(void) {
  struct GC_stack_base base;
  return GC_get_stack_base(&base) == GC_SUCCESS ? GC_register_my_thread(&base) : GC_UNIMPLEMENTED;
}
static void *create(void *arg) {
  lifetime *t = arg; int registered = register_worker();
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) return NULL;
  object o = fixture(); mdk_vm_fault fault;
  mdk_vm_program *p = mdk_vm_load(o.data, o.n, &fault);
  if (p) {
    if (mdk_vm_run(p, 0, (mdk_vm_limits){100, 32, 1000}, t->result, &fault)) {
      mdk_vm_word *tuple = (void *)(uintptr_t)t->result->value;
      mdk_vm_word dict = tuple[1], method = 0, child = 0;
      if (mdk_vm_dictionary_field(NULL, dict, 1, 1, &method) &&
          mdk_vm_dictionary_field(NULL, dict, 0, 0, &child)) {
        t->weak[0] = GC_base((void *)(uintptr_t)dict);
        t->weak[1] = p;
        t->weak[2] = (void *)(uintptr_t)method;
        t->weak[3] = GC_base((void *)(uintptr_t)child);
        t->ok = 1;
        for (int i = 0; i < 4; ++i)
          if (!t->weak[i] || GC_general_register_disappearing_link(&t->weak[i], t->weak[i]) != GC_SUCCESS)
            t->ok = 0;
      }
    }
    mdk_vm_program_destroy(p);
  }
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}
static void *verify(void *arg) {
  lifetime *t = arg; int registered = register_worker();
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) { t->ok = 0; return NULL; }
  mdk_vm_word *tuple = (void *)(uintptr_t)t->result->value;
  t->ok = tuple && t->weak[0] && t->weak[1] && t->weak[2] && t->weak[3];
  mdk_vm_word dict = t->ok ? tuple[1] : 0, method = 0, super = 0, required = 0;
  size_t array_length;
  mdk_vm_result result = {0}; mdk_vm_fault fault;
  t->ok = t->ok && tuple[0] == MDK_TUPLE_TAG && mdk_vm_dictionary(NULL, dict) &&
      !mdk_vm_dictionary(NULL, t->result->value) && !mdk_vm_array(dict, &array_length) &&
      ((mdk_vm_word *)(uintptr_t)dict)[0] == 177806 && /* djb2 of U+00E9 */
      mdk_vm_dictionary_field(NULL, dict, 0, 0, &super) &&
      mdk_vm_dictionary_field(NULL, dict, 2, 0, &required) && super == required &&
      mdk_vm_dictionary_field(NULL, dict, 1, 1, &method) &&
      !mdk_vm_dictionary_field(NULL, dict, 1, 0, &method) &&
      !mdk_vm_dictionary_field(NULL, dict, 0, 1, &method) &&
      !mdk_vm_dictionary_field(NULL, dict, 3, 0, &method) &&
      mdk_vm_dictionary_field(NULL, dict, 1, 1, &method) &&
      mdk_vm_apply(method, &dict, 1, (mdk_vm_limits){100, 32, 1000}, &result, &fault) && result.value == 85;
  mdk_vm_result_destroy(&result);
  for (uint32_t index = 2; t->ok && index <= 4; ++index) {
    mdk_vm_word closure = mdk_vm_closure_new(t->weak[1], index, NULL);
    t->ok = closure && mdk_vm_apply(closure, &dict, 1, (mdk_vm_limits){100, 32, 1000}, &result, &fault) &&
        result.value == (index == 2 ? 85 : super);
    mdk_vm_result_destroy(&result);
  }
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}
static void *release(void *arg) { lifetime *t = arg; mdk_vm_result_destroy(t->result); return NULL; }
static void *check(void *arg) {
  lifetime *t = arg; t->ok = 0;
  for (int i = 0; i < 4; ++i) if (t->weak[i]) t->ok |= 1 << i;
  return NULL;
}
static int worker(void *(*fn)(void *), lifetime *t) {
  pthread_t thread;
  int error = pthread_create(&thread, NULL, fn, t);
  if (!error) error = pthread_join(thread, NULL);
  if (error) fprintf(stderr, "dictionary worker: %s\n", strerror(error));
  return !error;
}
int vm_dictionary_ownership_test(void) {
  const char *phase = "allocate result and weak links";
  lifetime t = {0}; t.result = calloc(1, sizeof(*t.result));
  t.weak = GC_malloc_atomic_uncollectable(4 * sizeof(*t.weak));
  if (!t.result || !t.weak) goto fail;
  memset(t.weak, 0, 4 * sizeof(*t.weak)); GC_allow_register_threads();
  phase = "create dictionary and register weak links";
  if (!worker(create, &t) || !t.ok) goto fail;
  GC_gcollect();
  phase = "verify retained dictionary and methods";
  if (!worker(verify, &t) || !t.ok) goto fail;
  phase = "release result";
  if (!worker(release, &t)) goto fail;
  phase = "check weak links after release";
  int alive = 1;
  for (int i = 0; i < 8 && alive; ++i) {
    GC_gcollect(); if (!worker(check, &t)) goto fail; alive = t.ok;
  }
  if (alive) {
    fprintf(stderr, "still reachable:%s%s%s%s\n", alive & 1 ? " dictionary" : "",
            alive & 2 ? " program" : "", alive & 4 ? " method" : "", alive & 8 ? " child" : "");
    goto fail;
  }
  for (int i = 0; i < 4; ++i) GC_unregister_disappearing_link(&t.weak[i]);
  GC_free(t.weak); free(t.result); return 0;
fail:
  fprintf(stderr, "dictionary GC check: %s\n", phase);
  if (t.weak) {
    for (int i = 0; i < 4; ++i) GC_unregister_disappearing_link(&t.weak[i]);
    GC_free(t.weak);
  }
  if (t.result) { mdk_vm_result_destroy(t.result); free(t.result); }
  return 1;
}

static int witness_at_join(void) {
  object o = fixture();
  mdk_vm_fault fault = {0};
  const char *phase = "load";
  mdk_vm_limits limits = {100, 32, 1000};
  mdk_vm_result foreign = {0}, result = {0};
  mdk_vm_program *first = mdk_vm_load(o.data, o.n, &fault);
  mdk_vm_program *second = mdk_vm_load(o.data, o.n, &fault);
  int ok = 0;
  if (!first || !second) goto done;
  mdk_vm_word local = mdk_vm_closure_new(first, 5, NULL);
  mdk_vm_word other = mdk_vm_closure_new(second, 5, NULL);
  mdk_vm_word foreign_child = 0, child = 0;
  mdk_vm_word args[2] = {1, 0};
  phase = "construct foreign witness";
  if (!local || !other || !mdk_vm_apply(other, args, 2, limits, &foreign, &fault) ||
      !mdk_vm_dictionary_field(second, foreign.value, 0, 0, &foreign_child) ||
      !mdk_vm_dictionary(second, foreign_child)) goto done;
  phase = "pass foreign witness";
  args[0] = 3;
  args[1] = foreign_child;
  if (!mdk_vm_apply(local, args, 2, limits, &result, &fault) ||
      !mdk_vm_dictionary_field(first, result.value, 0, 0, &child) || child != foreign_child) goto done;
  mdk_vm_result_destroy(&result);
  phase = "pass null witness";
  args[1] = 0;
  if (!mdk_vm_apply(local, args, 2, limits, &result, &fault) ||
      !mdk_vm_dictionary_field(first, result.value, 0, 0, &child) || child != 0) goto done;
  mdk_vm_result_destroy(&result);
  phase = "reject tuple witnesses";
  for (int i = 0; i < 256; ++i) {
    mdk_vm_word field = 1;
    mdk_vm_word tuple = mdk_vm_make_cell(MDK_TUPLE_TAG, 1, &field);
    if (!tuple || mdk_vm_dictionary(first, tuple)) goto done;
  }
  phase = "reject integer witness";
  args[1] = 85;
  ok = !mdk_vm_apply(local, args, 2, limits, &result, &fault) && fault.reason &&
       !strcmp(fault.reason, "invalid dictionary witness") && fault.function == 5 && fault.offset == 29;
done:
  mdk_vm_result_destroy(&result);
  mdk_vm_result_destroy(&foreign);
  mdk_vm_program_destroy(second);
  mdk_vm_program_destroy(first);
  if (!ok) fprintf(stderr, "dictionary branch failed to %s (%s at %u:%zu)\n", phase,
                   fault.reason ? fault.reason : "unexpected value", fault.function, fault.offset);
  return ok;
}

int vm_dictionary_tests(void) {
  object o = fixture();
  o.data[o.method] = 1;
  if (!refused(&o, "dictionary method is not a bytecode function")) goto fail;
  o = fixture(); o.data[o.method] = 3;
  if (!refused(&o, "dictionary method is not a bytecode function")) goto fail;
  o = fixture(); o.data[o.captures] = 1;
  if (!refused(&o, "dictionary method needs a closed receiver function")) goto fail;
  o = fixture(); o.data[o.witness_count] = 1;
  if (!refused(&o, "dictionary witness count disagrees with template")) goto fail;
  o = fixture(); o.data[o.make_ref] = 0;
  if (!refused(&o, "reference is not a dictionary template")) goto fail;
  if (mdk_vm_dictionary_hash((const unsigned char *)"sub", 3) != 193506191 || !witness_at_join()) goto fail;
  return 0;
fail:
  fprintf(stderr, "VM dictionary regression failed\n");
  return 1;
}

/* Expected to terminate through the native E-DISPATCH-NO-IMPL panic. */
int vm_dictionary_null(void) {
  object o = {{'M', 'D', 'K', 'B'}, 4, 0, 0, 0, 0};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  name(&o, "m", 1); o.data[o.n++] = 0; word(&o, 0); word(&o, 0); word(&o, 0); word(&o, 1);
  const unsigned char code[] = {MDK_BC_NULL_DICT, MDK_BC_DICT_SLOT, 0, 0, 0, 0, MDK_BC_RETURN};
  function(&o, 'e', 0, code, sizeof(code));
  word(&o, 1); o.data[o.n++] = 0; o.data[o.n++] = 0;
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(o.data, o.n, &fault);
  if (!program) return 1;
  mdk_vm_result result = {0};
  int ok = mdk_vm_run(program, 0, (mdk_vm_limits){100, 32, 1000}, &result, &fault);
  if (ok) mdk_vm_result_destroy(&result);
  mdk_vm_program_destroy(program);
  return 1;
}
