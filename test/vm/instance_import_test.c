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

static unsigned char *slurp(const char *path, size_t *length) {
  FILE *file = fopen(path, "rb");
  if (!file || fseek(file, 0, SEEK_END)) return NULL;
  long size = ftell(file);
  if (size < 0 || fseek(file, 0, SEEK_SET)) return NULL;
  unsigned char *bytes = malloc((size_t)size + 1);
  if (!bytes || fread(bytes, 1, (size_t)size, file) != (size_t)size) return NULL;
  fclose(file);
  *length = (size_t)size;
  return bytes;
}

/* A load that must fail, with a reason that names the instance key. */
static int refused(const char *path, const char *reason, const char *key, const char *name) {
  size_t length;
  unsigned char *bytes = slurp(path, &length);
  CHECK(bytes, "read refused object");
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load_with_exports(
    bytes, length, mdk_vm_export_table, mdk_vm_export_count, &fault);
  free(bytes);
  if (program) { fprintf(stderr, "%s: load accepted\n", name); return 1; }
  if (!fault.reason || !strstr(fault.reason, reason) || !strstr(fault.reason, key)) {
    fprintf(stderr, "%s: reason was '%s'\n", name, fault.reason ? fault.reason : "(none)");
    return 1;
  }
  return 0;
}

/* argv: object, entry, unknown-key object, count-mismatch object, unknown key,
   mismatched key, expected result of the entry. */
int mdk_program_main(int argc, char **argv) {
  if (argc != 8) return 64;
  mdk_vm_export_init();
  if (refused(argv[3], "unresolved native instance", argv[5], "unknown key")) return 1;
  if (refused(argv[4], "native instance counts disagree", argv[6], "count mismatch")) return 1;
  size_t length;
  unsigned char *bytes = slurp(argv[1], &length);
  CHECK(bytes, "read object");
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load_with_exports(
    bytes, length, mdk_vm_export_table, mdk_vm_export_count, &fault);
  free(bytes);
  CHECK(program, fault.reason);
  mdk_vm_limits limits = {4096, 64, 40000000};
  mdk_vm_result out = {0};
  CHECK(mdk_vm_initialize(program, limits, &fault), "initialize");
  CHECK(mdk_vm_run(program, (uint32_t)strtoul(argv[2], NULL, 10), limits, &out, &fault),
        fault.reason ? fault.reason : "run");
  GC_gcollect();
  CHECK(out.value == 2 * (mdk_vm_word)strtoll(argv[7], NULL, 10) + 1, "entry result");
  mdk_vm_result_destroy(&out);
  mdk_vm_program_destroy(program);
  puts("instance import passed");
  return 0;
}
