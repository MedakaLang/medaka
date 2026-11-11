#include "vm/vm.h"
#include "vm/value.h"
#include "medaka_abi.h"
#include <gc.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

extern long long native_invoke(long long, long long);
extern long long native_over(long long, long long, long long);
extern long long native_partial(long long);
extern long long native_array(long long);
extern long long native_wide(long long);
extern long long __mdk_apply(long long, long long, const long long *);

static int pair(long long word, long long a, long long b) {
  long long *cell = mdk_vm_cell(word, 3);
  return cell && cell[0] == MDK_TUPLE_TAG && cell[1] == a && cell[2] == b;
}

int mdk_program_main(int argc, char **argv) {
  if (argc != 3) return 64;
  FILE *file = fopen(argv[1], "rb");
  if (!file || fseek(file, 0, SEEK_END)) return 65;
  long length = ftell(file);
  if (length < 0 || fseek(file, 0, SEEK_SET)) return 65;
  unsigned char *bytes = malloc((size_t)length + 1);
  if (!bytes || fread(bytes, 1, (size_t)length, file) != (size_t)length) return 65;
  fclose(file);
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(bytes, (size_t)length, &fault);
  free(bytes);
  if (!program) { fprintf(stderr, "load: %s\n", fault.reason); return 66; }
  mdk_vm_result result = {0};
  mdk_vm_limits limits = {16000000, 2000000, 100000000};
  if (!mdk_vm_initialize(program, limits, &fault) ||
      !mdk_vm_run(program, (uint32_t)strtoul(argv[2], NULL, 10), limits, &result, &fault)) {
    fprintf(stderr, "run: %s\n", fault.reason); return 67;
  }
  mdk_vm_program_destroy(program);
  GC_gcollect();
  long long *closures = mdk_vm_cell(result.value, 7);
  if (!closures || closures[0] != MDK_TUPLE_TAG) return 68;
  if (getenv("MEDAKA_VM_CALLBACK_FAULT")) {
    (void)native_invoke(closures[5], 1);
    return 78;
  }
  if (native_invoke(closures[6], 2000001) != 1) return 79;
  if (native_invoke(closures[1], 47) != 47) return 71;
  long long pap = native_invoke(closures[2], 23);
  if (!pair(native_invoke(pap, 47), 23, 47)) return 72;
  if (!pair(native_over(closures[3], 23, 47), 23, 47)) return 73;
  long long partial = native_partial(closures[2]);
  if (!pair(native_invoke(partial, 47), 23, 47)) return 74;
  long long array = native_array(closures[1]);
  GC_gcollect();
  size_t count;
  if (!mdk_vm_array(array, &count) || count != 3) return 75;
  long long *items = (long long *)(uintptr_t)array;
  if (items[1] != 1 || items[2] != 3 || items[3] != 5) return 76;
  if (!pair(native_wide(closures[4]), 1, 65)) return 77;
  mdk_vm_result_destroy(&result);
  puts("native VM callbacks passed");
  GC_reachable_here((void *)(uintptr_t)array);
  return 0;
}
