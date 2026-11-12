#include "vm/exports.h"
#include "vm/value.h"
#include "vm/number.h"
#include "vm/opcodes.h"
#include "medaka_abi.h"
#include <stdint.h>
#include <string.h>
#include <gc.h>
#include <stdio.h>
#include <stdlib.h>

/* The table and initialiser come from the compiled native half. */
extern const mdk_vm_native_export mdk_vm_export_table[];
extern const size_t mdk_vm_export_count;
extern void mdk_vm_export_init(void);
extern long long mdk_float_to_string(double);

/* Runs the bytecode half (argv[1]) from entry function argv[2] against the
   native half's export table. argv[3] is the result kind of `main`: a whole
   native program prints an Int or Float result, so this does too. */
int mdk_program_main(int argc, char **argv) {
  if (argc != 4) return 64;
  FILE *file = fopen(argv[1], "rb");
  if (!file || fseek(file, 0, SEEK_END)) return 65;
  long length = ftell(file);
  if (length < 0 || fseek(file, 0, SEEK_SET)) return 65;
  unsigned char *bytes = malloc((size_t)length + 1);
  if (!bytes || fread(bytes, 1, (size_t)length, file) != (size_t)length) return 65;
  fclose(file);
  mdk_vm_export_init();
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load_with_exports(
    bytes, (size_t)length, mdk_vm_export_table, mdk_vm_export_count, &fault);
  free(bytes);
  if (!program) {
    fprintf(stderr, "load: %s at %u:%zu\n", fault.reason, fault.function, fault.offset);
    return 66;
  }
  mdk_vm_limits limits = {16000000, 2000000, 100000000};
  mdk_vm_result out = {0};
  if (!mdk_vm_initialize(program, limits, &fault)) {
    fprintf(stderr, "initialize: %s at %u:%zu\n", fault.reason, fault.function, fault.offset);
    return 68;
  }
  if (!mdk_vm_run(program, (uint32_t)strtoul(argv[2], NULL, 10), limits, &out, &fault)) {
    fprintf(stderr, "run: %s at %u:%zu\n", fault.reason, fault.function, fault.offset);
    return 67;
  }
  unsigned kind = (unsigned)strtoul(argv[3], NULL, 10);
  if (kind == MDK_BC_KIND_INT) printf("%lld\n", (long long)out.value >> 1);
  else if (kind == MDK_BC_KIND_FLOAT) {
    uint64_t bits;
    double number;
    if (!mdk_vm_number_bits(kind, out.value, &bits)) return 69;
    memcpy(&number, &bits, sizeof(number));
    const long long *text = (const long long *)(uintptr_t)mdk_float_to_string(number);
    printf("%.*s\n", (int)text[1], (const char *)text + MDK_STRING_BYTES_OFFSET);
  } else if (kind != MDK_BC_KIND_UNIT) {
    fprintf(stderr, "unsupported main result kind %u\n", kind);
    return 69;
  }
  fflush(stdout);
  mdk_vm_result_destroy(&out);
  mdk_vm_program_destroy(program);
  return 0;
}
