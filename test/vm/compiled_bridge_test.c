#define GC_THREADS
#include "vm/exports.h"
#include "vm/closure.h"
#include "vm/value.h"
#include <gc.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern void raw_step(mdk_vm_word, const mdk_vm_word *, mdk_vm_native_result *);
extern void raw_wide(mdk_vm_word, const mdk_vm_word *, mdk_vm_native_result *);
extern mdk_vm_word ordinary_step(mdk_vm_word, mdk_vm_word);
static unsigned long steps;
static void counted_step(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  ++steps;
  raw_step(self, args, out);
  if ((steps & 8191) == 0) GC_gcollect();
}
static mdk_vm_word function(mdk_vm_program *program, const char *name) {
  size_t length = strlen(name);
  for (uint32_t i = 0; i < program->function_count; ++i)
    if (program->functions[i].name_size == length &&
        !memcmp(program->functions[i].name, name, length)) return mdk_vm_closure_new(program, i, NULL);
  return 0;
}
typedef struct { mdk_vm_program *program; uint32_t entry; int ok; } small_run;
static void *run_small(void *arg) {
  small_run *run = arg;
  struct GC_stack_base base;
  if (GC_get_stack_base(&base) != GC_SUCCESS) return NULL;
  int registered = GC_register_my_thread(&base);
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) return NULL;
  mdk_vm_result result = {0}; mdk_vm_fault fault;
  run->ok = mdk_vm_run(run->program, run->entry, (mdk_vm_limits){4096, 64, 40000000}, &result, &fault);
  if (!run->ok) fprintf(stderr, "run: %s\n", fault.reason);
  run->ok = run->ok && result.value == 85 && result.peak_frames < 4 && result.peak_words < 40;
  mdk_vm_result_destroy(&result);
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}
#define CHECK(c, name) do { if (!(c)) { fprintf(stderr, "%s\n", name); return 1; } } while (0)
int mdk_program_main(int argc, char **argv) {
  if (argc != 7) return 64;
  FILE *file = fopen(argv[1], "rb");
  CHECK(file && !fseek(file, 0, SEEK_END), "open");
  long length = ftell(file);
  CHECK(length >= 0 && !fseek(file, 0, SEEK_SET), "length");
  unsigned char *bytes = malloc((size_t)length + 1);
  CHECK(bytes && fread(bytes, 1, (size_t)length, file) == (size_t)length, "read");
  fclose(file);
  const mdk_vm_native_export exports[] = {
    {"sample", argv[3], 2, counted_step}, {"sample", argv[4], 34, raw_wide}
  };
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load_with_exports(bytes, (size_t)length, exports, 2, &fault);
  free(bytes);
  CHECK(program, "load");
  CHECK(mdk_vm_initialize(program, (mdk_vm_limits){4096,64,1000}, &fault), "initialize");
  mdk_vm_word identity = function(program, argv[6]);
  CHECK(identity && function(program, argv[5]), "VM callbacks");
  CHECK(ordinary_step(identity, 1) == 85 && ordinary_step(identity, 5) == 3,
        "ordinary native entry retains value semantics");
  GC_allow_register_threads();
  pthread_attr_t attr; pthread_t thread;
  CHECK(!pthread_attr_init(&attr) && !pthread_attr_setstacksize(&attr, 256 * 1024), "thread attrs");
  small_run run = {program, (uint32_t)strtoul(argv[2], NULL, 10), 0};
  int created = pthread_create(&thread, &attr, run_small, &run);
  pthread_attr_destroy(&attr);
  CHECK(!created && !pthread_join(thread, NULL) && run.ok, "compiled tail transfers on small C stack");
  CHECK(steps == 1000001, "compiled bridge call count");
  mdk_vm_word wide = 0, step = 0;
  for (uint32_t i = 0; i < program->reference_count; ++i) {
    mdk_vm_word candidate = program->references[i].native;
    const mdk_vm_program *owner; uint32_t arity; mdk_vm_native_fn entry;
    if (candidate && mdk_vm_native_target(candidate, &owner, &arity, &entry)) {
      if (entry == raw_wide) wide = candidate;
      if (entry == counted_step) step = candidate;
    }
  }
  CHECK(wide && step, "linked bridge closures");
  mdk_vm_word arguments[34]; arguments[0] = identity;
  for (int i = 0; i < 33; ++i) arguments[i + 1] = 2 * i + 1;
  mdk_vm_program_destroy(program);
  GC_gcollect();
  mdk_vm_result result = {0};
  CHECK(mdk_vm_apply(wide, arguments, 34, (mdk_vm_limits){4096,64,1000}, &result, &fault)
    && result.value == 65, "compiled wide vector after owner release");
  mdk_vm_result_destroy(&result);
  mdk_vm_word small[] = {identity, 5};
  CHECK(mdk_vm_apply(step, small, 2, (mdk_vm_limits){4096,64,1000}, &result, &fault)
    && result.value == 3, "compiled transfer argument evaluation");
  mdk_vm_result_destroy(&result);
  puts("compiled native VM bridges passed");
  return 0;
}
