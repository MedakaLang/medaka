#include "vm/vm.h"
#include "vm/value.h"
#include "medaka_abi.h"
#include <gc.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

extern int unused_program_main(int, char **);
extern long long native_map(long long);
extern long long native_fold(long long);
extern long long native_sort(long long);
extern long long native_map_fold(long long);

int mdk_program_main(int argc, char **argv) {
  if (argc != 3) return 64;
  if (unused_program_main(argc, argv)) return 69;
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
  long long *closures = mdk_vm_cell(result.value, 5);
  if (!closures || closures[0] != MDK_TUPLE_TAG) return 68;
  long long mapped = native_map(closures[1]);
  GC_gcollect();
  long long rest = mapped;
  for (int i = 11; i <= 13; ++i) {
    long long *cell = mdk_vm_cell(rest, 3);
    if (!cell || cell[0] != MDK_TAG_CONS || cell[1] != 2 * i + 1) return 71;
    rest = cell[2];
  }
  if (rest != (2 * MDK_TAG_NIL + 1)) return 72;
  if (native_fold(closures[2]) != 2469) return 73;
  long long sorted = native_sort(closures[3]);
  GC_gcollect();
  size_t count;
  if (!mdk_vm_array(sorted, &count) || count != 20) return 74;
  long long *items = (long long *)(uintptr_t)sorted;
  for (int i = 0; i < 20; ++i)
    if (items[i + 1] != 2 * (20 - i) + 1) return 75;
  if (native_map_fold(closures[4]) != 220440661) return 76;
  mdk_vm_result_destroy(&result);
  puts("native library VM callbacks passed");
  GC_reachable_here((void *)(uintptr_t)mapped);
  GC_reachable_here((void *)(uintptr_t)sorted);
  return 0;
}
