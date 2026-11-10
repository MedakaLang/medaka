#include "vm/vm.h"
#include "vm/value.h"
#include "vm/externs.h"
#include "vm/opcodes.h"
#include "medaka_abi.h"
#include <gc.h>
#include <stdio.h>
#include <string.h>

typedef struct { unsigned char b[512]; size_t n, code; } object;
static void byte(object *o, unsigned x) { o->b[o->n++] = (unsigned char)x; }
static void word(object *o, unsigned x) { for (unsigned i = 0; i < 4; ++i) byte(o, x >> (8 * i)); }
static void text(object *o, const char *s) { size_t n = strlen(s); word(o, (unsigned)n); memcpy(o->b + o->n, s, n); o->n += n; }
static void number(object *o, unsigned kind, uint64_t bits) {
  byte(o, 0); byte(o, kind); word(o, (uint32_t)bits); word(o, (uint32_t)(bits >> 32));
}
static object fixture(const char *key, unsigned kind, uint64_t value) {
  object o = {{'M','D','K','B'}, 4, 0};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION); text(&o, "sample");
  word(&o, 1); number(&o, kind, value);
  word(&o, 1); byte(&o, 2); text(&o, key);
  word(&o, 1); text(&o, "main"); word(&o, 0); word(&o, 0); word(&o, 0); word(&o, 19);
  o.code = o.n;
  byte(&o, MDK_BC_CONST); word(&o, 0);
  byte(&o, MDK_BC_EXTERN_CALL); word(&o, 0); word(&o, 1); word(&o, 0);
  byte(&o, MDK_BC_RETURN); word(&o, 1); byte(&o, 0); byte(&o, 0); return o;
}
static int refuse(object o, const char *reason) {
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(o.b, o.n, &fault);
  if (p) { mdk_vm_program_destroy(p); return 0; }
  if (fault.reason && !strcmp(fault.reason, reason)) return 1;
  fprintf(stderr, "expected extern refusal %s, got %s\n", reason, fault.reason ? fault.reason : "none"); return 0;
}
static int string_result(object o, const char *expected) {
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(o.b, o.n, &fault);
  if (!p) return 0;
  mdk_vm_result result = {0};
  int ok = mdk_vm_run(p, 0, (mdk_vm_limits){100, 20, 100}, &result, &fault);
  mdk_vm_program_destroy(p); GC_gcollect();
  if (ok) {
    mdk_vm_word *cell = mdk_vm_cell(result.value, 3);
    ok = mdk_vm_string(result.value) && cell[1] == (mdk_vm_word)strlen(expected) &&
      !memcmp((unsigned char *)cell + MDK_STRING_BYTES_OFFSET, expected, strlen(expected));
  }
  mdk_vm_result_destroy(&result); return ok;
}
static int boundary_tests(void) {
  extern long long mdk_array_make(long long, long long);
  const mdk_vm_extern *blit = mdk_vm_extern_find((const unsigned char *)"arrayBlit", 9);
  const mdk_vm_extern *from_list = mdk_vm_extern_find((const unsigned char *)"arrayFromList", 13);
  if (!blit || !from_list) return 0;
  mdk_vm_word source = mdk_array_make(5, 85), destination = mdk_array_make(5, 1), result;
  const mdk_vm_word invalid[][3] = {{-1,1,3}, {1,-1,3}, {1,1,-1}, {3,1,5}, {1,3,5}, {INT64_MAX,1,3}};
  for (size_t i = 0; i < sizeof(invalid) / sizeof(invalid[0]); ++i) {
    mdk_vm_word args[] = {source, invalid[i][0], destination, invalid[i][1], invalid[i][2]};
    if (blit->invoke(args, &result)) return 0;
  }
  mdk_vm_word *untouched = mdk_vm_cell(destination, 3);
  if (!untouched || untouched[1] != 1 || untouched[2] != 1) return 0;
  mdk_vm_word args[] = {source, 1, destination, 1, 5};
  if (!blit->invoke(args, &result) || result != 1) return 0;
  mdk_vm_word *copy = mdk_vm_cell(destination, 3);
  if (!copy || copy[1] != 85 || copy[2] != 85) return 0;
  args[1] = 5; args[3] = 5; args[4] = 1;
  if (!blit->invoke(args, &result)) return 0;
  mdk_vm_word fields[] = {85, MDK_TAG_NIL * 2 + 1};
  mdk_vm_word first = mdk_vm_make_cell(MDK_TAG_CONS, 2, fields);
  if (!from_list->invoke(&first, &result)) return 0;
  mdk_vm_word *cell = mdk_vm_cell(first, 3);
  cell[2] = first;
  if (from_list->invoke(&first, &result)) return 0;
  mdk_vm_word second = mdk_vm_make_cell(MDK_TAG_CONS, 2, fields);
  cell[2] = second;
  mdk_vm_cell(second, 3)[2] = first;
  if (from_list->invoke(&first, &result)) return 0;
  return 1;
}
int vm_extern_tests(void) {
  if (!boundary_tests()) goto fail;
  object valid = fixture("intToString", MDK_BC_KIND_INT, (uint64_t)-42);
  if (!string_result(valid, "-42") || !string_result(fixture("floatToString", MDK_BC_KIND_FLOAT, UINT64_C(0x4045000000000000)), "42.0")) goto fail;
  if (!refuse(fixture("unknown", MDK_BC_KIND_INT, 42), "unsupported runtime extern") ||
      !refuse(fixture("putStr", MDK_BC_KIND_INT, 42), "unsupported runtime extern")) goto fail;
  object bad = valid; bad.b[bad.code + 6] = 1;
  if (!refuse(bad, "reference is not a runtime extern")) goto fail;
  bad = valid; bad.b[bad.code + 10] = 0;
  if (!refuse(bad, "runtime extern arity mismatch")) goto fail;
  bad = valid; bad.b[bad.code + 14] = 1;
  if (!refuse(bad, "source site out of bounds")) goto fail;
  bad = fixture("floatToString", MDK_BC_KIND_INT, 42);
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(bad.b, bad.n, &fault);
  if (!p) goto fail;
  mdk_vm_result result = {0};
  int ok = mdk_vm_run(p, 0, (mdk_vm_limits){100, 20, 100}, &result, &fault);
  mdk_vm_program_destroy(p); mdk_vm_result_destroy(&result);
  if (ok || !fault.reason || strcmp(fault.reason, "invalid runtime extern value")) goto fail;
  return 0;
fail:
  fprintf(stderr, "VM runtime extern regression failed\n"); return 1;
}
