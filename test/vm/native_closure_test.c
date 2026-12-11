#include "vm/exports.h"
#include "vm/apply.h"
#include "vm/value.h"
#include "medaka_runtime.h"
#include <gc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;
extern long long __mdk_apply(long long, long long, const long long *);

static unsigned long digit_calls, curry_calls, finish_calls, refused_calls;
static int finished_vm_pap_over_native;
static mdk_vm_word digits_closure;

static long long untag(mdk_vm_word word) { return word >> 1; }
static mdk_vm_word tag(long long value) { return value * 2 + 1; }

/* Compiled closures carry a direct entry beside the vector; the VM uses only the vector. */
static mdk_vm_word digits_code(mdk_vm_word self, mdk_vm_word a, mdk_vm_word b, mdk_vm_word c) {
  long long base = untag(((mdk_vm_word *)(uintptr_t)self)[MDK_CLOSURE_CAPTURE_START]);
  ++digit_calls;
  return tag((untag(a) * base + untag(b)) * base + untag(c));
}
static mdk_vm_word digits_vector(mdk_vm_word self, const mdk_vm_word *args) {
  return digits_code(self, args[0], args[1], args[2]);
}
static mdk_vm_word curry_code(mdk_vm_word self, mdk_vm_word a) {
  (void)self; ++curry_calls;
  return __mdk_apply(digits_closure, 1, &a);
}
static mdk_vm_word curry_vector(mdk_vm_word self, const mdk_vm_word *args) {
  return curry_code(self, args[0]);
}
static mdk_vm_word finish_vector(mdk_vm_word self, const mdk_vm_word *args) {
  (void)self; ++finish_calls;
  mdk_vm_word *pap = mdk_vm_cell(args[0], MDK_PAP_ARGS_SLOT + 1);
  if (pap && pap[0] == MDK_PAP_HEADER && pap[MDK_PAP_CLOSURE_SLOT] == digits_closure)
    finished_vm_pap_over_native = 1;
  GC_gcollect();
  mdk_vm_word result = __mdk_apply(args[0], 2, args + 1);
  GC_gcollect();
  return result;
}
static mdk_vm_word refused_vector(mdk_vm_word self, const mdk_vm_word *args) {
  (void)self; (void)args; ++refused_calls; return 1;
}

static mdk_vm_word curry_cell[3];

static mdk_vm_word heap_closure(long long arity, void *code, void *vector, long long capture) {
  mdk_vm_word *cell = mdk_alloc((MDK_CLOSURE_CAPTURE_START + 1) * sizeof(*cell));
  cell[0] = arity;
  cell[MDK_CLOSURE_CODE_SLOT] = (mdk_vm_word)(uintptr_t)code;
  cell[MDK_CLOSURE_VECTOR_SLOT] = (mdk_vm_word)(uintptr_t)vector;
  cell[MDK_CLOSURE_CAPTURE_START] = capture;
  return (mdk_vm_word)(uintptr_t)cell;
}

static int refused(mdk_vm_word word) {
  mdk_vm_callable_info info;
  return !mdk_vm_callable(word, NULL, &info);
}

static int rejected(const void *bytes, size_t length, const mdk_vm_native_export *exports,
                    size_t count, const char *expected) {
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load_with_exports(bytes, length, exports, count, &fault);
  if (program) { mdk_vm_program_destroy(program); return 0; }
  return fault.reason && !strcmp(fault.reason, expected);
}

#define CHECK(c, name) do { if (!(c)) { fprintf(stderr, "%s\n", name); return 1; } } while (0)

static int tail_apply_boundary(void) {
  static char adapter;
  static const struct mdk_tail_vector vectors[] = {{digits_vector, &adapter, 3}};
  mdk_vm_word args[] = {tag(1), tag(2), tag(3)};
  struct mdk_apply_transfer transfer;
  CHECK(mdk_apply_tail(digits_closure, 3, args, &transfer) == tag(123) && !transfer.entry,
        "unregistered native image uses its ordinary entry");
  mdk_register_tail_vectors(vectors, 1);
  mdk_vm_word vector_only = heap_closure(3, NULL, digits_vector, tag(10));
  CHECK(mdk_apply_tail(vector_only, 3, args, &transfer) == tag(123) && !transfer.entry,
        "vector-only closure keeps the C convention");
  mdk_vm_word pap = mdk_apply_tail(digits_closure, 1, args, &transfer);
  CHECK(!transfer.entry && ((mdk_vm_word *)(uintptr_t)pap)[0] == MDK_PAP_HEADER,
        "underapplication returns a partial closure");
  unsigned long calls = digit_calls;
  mdk_apply_tail(pap, 2, args + 1, &transfer);
  CHECK(transfer.entry == &adapter && transfer.closure == digits_closure && digit_calls == calls,
        "saturated partial closure defers the native call");
  memset(args, 0, sizeof(args));
  GC_gcollect();
  CHECK(transfer.arguments && GC_base((void *)transfer.arguments) == transfer.arguments &&
        digits_vector(transfer.closure, transfer.arguments) == tag(123),
        "transfer owns the complete flattened argument vector");
  return 0;
}

int mdk_program_main(int argc, char **argv) {
  if (argc != 6) return 64;
  FILE *file = fopen(argv[1], "rb");
  CHECK(file && !fseek(file, 0, SEEK_END), "open");
  long length = ftell(file);
  CHECK(length >= 0 && !fseek(file, 0, SEEK_SET), "length");
  unsigned char *bytes = malloc((size_t)length + 1);
  CHECK(bytes && fread(bytes, 1, (size_t)length, file) == (size_t)length, "read");
  fclose(file);

  curry_cell[0] = 1;
  curry_cell[MDK_CLOSURE_CODE_SLOT] = (mdk_vm_word)(uintptr_t)curry_code;
  curry_cell[MDK_CLOSURE_VECTOR_SLOT] = (mdk_vm_word)(uintptr_t)curry_vector;
  struct mdk_static_cell rows[] = {{curry_cell, 3}};
  mdk_register_static_cells(rows, 1);
  digits_closure = heap_closure(3, digits_code, digits_vector, tag(10));
  mdk_vm_word finish = heap_closure(3, NULL, finish_vector, tag(0));

  mdk_vm_word words[4];
  CHECK(refused(tag(5)), "small int refused");
  CHECK(refused(digits_closure + 4), "misaligned word refused");
  words[0] = MDK_TAG_SOME; words[1] = 0;
  words[2] = (mdk_vm_word)(uintptr_t)refused_vector; words[3] = 0;
  mdk_vm_word data = mdk_vm_make_cell(words[0], 3, words + 1);
  CHECK(data && refused(data), "constructor header refused");
  words[0] = 2; words[2] = 0;
  CHECK(refused(mdk_vm_make_cell(words[0], 3, words + 1)), "null vector refused");
  words[2] = data;
  CHECK(refused(mdk_vm_make_cell(words[0], 3, words + 1)), "heap vector refused");
  words[0] = 1; words[2] = (mdk_vm_word)(uintptr_t)refused_vector;
  CHECK(refused((mdk_vm_word)(uintptr_t)words), "unregistered static word refused");
  mdk_vm_fault fault;
  mdk_vm_result probe = {0};
  CHECK(!mdk_vm_apply(digits_closure, NULL, 0, (mdk_vm_limits){4096, 64, 100}, &probe, &fault) &&
        fault.reason && !strcmp(fault.reason, "target is not a VM callable"),
        "ownerless closure has no VM program");

  mdk_vm_native_export exports[] = {
    {"sample", argv[3], 3, NULL, digits_closure},
    {"sample", argv[4], 1, NULL, (mdk_vm_word)(uintptr_t)curry_cell},
    {"sample", argv[5], 3, NULL, finish},
  };
  mdk_vm_native_export bad[3];
  memcpy(bad, exports, sizeof(exports)); bad[0].closure = data;
  CHECK(rejected(bytes, length, bad, 3, "invalid native export"), "data cell export");
  memcpy(bad, exports, sizeof(exports)); bad[1].closure = tag(5);
  CHECK(rejected(bytes, length, bad, 3, "invalid native export"), "small int export");
  memcpy(bad, exports, sizeof(exports)); bad[2].arity = 2;
  CHECK(rejected(bytes, length, bad, 3, "native export closure arity mismatch"), "closure arity");
  CHECK(!digit_calls && !curry_calls && !finish_calls && !refused_calls, "refusal must not call");

  GC_gcollect();
  mdk_vm_program *program = mdk_vm_load_with_exports(bytes, length, exports, 3, &fault);
  free(bytes);
  CHECK(program, "load with closure exports");
  GC_gcollect();
  mdk_vm_limits limits = {4096, 64, 1000000};
  if (!mdk_vm_initialize(program, limits, &fault)) {
    fprintf(stderr, "initialize: %s\n", fault.reason); return 1;
  }
  mdk_vm_result out = {0};
  if (!mdk_vm_run(program, (uint32_t)strtoul(argv[2], NULL, 10), limits, &out, &fault)) {
    fprintf(stderr, "execute: %s\n", fault.reason); return 1;
  }
  mdk_vm_program_destroy(program);
  GC_gcollect();
  mdk_vm_word *tuple = mdk_vm_cell(out.value, 7);
  CHECK(tuple && tuple[0] == MDK_TUPLE_TAG, "result tuple");
  CHECK(tuple[1] == tag(123), "exact");
  CHECK(tuple[2] == tag(429), "partial");
  CHECK(tuple[3] == tag(567), "over-application completes a native PAP");
  CHECK(tuple[4] == tag(891), "stored native PAP completed by the VM");
  CHECK(tuple[5] == tag(456), "VM PAP completed natively");
  CHECK(tuple[6] == tag(3201), "native callback into the VM");
  CHECK(finished_vm_pap_over_native, "VM-built PAP over the native closure");
  if (digit_calls != 5 || curry_calls != 2 || finish_calls != 2 || refused_calls) {
    fprintf(stderr, "call counts %lu %lu %lu %lu\n", digit_calls, curry_calls, finish_calls, refused_calls);
    return 1;
  }
  mdk_vm_result_destroy(&out);
  if (tail_apply_boundary()) return 1;
  puts("native closure calls passed");
  return 0;
}
