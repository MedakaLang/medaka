#ifndef GC_THREADS
#define GC_THREADS
#endif
#include "medaka_abi.h"
#include "vm/apply.h"
#include "vm/opcodes.h"
#include "vm/package.h"
#include "vm/value.h"
#include "vm/vm.h"
#include <gc.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern mdk_vm_word __mdk_apply(mdk_vm_word, mdk_vm_word, const mdk_vm_word *);

typedef struct { unsigned char data[1024]; size_t n; } object;
static void word(object *o, uint32_t v) {
  for (unsigned i = 0; i < 4; ++i) o->data[o->n++] = (unsigned char)(v >> (8 * i));
}
static void function_layout(object *o, char name, unsigned arity, unsigned slots,
                            unsigned captures, const unsigned char *code, size_t n) {
  word(o, 1); o->data[o->n++] = (unsigned char)name;
  word(o, arity); word(o, slots); word(o, captures); word(o, (uint32_t)n);
  memcpy(o->data + o->n, code, n); o->n += n;
}
static void function(object *o, char name, unsigned arity, const unsigned char *code, size_t n) {
  function_layout(o, name, arity, arity, 0, code, n);
}
static object make_object(unsigned constant) {
  object o = {{'M', 'D', 'K', 'B'}, 4};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  word(&o, 1); o.data[o.n++] = 'm'; o.data[o.n++] = 0; word(&o, 0);
  word(&o, 1); o.data[o.n++] = 0; o.data[o.n++] = 0; word(&o, constant); word(&o, 0);
  word(&o, 2); o.data[o.n++] = 0; word(&o, 1); o.data[o.n++] = 0; word(&o, 2);
  word(&o, 10);
  const unsigned char entry[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char tuple[] = {MDK_BC_LOAD_SLOT, 0, 0, 0, 0,
    MDK_BC_LOAD_SLOT, 1, 0, 0, 0, MDK_BC_LOAD_SLOT, 2, 0, 0, 0,
    MDK_BC_TUPLE, 3, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char self[] = {MDK_BC_CLOSURE, 1, 0, 0, 0, 0, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char factory[] = {MDK_BC_CLOSURE, 0, 0, 0, 0, 0, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char wide[] = {MDK_BC_LOAD_SLOT, 0, 0, 0, 0,
    MDK_BC_LOAD_SLOT, 32, 0, 0, 0, MDK_BC_TUPLE, 2, 0, 0, 0, MDK_BC_RETURN};
  function(&o, 'e', 0, entry, sizeof(entry));
  function(&o, 't', 3, tuple, sizeof(tuple));
  function(&o, 's', 0, self, sizeof(self));
  function(&o, 'v', 0, entry, sizeof(entry));
  function(&o, 'f', 0, factory, sizeof(factory));
  function(&o, 'w', 33, wide, sizeof(wide));
  const unsigned char next[] = {MDK_BC_LOAD_CAPTURE, 0, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char identity[] = {MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_RETURN};
  function_layout(&o, 'n', 0, 2, 1, next, sizeof(next));
  function(&o, 'i', 1, identity, sizeof(identity));
  const unsigned char both[] = {
    MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_CALL_DYNAMIC, 0, 0, 0, 0,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_TUPLE, 2, 0, 0, 0, MDK_BC_RETURN
  };
  const unsigned char located[] = {
    MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_CALL_DYNAMIC_AT, 0, 0, 0, 0, 1, 0, 0, 0,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_TUPLE, 2, 0, 0, 0, MDK_BC_RETURN
  };
  if (constant & 1) function(&o, 'b', 1, located, sizeof(located));
  else function(&o, 'b', 1, both, sizeof(both));
  function_layout(&o, 'c', 0, 0, 16, next, sizeof(next));
  word(&o, 2); o.data[o.n++] = 0; o.data[o.n++] = 1;
  word(&o, 1); o.data[o.n++] = 'm';
  word(&o, 1); word(&o, 4); word(&o, 1); word(&o, 8);
  o.data[o.n++] = 0;
  return o;
}

static int apply_error(mdk_vm_word target, const mdk_vm_word *args, uint32_t count,
                       mdk_vm_limits limits, const char *reason) {
  mdk_vm_result result = {0}; mdk_vm_fault fault;
  int ok = mdk_vm_apply(target, args, count, limits, &result, &fault);
  if (ok) { mdk_vm_result_destroy(&result); return 0; }
  return fault.reason && !strcmp(fault.reason, reason);
}

static int integer_argument_call(void) {
  object o = {{'M','D','K','B'}, 4};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  word(&o, 1); o.data[o.n++] = 'm'; o.data[o.n++] = 0; word(&o, 0);
  word(&o, 1); o.data[o.n++] = 0; o.data[o.n++] = 0; word(&o, 42); word(&o, 0);
  word(&o, 2); o.data[o.n++] = 0; word(&o, 1); o.data[o.n++] = 0; word(&o, 2);
  const unsigned char entry[] = {
    MDK_BC_CONST, 0,0,0,0, MDK_BC_CALL_EXACT, 0,0,0,0, 1,0,0,0, MDK_BC_RETURN
  };
  const unsigned char add[] = {
    MDK_BC_LOAD_SLOT, 0,0,0,0, MDK_BC_CONST, 0,0,0,0,
    MDK_BC_ADD_CHECKED, MDK_BC_KIND_INT,0,0,0, 0,0,0,0,
    MDK_BC_CALL_EXACT, 1,0,0,0, 1,0,0,0, MDK_BC_RETURN
  };
  const unsigned char identity[] = {MDK_BC_LOAD_SLOT, 0,0,0,0, MDK_BC_RETURN};
  word(&o, 3);
  function(&o, 'e', 0, entry, sizeof(entry));
  function(&o, 'a', 1, add, sizeof(add));
  function(&o, 'i', 1, identity, sizeof(identity));
  word(&o, 1); o.data[o.n++] = 0; o.data[o.n++] = 0;
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(o.data, o.n, &fault);
  if (!program) return 0;
  mdk_vm_result result = {0};
  int ok = mdk_vm_run(program, 0, (mdk_vm_limits){6,3,10}, &result, &fault) &&
    result.value == 169 && result.steps == 10 && result.peak_words == 6 && result.peak_frames == 3;
  mdk_vm_result_destroy(&result);
  const struct { mdk_vm_limits limits; uint32_t function, offset; int stack; } cases[] = {
    {{4,3,10}, 1,5,1}, {{6,2,10}, 1,19,1},
    {{6,3,4}, 1,10,0}, {{6,3,5}, 1,19,0}, {{6,3,6}, 2,0,0},
  };
  for (size_t i = 0; ok && i < sizeof(cases) / sizeof(cases[0]); ++i) {
    ok = !mdk_vm_run(program, 0, cases[i].limits, &result, &fault) &&
      fault.function == cases[i].function && fault.offset == cases[i].offset &&
      fault.stack_limit == cases[i].stack && fault.reason &&
      !strcmp(fault.reason, cases[i].stack ? "VM stack limit reached" : "VM instruction limit reached");
    mdk_vm_result_destroy(&result);
  }
  mdk_vm_program_destroy(program);
  return ok;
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
  object o = make_object(42); mdk_vm_fault fault;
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

static void **argument_buffer_weak;
static int vector_args_ok;

/* These C vectors consume their arguments before returning another callable. */
static mdk_vm_word return_capture(mdk_vm_word cw, const mdk_vm_word *args) {
  mdk_vm_word *cell = (mdk_vm_word *)(uintptr_t)cw;
  GC_gcollect();
  if (cell[0] && args[0] != cell[MDK_CLOSURE_CAPTURE_START + 1]) vector_args_ok = 0;
  if (argument_buffer_weak && cell[MDK_CLOSURE_CAPTURE_START + 1] == 999) {
    argument_buffer_weak[0] = GC_base((void *)args);
    if (!argument_buffer_weak[0] ||
        GC_general_register_disappearing_link(argument_buffer_weak,
          argument_buffer_weak[0]) != GC_SUCCESS) vector_args_ok = 0;
  } else if (argument_buffer_weak && !argument_buffer_weak[0]) vector_args_ok = 0;
  return cell[MDK_CLOSURE_CAPTURE_START];
}

static mdk_vm_word native_return(unsigned arity, mdk_vm_word target, mdk_vm_word first) {
  mdk_vm_word *cell = GC_malloc((MDK_CLOSURE_CAPTURE_START + 2) * sizeof(*cell));
  cell[0] = arity;
  cell[MDK_CLOSURE_CODE_SLOT] = 0;
  cell[MDK_CLOSURE_VECTOR_SLOT] = (mdk_vm_word)(uintptr_t)return_capture;
  cell[MDK_CLOSURE_CAPTURE_START] = target;
  cell[MDK_CLOSURE_CAPTURE_START + 1] = first;
  return (mdk_vm_word)(uintptr_t)cell;
}

static int native_argument_order(mdk_vm_word original, mdk_vm_word wide) {
  vector_args_ok = 1;
  const mdk_vm_word prefix[] = {3, 5};
  mdk_vm_word pap = mdk_vm_pap(original, 2, prefix);
  mdk_vm_word factory = native_return(1, pap, 99);
  mdk_vm_word outer = __mdk_apply(factory, 0, NULL);
  const mdk_vm_word args[] = {99, 7};
  mdk_vm_word result = __mdk_apply(outer, 2, args);
  mdk_vm_word *tuple = mdk_vm_cell(result, 4);
  if (!tuple || tuple[0] != MDK_TUPLE_TAG || tuple[1] != 3 ||
      tuple[2] != 5 || tuple[3] != 7) return 0;
  /* The second flatten reuses a stack buffer whose residual argument starts
     inside the destination prefix. Copying that prefix first loses the 7. */
  mdk_vm_word chain = native_return(32, wide, 3);
  chain = native_return(2, chain, 999);
  const mdk_vm_word saved = 999;
  outer = mdk_vm_pap(chain, 1, &saved);
  mdk_vm_word many[66];
  for (int i = 0; i < 66; ++i) many[i] = 2 * i + 1;
  argument_buffer_weak = GC_malloc_atomic_uncollectable(sizeof(*argument_buffer_weak));
  argument_buffer_weak[0] = NULL;
  result = __mdk_apply(outer, 66, many);
  GC_unregister_disappearing_link(argument_buffer_weak);
  GC_free(argument_buffer_weak);
  argument_buffer_weak = NULL;
  tuple = mdk_vm_cell(result, 3);
  return vector_args_ok && tuple && tuple[0] == MDK_TUPLE_TAG && tuple[1] == 67 && tuple[2] == 131;
}

typedef struct { mdk_vm_word closure; int ok; } native_chain;
static void *apply_native_chain(void *arg) {
  native_chain *test = arg;
  int registered = register_worker();
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) return NULL;
  const mdk_vm_word value = 85;
  test->ok = __mdk_apply(test->closure, 1, &value) == value;
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}

static int native_chain_depth(mdk_vm_program *program) {
  native_chain test = {mdk_vm_closure_new(program, 7, NULL), 0};
  for (int i = 0; i < 10000; ++i)
    test.closure = mdk_vm_closure_new(program, 6, &test.closure);
  pthread_attr_t attr;
  if (pthread_attr_init(&attr)) return 0;
  if (pthread_attr_setstacksize(&attr, 256 * 1024)) {
    pthread_attr_destroy(&attr); return 0;
  }
  GC_allow_register_threads();
  pthread_t thread;
  int created = pthread_create(&thread, &attr, apply_native_chain, &test);
  pthread_attr_destroy(&attr);
  return !created && pthread_join(thread, NULL) == 0 && test.ok;
}

/* The second module reads the first input's scalar and calls its saved
   closure through ordinary global imports. */
static object importing_object(void) {
  object o = {{'M', 'D', 'K', 'B'}, 4};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  word(&o, 1); o.data[o.n++] = 'n'; o.data[o.n++] = 0; word(&o, 0);
  word(&o, 0); word(&o, 2);
  for (unsigned i = 0; i < 2; ++i) {
    o.data[o.n++] = 7; word(&o, 1); o.data[o.n++] = 'm';
    word(&o, 1); o.data[o.n++] = i ? 'x' : 'f';
  }
  word(&o, 1);
  const unsigned char code[] = {MDK_BC_GLOBAL_GET, 0, 0, 0, 0, MDK_BC_CALL_DYNAMIC, 0, 0, 0, 0,
    MDK_BC_GLOBAL_GET, 1, 0, 0, 0, MDK_BC_TUPLE, 2, 0, 0, 0, MDK_BC_RETURN};
  function(&o, 'e', 0, code, sizeof(code));
  word(&o, 1); o.data[o.n++] = 0; o.data[o.n++] = 0;
  return o;
}

static int frozen_input_imports(mdk_vm_session *session, const mdk_vm_program *earlier,
                                mdk_vm_word saved, mdk_vm_limits limits) {
  object input = importing_object();
  mdk_vm_fault fault = {0};
  mdk_vm_input_binding bindings[] = {{earlier, "m", "f", saved}, {earlier, "m", "x", 43}};
  if (mdk_vm_session_load(session, input.data, input.n, bindings, 1, &fault) ||
      !fault.reason || !strstr(fault.reason, "unresolved session global: m.x")) return 0;
  mdk_vm_session *other = mdk_vm_session_open(NULL, &fault);
  if (!other) return 0;
  mdk_vm_program *foreign = mdk_vm_session_load(other, input.data, input.n, bindings, 2, &fault);
  mdk_vm_session_close(other);
  if (foreign || !fault.reason || strcmp(fault.reason, "invalid session input binding")) return 0;
  bindings[1].module = "n";
  if (mdk_vm_session_load(session, input.data, input.n, bindings, 2, &fault) ||
      !fault.reason || strcmp(fault.reason, "invalid session input binding")) return 0;
  bindings[1].module = "m";
  bindings[1].name = "f";
  if (mdk_vm_session_load(session, input.data, input.n, bindings, 2, &fault) ||
      !fault.reason || strcmp(fault.reason, "duplicate native export identity")) return 0;
  bindings[1].name = "x";
  mdk_vm_program *linked = mdk_vm_session_load(session, input.data, input.n, bindings, 2, &fault);
  if (!linked) return 0;
  bindings[1].value = 1;
  bindings[0].value = 1;
  GC_gcollect();
  mdk_vm_result out = {0};
  int ok = mdk_vm_run(linked, 0, limits, &out, &fault);
  mdk_vm_word *pair = ok ? mdk_vm_cell(out.value, 3) : NULL;
  ok = pair && pair[0] == MDK_TUPLE_TAG && pair[1] == 23 && pair[2] == 43;
  mdk_vm_result_destroy(&out);
  mdk_vm_program_destroy(linked);
  return ok;
}

static int input_constants(void) {
  mdk_vm_fault fault = {0};
  mdk_vm_limits limits = {32, 4, 100};
  mdk_vm_session *session = mdk_vm_session_open(NULL, &fault);
  if (!session) return 0;
  object first = make_object(11);
  mdk_vm_program *earlier = mdk_vm_session_load(session, first.data, first.n, NULL, 0, &fault);
  if (!earlier) return 0;
  mdk_vm_word saved = mdk_vm_closure_new(earlier, 0, NULL);
  mdk_vm_program_destroy(earlier);
  if (!frozen_input_imports(session, earlier, saved, limits)) return 0;
  for (unsigned i = 0; i < 200; ++i) {
    object next = make_object(i);
    mdk_vm_program *later = mdk_vm_session_load(session, next.data, next.n, NULL, 0, &fault);
    if (!later) return 0;
    mdk_vm_word caller = mdk_vm_closure_new(later, 8, NULL);
    mdk_vm_program_destroy(later);
    if (!(i % 16)) GC_gcollect();
    mdk_vm_result out = {0};
    if (!mdk_vm_apply(caller, &saved, 1, limits, &out, &fault)) return 0;
    mdk_vm_word *pair = mdk_vm_cell(out.value, 3);
    int ok = pair && pair[0] == MDK_TUPLE_TAG && pair[1] == 23 && pair[2] == 2*i+1;
    mdk_vm_result_destroy(&out);
    if (!ok) return 0;
  }
  mdk_vm_session_close(session);
  mdk_vm_result value = {0};
  int ok = mdk_vm_apply(saved, NULL, 0, limits, &value, &fault) && value.value == 23;
  mdk_vm_result_destroy(&value);
  return ok;
}

static int capture_extent(mdk_vm_program *program) {
  mdk_vm_word captures[16] = {0};
  mdk_vm_word closure = mdk_vm_closure_new(program, 9, captures);
  mdk_vm_word *header = GC_malloc(MDK_VM_CAPTURE_START * sizeof(*header));
  if (!closure || !header) return 0;
  memcpy(header, (const void *)(uintptr_t)closure, MDK_VM_CAPTURE_START * sizeof(*header));
  mdk_vm_word short_closure = (mdk_vm_word)(uintptr_t)header;
  mdk_vm_callable_info info;
  return mdk_vm_callable(closure, program, &info) && info.owner == program && info.target == 9 &&
         !mdk_vm_callable(short_closure, program, &info) && !mdk_vm_callable(short_closure, NULL, &info);
}

static int saturated_capture_limits(mdk_vm_program *program) {
  mdk_vm_word captured = 85;
  mdk_vm_word closure = mdk_vm_closure_new(program, 6, &captured);
  mdk_vm_result result = {0};
  mdk_vm_fault fault;
  if (!mdk_vm_apply(closure, NULL, 0, (mdk_vm_limits){4,1,3}, &result, &fault)) return 0;
  int ok = result.value == captured && result.steps == 3 &&
           result.peak_words == 4 && result.peak_frames == 1;
  mdk_vm_result_destroy(&result);
  const struct { mdk_vm_limits limits; uint32_t function, offset; int stack; } cases[] = {
    {{2,1,3}, MDK_VM_APPLY_FRAME,0,1}, {{3,1,3}, 6,0,1},
    {{4,1,1}, 6,0,0}, {{4,1,2}, 6,5,0},
  };
  for (size_t i = 0; ok && i < sizeof(cases) / sizeof(cases[0]); ++i) {
    ok = !mdk_vm_apply(closure, NULL, 0, cases[i].limits, &result, &fault) &&
         fault.function == cases[i].function && fault.offset == cases[i].offset &&
         fault.stack_limit == cases[i].stack && fault.reason &&
         !strcmp(fault.reason, cases[i].stack ? "VM stack limit reached" : "VM instruction limit reached");
    mdk_vm_result_destroy(&result);
  }
  return ok;
}

int vm_apply_tests(void) {
  if (!integer_argument_call()) {
    fprintf(stderr, "integer argument call changed a result, stack limit or instruction location\n");
    return 1;
  }
  object o = make_object(42); mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(o.data, o.n, &fault);
  mdk_vm_result r1 = {0}, r2 = {0}, r3 = {0}, r4 = {0};
  if (!program || !capture_extent(program) || !saturated_capture_limits(program)) goto fail;
  const mdk_vm_limits limits = {256, 32, 1000};
  mdk_vm_word values[] = {3, 5, 7};
  const mdk_vm_word factory_args[] = {3, 5, 7};
  mdk_vm_word original = mdk_vm_closure_new(program, 1, NULL);
  mdk_vm_word loop = mdk_vm_closure_new(program, 2, NULL);
  mdk_vm_word scalar = mdk_vm_closure_new(program, 3, NULL);
  mdk_vm_word factory = mdk_vm_closure_new(program, 4, NULL);
  mdk_vm_word wide = mdk_vm_closure_new(program, 5, NULL);
  if (!original || !loop || !scalar || !factory || !wide) goto fail;
  if (__mdk_apply(scalar, 0, NULL) != 85) goto fail;
  if (!native_argument_order(original, wide)) {
    fprintf(stderr, "native application argument order or GC root failed\n"); goto fail;
  }
  if (!native_chain_depth(program)) {
    fprintf(stderr, "native application chain failed\n"); goto fail;
  }
  /* Native generic apply must enter the VM vector for every application shape. */
  mdk_vm_word native_exact = __mdk_apply(original, 3, values);
  GC_gcollect();
  mdk_vm_word *native_tuple = mdk_vm_cell(native_exact, 4);
  if (!native_tuple || native_tuple[0] != MDK_TUPLE_TAG || native_tuple[1] != 3 ||
      native_tuple[2] != 5 || native_tuple[3] != 7) goto fail;
  GC_reachable_here((void *)(uintptr_t)native_exact);
  mdk_vm_word vm_pap = mdk_vm_pap(original, 1, values);
  mdk_vm_word native_from_vm = __mdk_apply(vm_pap, 2, values + 1);
  native_tuple = mdk_vm_cell(native_from_vm, 4);
  if (!native_tuple || native_tuple[1] != 3 || native_tuple[2] != 5 || native_tuple[3] != 7) goto fail;
  mdk_vm_word native_pap = __mdk_apply(original, 1, values);
  mdk_vm_result native_pap_result = {0};
  if (!mdk_vm_apply(native_pap, values + 1, 2, limits, &native_pap_result, &fault)) goto fail;
  native_tuple = mdk_vm_cell(native_pap_result.value, 4);
  int native_pap_ok = native_tuple && native_tuple[1] == 3 && native_tuple[2] == 5 && native_tuple[3] == 7;
  mdk_vm_result_destroy(&native_pap_result);
  if (!native_pap_ok) goto fail;
  mdk_vm_word native_over = __mdk_apply(factory, 3, values);
  native_tuple = mdk_vm_cell(native_over, 4);
  if (!native_tuple || native_tuple[1] != 3 || native_tuple[2] != 5 || native_tuple[3] != 7) goto fail;
  mdk_vm_word wide_args[33];
  for (int i = 0; i < 33; ++i) wide_args[i] = 2 * i + 1;
  mdk_vm_word wide_pap = __mdk_apply(wide, 17, wide_args);
  mdk_vm_word wide_result = __mdk_apply(wide_pap, 16, wide_args + 17);
  native_tuple = mdk_vm_cell(wide_result, 3);
  if (!native_tuple || native_tuple[0] != MDK_TUPLE_TAG || native_tuple[1] != 1 ||
      native_tuple[2] != 65) goto fail;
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
      !apply_error(original, values, 3, (mdk_vm_limits){2, 32, 100}, "VM stack limit reached") ||
      !apply_error(factory, values, 3, (mdk_vm_limits){256, 1, 100}, "VM stack limit reached")) goto fail;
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
  if (!escaped_lifetime() || !input_constants()) goto fail;
  return 0;
fail:
  mdk_vm_result_destroy(&r1); mdk_vm_result_destroy(&r2);
  mdk_vm_result_destroy(&r3); mdk_vm_result_destroy(&r4);
  mdk_vm_program_destroy(program);
  fprintf(stderr, "VM application regression failed\n");
  return 1;
}
