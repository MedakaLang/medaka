#include "vm/exports.h"
#include "vm/value.h"
#include <gc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
  CHECK(mdk_vm_export_count == 6, "function, global and instance rows of lib, private ones included");
  const mdk_vm_word *base = NULL;
  const mdk_vm_native_export *instance = NULL;
  size_t adapters = 0;
  for (size_t i = 0; i < mdk_vm_export_count; ++i) {
    const mdk_vm_native_export *row = mdk_vm_export_table + i;
    CHECK(!!row->closure + !!row->global + !!row->slots == 1, "one language value per row");
    if (!row->slots && row->entry) {
      CHECK(row->closure && row->arity == 2, "tail adapter accompanies the function");
      ++adapters;
    }
    if (row->global) { CHECK(!base && row->arity == 0, "one global row"); base = row->global; }
    if (row->slots) { CHECK(!instance && row->arity == 0, "one instance row"); instance = row; }
    else CHECK(!row->supers && !row->requirements && !row->slot_count, "counts only on instance rows");
  }
  CHECK(adapters == 1, "tail adapter for applyTwice");
  CHECK(instance && !strcmp(instance->module, "lib") && strstr(instance->name, "Triple"),
        "instance row is owned by lib and keyed by its instance");
  CHECK(instance->supers == 0 && instance->requirements == 0 && instance->slot_count == 2,
        "instance counts");
  /* A dictionary cell: [header | slots]. Slot 0 is the supplied method, slot 1 the
     inherited default, which dispatches back through the cell. */
  mdk_vm_word cell[3] = {0, instance->slots[0], instance->slots[1]};
  for (uint32_t slot = 0; slot < 2; ++slot) {
    uint32_t arity = 0;
    CHECK(mdk_vm_native_closure(instance->slots[slot], &arity) && arity == 2, "slot closure arity");
    mdk_vm_word arguments[2] = {(mdk_vm_word)(uintptr_t)cell, 2 * 7 + 1};
    mdk_vm_native_result result = {0};
    mdk_vm_native_closure_call(instance->slots[slot], arguments, &result);
    CHECK(result.kind == MDK_VM_NATIVE_VALUE && result.value == 2 * (slot ? 42 : 21) + 1,
          "slot closure result");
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
