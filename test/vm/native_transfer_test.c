#define GC_THREADS
#include "vm/native.h"
#include "vm/package.h"
#include "vm/apply.h"
#include "vm/value.h"
#include <gc.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;

extern long long __mdk_apply(long long, long long, const long long *);
static mdk_vm_limits limits = {4096, 64, 20000000};
static void answer(mdk_vm_native_result *out, mdk_vm_word value) {
  *out = (mdk_vm_native_result){.kind = MDK_VM_NATIVE_VALUE, .value = value};
}
static void bounce(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  if (args[0] == 1) { answer(out, 85); return; }
  mdk_vm_word *cell = mdk_vm_cell(self, MDK_VM_NATIVE_CAPTURE_START + 1);
  mdk_vm_word next[] = {self, args[0] - 2};
  mdk_vm_native_transfer(out, cell[MDK_VM_NATIVE_CAPTURE_START], 2, next);
  if ((args[0] & 8191) == 1) GC_gcollect();
}
static void first(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)self; answer(out, args[0]);
}
static void captured(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)args;
  answer(out, mdk_vm_cell(self, MDK_VM_NATIVE_CAPTURE_START + 1)[MDK_VM_NATIVE_CAPTURE_START]);
}
static void pair(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)self; answer(out, mdk_vm_make_cell(MDK_TUPLE_TAG, 2, args));
}
static void wide(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)self;
  mdk_vm_word ends[] = {args[0], args[64]};
  answer(out, mdk_vm_make_cell(MDK_TUPLE_TAG, 2, ends));
}
static void invalid(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)self;
  *out = (mdk_vm_native_result){MDK_VM_NATIVE_TRANSFER, 1, 1, (mdk_vm_word *)args};
}
static void transfer_buffer(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  mdk_vm_word target = mdk_vm_cell(self, MDK_VM_NATIVE_CAPTURE_START + 1)[MDK_VM_NATIVE_CAPTURE_START];
  *out = (mdk_vm_native_result){MDK_VM_NATIVE_TRANSFER, target, 1, (mdk_vm_word *)(uintptr_t)args[0]};
}
static void transfer_from_parent(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  mdk_vm_word target = mdk_vm_cell(self, MDK_VM_NATIVE_CAPTURE_START + 1)[MDK_VM_NATIVE_CAPTURE_START];
  mdk_vm_word buffer = (mdk_vm_word)(uintptr_t)GC_base((void *)args);
  mdk_vm_result result = {0}; mdk_vm_fault fault;
  int ok = mdk_vm_apply(target, &buffer, 1, limits, &result, &fault);
  mdk_vm_result_destroy(&result);
  answer(out, !ok && fault.reason && !strcmp(fault.reason, "invalid native VM transfer") ? 85 : 1);
}
static void missing_site(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)self; (void)args;
  *out = (mdk_vm_native_result){MDK_VM_NATIVE_TRANSFER_AT, 1, 0, NULL};
}
static void transfer_capture(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  mdk_vm_word *cell = mdk_vm_cell(self, MDK_VM_NATIVE_CAPTURE_START + 1);
  mdk_vm_native_transfer(out, cell[MDK_VM_NATIVE_CAPTURE_START], 1, args);
}
static void zero_cycle(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)args; mdk_vm_native_transfer(out, self, 0, NULL);
}
static void transfer_zero(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)args;
  mdk_vm_word target = mdk_vm_cell(self, MDK_VM_NATIVE_CAPTURE_START + 1)[MDK_VM_NATIVE_CAPTURE_START];
  /* A located transfer owns its site word even when it has no arguments. */
  mdk_vm_native_transfer_at(out, target, 0, NULL, 1);
}
static void nested(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  mdk_vm_word target = mdk_vm_cell(self, MDK_VM_NATIVE_CAPTURE_START + 1)[MDK_VM_NATIVE_CAPTURE_START];
  mdk_vm_result result = {0}; mdk_vm_fault fault;
  int ok = mdk_vm_apply(target, args, 1, (mdk_vm_limits){4096, 64, 0}, &result, &fault);
  mdk_vm_result_destroy(&result);
  answer(out, !ok && fault.reason && strstr(fault.reason, "limit") ? 85 : 1);
}
static int call(mdk_vm_word closure, const mdk_vm_word *args, uint32_t count,
                 mdk_vm_limits budget, mdk_vm_result *out) {
  mdk_vm_fault fault;
  int ok = mdk_vm_apply(closure, args, count, budget, out, &fault);
  if (!ok) fprintf(stderr, "unexpected: %s\n", fault.reason);
  return ok;
}
static int refuses(mdk_vm_word closure, const mdk_vm_word *args, uint32_t count,
                    mdk_vm_limits budget, const char *reason) {
  mdk_vm_result out = {0}; mdk_vm_fault fault;
  int ok = mdk_vm_apply(closure, args, count, budget, &out, &fault);
  mdk_vm_result_destroy(&out);
  return !ok && fault.reason && strstr(fault.reason, reason);
}
static int tuple(mdk_vm_word value, mdk_vm_word a, mdk_vm_word b) {
  mdk_vm_word *cell = mdk_vm_cell(value, 3);
  return cell && cell[0] == MDK_TUPLE_TAG && cell[1] == a && cell[2] == b;
}
typedef struct { mdk_vm_word closure; int ok; } small_stack;
static void *run_small(void *arg) {
  small_stack *test = arg;
  struct GC_stack_base base;
  if (GC_get_stack_base(&base) != GC_SUCCESS) return NULL;
  int registered = GC_register_my_thread(&base);
  if (registered != GC_SUCCESS && registered != GC_DUPLICATE) return NULL;
  mdk_vm_word count = 2000001;
  mdk_vm_result out = {0};
  test->ok = call(test->closure, &count, 1, limits, &out) && out.value == 85 &&
    out.peak_frames <= 2 && out.peak_words < 32;
  mdk_vm_result_destroy(&out);
  if (registered == GC_SUCCESS) GC_unregister_my_thread();
  return NULL;
}
#define CHECK(c, name) do { if (!(c)) { fprintf(stderr, "%s\n", name); return 1; } } while (0)
int mdk_program_main(int argc, char **argv) {
  if (argc != 3) return 64;
  FILE *file = fopen(argv[1], "rb");
  CHECK(file && !fseek(file, 0, SEEK_END), "open");
  long length = ftell(file);
  CHECK(length >= 0 && !fseek(file, 0, SEEK_SET), "length");
  unsigned char *bytes = malloc((size_t)length + 1);
  CHECK(bytes && fread(bytes, 1, (size_t)length, file) == (size_t)length, "read");
  fclose(file);
  mdk_vm_fault fault;
  mdk_vm_session *session = mdk_vm_session_open(NULL, &fault);
  CHECK(session, "session open");
  mdk_vm_program *program = mdk_vm_session_load(session, bytes, (size_t)length, NULL, 0, &fault);
  mdk_vm_program *next = mdk_vm_session_load(session, bytes, (size_t)length, NULL, 0, &fault);
  mdk_vm_session *separate = mdk_vm_session_open(NULL, &fault);
  CHECK(separate, "second session open");
  mdk_vm_program *unrelated = mdk_vm_session_load(separate, bytes, (size_t)length, NULL, 0, &fault);
  mdk_vm_session_close(separate);
  mdk_vm_session_close(session);
  mdk_vm_program *foreign = mdk_vm_load(bytes, (size_t)length, &fault);
  free(bytes);
  CHECK(program && foreign && next && unrelated, "load");
  CHECK(mdk_vm_initialize(program, limits, &fault) && mdk_vm_initialize(foreign, limits, &fault), "init");
  mdk_vm_result root = {0}, out = {0};
  CHECK(mdk_vm_run(program, (uint32_t)strtoul(argv[2], NULL, 10), limits, &root, &fault), "entry");
  /* The native half belongs to the later input, the bytecode half to the
     earlier one. Both remain callable after all host handles are dropped. */
  mdk_vm_word bridge = mdk_vm_native_new(next, 1, bounce, 1, &root.value);
  mdk_vm_program_destroy(next);
  mdk_vm_program_destroy(program);
  mdk_vm_result_destroy(&root);
  GC_gcollect();
  GC_allow_register_threads();
  pthread_attr_t attr; pthread_t thread;
  CHECK(!pthread_attr_init(&attr) && !pthread_attr_setstacksize(&attr, 256 * 1024), "thread attrs");
  small_stack test = {bridge, 0};
  int created = pthread_create(&thread, &attr, run_small, &test);
  pthread_attr_destroy(&attr);
  CHECK(!created && !pthread_join(thread, NULL) && test.ok, "million alternating transfers");
  mdk_vm_word args[65]; for (int i = 0; i < 65; ++i) args[i] = i * 2 + 1;
  mdk_vm_word f = mdk_vm_native_new(program, 2, pair, 0, NULL);
  CHECK(call(f, args + 1, 1, limits, &out), "partial");
  mdk_vm_word pap = out.value;
  mdk_vm_result_destroy(&out);
  CHECK(call(pap, args + 2, 1, limits, &out) && tuple(out.value, 3, 5), "PAP ordering");
  mdk_vm_result_destroy(&out);
  f = mdk_vm_native_new(program, 1, captured, 1, &pap);
  CHECK(call(f, args + 1, 2, limits, &out) && tuple(out.value, 3, 5), "surplus after native value");
  mdk_vm_result_destroy(&out);
  f = mdk_vm_native_new(program, 1, transfer_capture, 1, &pap);
  CHECK(call(f, args + 2, 1, limits, &out) && tuple(out.value, 3, 5), "transfer to PAP");
  mdk_vm_result_destroy(&out);
  f = mdk_vm_native_new(program, 65, wide, 0, NULL);
  CHECK(call(f, args, 65, limits, &out) && tuple(out.value, 1, 129), "wide vector");
  mdk_vm_result_destroy(&out);
  f = mdk_vm_native_new(program, 0, captured, 1, &pap);
  CHECK(call(f, NULL, 0, limits, &out) && out.value == pap, "zero arity");
  mdk_vm_result_destroy(&out);
  CHECK(tuple(__mdk_apply(f, 1, args + 2), 3, 5), "public draining vector");
  f = mdk_vm_native_new(program, 1, invalid, 0, NULL);
  CHECK(refuses(f, args, 1, limits, "invalid native VM transfer"), "borrowed transfer rejected");
  mdk_vm_word identity = mdk_vm_native_new(program, 1, first, 0, NULL);
  mdk_vm_word buffer_transfer = mdk_vm_native_new(program, 1, transfer_buffer, 1, &identity);
  mdk_vm_word *owned = GC_malloc_uncollectable(sizeof(*owned));
  CHECK(owned, "owned buffer allocation");
  *owned = 85;
  mdk_vm_word address = (mdk_vm_word)(uintptr_t)owned;
  CHECK(call(buffer_transfer, &address, 1, limits, &out) && out.value == 85, "owned uncollectable vector");
  mdk_vm_result_destroy(&out);
  GC_free(owned);
  f = mdk_vm_native_new(program, 1, transfer_from_parent, 1, &buffer_transfer);
  CHECK(call(f, args, 1, limits, &out) && out.value == 85, "suspended parent keeps its word buffer");
  mdk_vm_result_destroy(&out);
  f = mdk_vm_native_new(program, 0, missing_site, 0, NULL);
  CHECK(refuses(f, NULL, 0, limits, "invalid native VM transfer"), "located transfer requires its site word");
  f = mdk_vm_native_new(unrelated, 1, first, 0, NULL);
  f = mdk_vm_native_new(program, 1, transfer_capture, 1, &f);
  CHECK(refuses(f, args, 1, limits, "local VM callable"), "unrelated session rejected");
  f = mdk_vm_native_new(next, 2, pair, 0, NULL);
  f = mdk_vm_native_new(program, 1, transfer_capture, 1, &f);
  CHECK(call(f, args + 1, 2, limits, &out) && tuple(out.value, 3, 5), "cross-input partial and surplus");
  mdk_vm_result_destroy(&out);
  f = mdk_vm_native_new(foreign, 1, first, 0, NULL);
  f = mdk_vm_native_new(program, 1, transfer_capture, 1, &f);
  CHECK(refuses(f, args, 1, limits, "local VM callable"), "foreign owner rejected");
  f = mdk_vm_native_new(program, 1, first, 0, NULL);
  CHECK(refuses(f, args, 2, limits, "local VM callable"), "noncallable surplus rejected");
  f = mdk_vm_native_new(program, 0, zero_cycle, 0, NULL);
  CHECK(refuses(f, NULL, 0, (mdk_vm_limits){4096,64,100}, "instruction limit"), "zero arity cycle quota");
  f = mdk_vm_native_new(program, 1, first, 0, NULL);
  f = mdk_vm_native_new(program, 0, captured, 1, &f);
  f = mdk_vm_native_new(program, 1, transfer_zero, 1, &f);
  CHECK(call(f, args + 1, 2, limits, &out) && out.value == 5, "surplus survives native transfer");
  mdk_vm_result_destroy(&out);
  mdk_vm_word many = 200001;
  CHECK(refuses(bridge, &many, 1, (mdk_vm_limits){4096,64,100}, "instruction limit"), "tail instruction quota");
  f = mdk_vm_native_new(program, 1, nested, 1, &bridge);
  CHECK(call(f, &many, 1, (mdk_vm_limits){4096,64,100}, &out) && out.value == 85 && out.steps == 100, "nested instruction quota");
  mdk_vm_result_destroy(&out);
  CHECK(call(f, &many, 1, (mdk_vm_limits){4096,1,0}, &out) && out.value == 85, "nested frame quota");
  mdk_vm_result_destroy(&out);
  CHECK(call(f, &many, 1, (mdk_vm_limits){3,64,0}, &out) && out.value == 85, "nested word quota");
  mdk_vm_result_destroy(&out);
  CHECK(call(bridge, args, 1, limits, &out) && out.value == 85, "quota restored after failure");
  mdk_vm_result_destroy(&out);
  mdk_vm_result_destroy(&root);
  mdk_vm_program_destroy(unrelated);
  mdk_vm_program_destroy(foreign);
  puts("native VM transfers passed");
  return 0;
}
