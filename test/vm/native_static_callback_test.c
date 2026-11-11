#include "vm/vm.h"
#include "vm/value.h"
#include "medaka_abi.h"
#include <gc.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

extern long long native_tuple(long long);
extern long long native_control(long long);
extern long long native_list(long long);
extern long long native_string(long long);
extern long long native_nested(long long);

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
  long long *closures = mdk_vm_cell(result.value, 6);
  if (!closures || closures[0] != MDK_TUPLE_TAG) return 68;
  if (native_control(closures[2]) != 85) return 69;
  if (native_tuple(closures[1]) != 85) return 70;
  if (native_list(closures[3]) != 85) return 71;
  if (native_string(closures[4]) != 19) return 72;
  if (native_nested(closures[5]) != 91) return 73;
  mdk_vm_result_destroy(&result);
  puts("native static VM callbacks passed");
  return 0;
}
