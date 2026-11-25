#include "vm/exports.h"
#include "vm/package.h"
#include "vm/value.h"
#include "vm/number.h"
#include "vm/opcodes.h"
#include "medaka_abi.h"
#include "medaka_runtime.h"
#include <stdint.h>
#include <string.h>
#include <gc.h>
#include <stdio.h>
#include <stdlib.h>

#ifdef MDK_SPLIT_PACKAGE
/* The compiled package: its digest, export table and module initialisers. */
extern const mdk_vm_package mdk_pkg;
/* A package defines no program ABI symbol: the host is the program. */
const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;
/* The package keeps its site table in an internal cell its record names, so
   the host owns the runtime's hook and installs the table at startup. */
const char *const *mdk_site_files;
#else
/* The table and initialiser come from the compiled native half. */
extern const mdk_vm_native_export mdk_vm_export_table[];
extern const size_t mdk_vm_export_count;
extern void mdk_vm_export_init(void);
#endif
extern void mdk_set_args(int argc, char **argv);
extern long long mdk_args(long long);
extern long long mdk_float_to_string(double);

/* Runs the bytecode half (argv[1]) from entry function argv[2] against the
   native half's export table. argv[3] is the result kind of `main`: a whole
   native program prints an Int or Float result, so this does too; a `main`
   of any other type runs and prints nothing. argv[4..] are the program's
   arguments, what `args ()` returns. `exit n` leaves through the runtime with
   the program's code; a normal return is 0. */
int mdk_program_main(int argc, char **argv) {
#ifdef MDK_SPLIT_PACKAGE
  if (mdk_pkg.site_files) mdk_site_files = *mdk_pkg.site_files;
  /* `--record <file>` writes the record's interface text to <file> and exits 0
     when the record names a site-file cell, else 70. */
  if (argc == 3 && !strcmp(argv[1], "--record")) {
    FILE *interface = fopen(argv[2], "wb");
    if (!interface) return 65;
    size_t written = fwrite(mdk_pkg.interface, 1, mdk_pkg.interface_length, interface);
    if (fclose(interface) || written != mdk_pkg.interface_length) return 65;
    return mdk_pkg.site_files ? 0 : 70;
  }
#endif
  if (argc < 4) return 64;
  /* mdk_args reads argv[1..], so the kind word stands in for argv[0]. */
  mdk_set_args(argc - 3, argv + 3);
  /* The bytecode's `args` extern answers only inside an argument scope. */
  struct mdk_args_scope scope;
  mdk_args_scope_enter(&scope, mdk_args(0));
  FILE *file = fopen(argv[1], "rb");
  if (!file || fseek(file, 0, SEEK_END)) return 65;
  long length = ftell(file);
  if (length < 0 || fseek(file, 0, SEEK_SET)) return 65;
  unsigned char *bytes = malloc((size_t)length + 1);
  if (!bytes || fread(bytes, 1, (size_t)length, file) != (size_t)length) return 65;
  fclose(file);
  mdk_vm_fault fault;
#ifdef MDK_SPLIT_PACKAGE
  /* mdk_vm_initialize runs the initialisers of the modules the object needs. */
  mdk_vm_program *program = mdk_vm_load_with_package(bytes, (size_t)length, &mdk_pkg, &fault);
#else
  mdk_vm_export_init();
  mdk_vm_program *program = mdk_vm_load_with_exports(
    bytes, (size_t)length, mdk_vm_export_table, mdk_vm_export_count, &fault);
#endif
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
  }
  fflush(stdout);
  mdk_vm_result_destroy(&out);
  mdk_vm_program_destroy(program);
  return 0;
}
