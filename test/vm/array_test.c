#include <gc.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "medaka_abi.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include "vm/vm.h"

typedef struct { unsigned char data[160]; size_t size; } object;
static void word(object *o, uint32_t value) {
  for (unsigned i = 0; i < 4; ++i) o->data[o->size++] = (unsigned char)(value >> (8 * i));
}
static object fixture(unsigned length, int bad_callback) {
  object o = {{'M', 'D', 'K', 'B'}, 4};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  word(&o, 1); o.data[o.size++] = 'm'; o.data[o.size++] = 0; word(&o, 0);
  word(&o, 1); o.data[o.size++] = 0; o.data[o.size++] = 0; word(&o, length); word(&o, 0);
  word(&o, 1); o.data[o.size++] = 0; word(&o, 1);
  word(&o, 2); word(&o, 1); o.data[o.size++] = 'm';
  word(&o, 0); word(&o, 0); word(&o, 0); word(&o, bad_callback ? 12 : 16);
  o.data[o.size++] = MDK_BC_CONST; word(&o, 0);
  if (bad_callback) { o.data[o.size++] = MDK_BC_CONST; word(&o, 0); }
  else { o.data[o.size++] = MDK_BC_CLOSURE; word(&o, 0); word(&o, 0); }
  o.data[o.size++] = MDK_BC_ARRAY_MAKE_WITH; o.data[o.size++] = MDK_BC_RETURN;
  word(&o, 1); o.data[o.size++] = 'f';
  word(&o, 1); word(&o, 1); word(&o, 0); word(&o, 6);
  o.data[o.size++] = MDK_BC_LOAD_SLOT; word(&o, 0); o.data[o.size++] = MDK_BC_RETURN;
  word(&o, 1); o.data[o.size++] = 0; o.data[o.size++] = 0;
  return o;
}
static int run(unsigned length, int bad, mdk_vm_limits limits, const char *error) {
  object o = fixture(length, bad); mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(o.data, o.size, &fault);
  if (!program) return 0;
  mdk_vm_result result = {0};
  int ok = mdk_vm_run(program, 0, limits, &result, &fault);
  mdk_vm_program_destroy(program);
  if (error) {
    if (ok) { mdk_vm_result_destroy(&result); return 0; }
    return fault.reason && !strcmp(fault.reason, error);
  }
  if (!ok) return 0;
  GC_gcollect();
  size_t actual;
  ok = mdk_vm_array(result.value, &actual) && actual == length;
  if (ok) {
    const mdk_vm_word *cell = (void *)(uintptr_t)result.value;
    for (unsigned i = 0; i < length; ++i)
      if (cell[i + 1] != (mdk_vm_word)(2 * i + 1)) ok = 0;
  }
  mdk_vm_result_destroy(&result);
  return ok;
}
int vm_array_tests(void) {
  const mdk_vm_limits limits = {100, 32, 1000};
  if (run(3, 0, limits, NULL) && run(0, 1, limits, NULL) &&
      run(3, 1, limits, "dynamic target is not a local VM callable") &&
      run(3, 0, (mdk_vm_limits){100, 1, 1000}, "VM stack limit or allocation failure") &&
      run(3, 0, (mdk_vm_limits){2, 32, 1000}, "VM stack limit or allocation failure") &&
      run(3, 0, (mdk_vm_limits){100, 32, 4}, "VM instruction limit reached")) return 0;
  fprintf(stderr, "VM array callback regression failed\n");
  return 1;
}
