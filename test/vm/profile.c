#include "vm/vm.h"
#include "medaka_abi.h"
#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>

const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;

int mdk_program_main(int argc, char **argv) {
  if (argc != 3) return 64;
  char *end;
  errno = 0;
  unsigned long entry = strtoul(argv[2], &end, 10);
  if (errno || end == argv[2] || *end || entry > UINT32_MAX) return 64;
  FILE *file = fopen(argv[1], "rb");
  if (!file || fseek(file, 0, SEEK_END)) return 65;
  long length = ftell(file);
  if (length <= 0 || fseek(file, 0, SEEK_SET)) return 65;
  unsigned char *bytes = malloc((size_t)length);
  if (!bytes || fread(bytes, 1, (size_t)length, file) != (size_t)length) return 65;
  fclose(file);
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(bytes, (size_t)length, &fault);
  free(bytes);
  if (!program) {
    fprintf(stderr, "load: %s at %u:%zu\n", fault.reason, fault.function, fault.offset);
    return 66;
  }
  mdk_vm_limits limits = {16000000, 2000000, 1000000000};
  if (!mdk_vm_initialize(program, limits, &fault)) {
    fprintf(stderr, "initialize: %s at %u:%zu\n", fault.reason, fault.function, fault.offset);
    mdk_vm_program_destroy(program);
    return 67;
  }
  mdk_vm_result result;
  int ok = mdk_vm_run(program, (uint32_t)entry, limits, &result, &fault);
  mdk_vm_program_destroy(program);
  if (!ok) {
    fprintf(stderr, "run: %s at %u:%zu\n", fault.reason, fault.function, fault.offset);
    return 68;
  }
  if (!(result.value & 1)) {
    fputs("profile requires an Int result\n", stderr);
    mdk_vm_result_destroy(&result);
    return 69;
  }
  printf("%lld %" PRIu64 " %zu %zu\n", (result.value - 1) / 2,
         result.steps, result.peak_frames, result.peak_words);
  mdk_vm_result_destroy(&result);
  return 0;
}
