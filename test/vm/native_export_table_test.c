#include "vm/exports.h"
#include "vm/value.h"
#include <gc.h>
#include <stdio.h>
#include <stdlib.h>

/* The table and initialiser come from the compiled library half. */
extern const mdk_vm_native_export mdk_vm_export_table[];
extern const size_t mdk_vm_export_count;
extern void mdk_vm_export_init(void);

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
  CHECK(mdk_vm_export_count == 5, "function and global rows of lib, private ones included");
  const mdk_vm_word *base = NULL;
  for (size_t i = 0; i < mdk_vm_export_count; ++i) {
    const mdk_vm_native_export *row = mdk_vm_export_table + i;
    CHECK(row->entry == NULL && !row->closure != !row->global, "closure or global rows");
    if (row->global) { CHECK(!base && row->arity == 0, "one global row"); base = row->global; }
  }
  CHECK(base && *base == 0, "global cell empty before the native initialiser");
  mdk_vm_export_init();
  CHECK(*base == 2 * 40 + 1, "native initialiser filled the global cell");
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load_with_exports(
    bytes, (size_t)length, mdk_vm_export_table, mdk_vm_export_count, &fault);
  free(bytes);
  CHECK(program, fault.reason);
  mdk_vm_limits limits = {4096, 64, 40000000};
  mdk_vm_result out = {0};
  CHECK(mdk_vm_initialize(program, limits, &fault), "initialize");
  CHECK(mdk_vm_run(program, (uint32_t)strtoul(argv[2], NULL, 10), limits, &out, &fault), "run");
  GC_gcollect();
  CHECK(out.value == 2 * 126 + 1, "compiled export results");
  mdk_vm_result_destroy(&out);
  mdk_vm_program_destroy(program);
  puts("native export table passed");
  return 0;
}
