#include "vm/vm.h"
#include "vm/object.h"
#include "medaka_abi.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int vm_object_tests(void);
int vm_stack_tests(void);
int vm_result_tests(void);
int vm_integer_test(void);
int vm_closure_tests(void);
int vm_apply_tests(void);
int vm_callback_tests(void);
int vm_number_tests(void);
int vm_dictionary_tests(void);
int vm_dictionary_ownership_test(void);
int vm_dictionary_null(void);
int vm_array_tests(void);
int vm_global_tests(void);
int vm_global_ownership_test(void);
int vm_constructor_tests(void);
int vm_extern_tests(void);
int vm_entry_tests(void);
int vm_sequence_tests(void);
int vm_file_bound_tests(void);
int vm_file_place_tests(void);
int vm_net_handle_tests(void);
int vm_net_bound_tests(void);
/* The native binary owns packed file ids 1 and 2. */
static struct mdk_site_file own_rows[] = {
  {1, (const unsigned char *)"cli/one.mdk", 11}, {2, (const unsigned char *)"cli/two.mdk", 11}};
static const struct mdk_site_file_table own_table = {2, own_rows, NULL, 0, NULL};
const struct mdk_site_file_table *const mdk_binary_sites = &own_table;

int vm_package_load_tests(void);
int vm_stdin_tests(void);
int vm_host_query_tests(void);
int vm_debug_hash_tests(void);
int vm_byteblock_tests(void);
int vm_source_location_tests(void);
int vm_json_report_tests(void);
int vm_bit_tests(void);
int vm_trap_tests(void);
int vm_recover_tests(void);

const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;

int mdk_program_main(int argc, char **argv) {
  if (argc == 2 && !strcmp(argv[1], "--supported-opcodes")) {
    for (unsigned op = 0; op < 256; ++op)
      if (mdk_vm_opcode_supported(op)) printf("%u ", op);
    putchar('\n');
    return 0;
  }
  if (argc == 2 && !strcmp(argv[1], "--null-dictionary")) return vm_dictionary_null();
  if (argc == 2 && !strcmp(argv[1], "--dictionary-ownership")) return vm_dictionary_ownership_test();
  if (argc == 2 && !strcmp(argv[1], "--global-ownership")) return vm_global_ownership_test();
  if (argc == 2 && !strcmp(argv[1], "--result-ownership")) return vm_result_tests();
  if (argc == 2 && !strcmp(argv[1], "--self-test")) {
    if (vm_object_tests() || vm_stack_tests() || vm_integer_test() || vm_closure_tests() || vm_apply_tests() || vm_callback_tests() || vm_number_tests() || vm_dictionary_tests() || vm_array_tests() || vm_global_tests() || vm_constructor_tests() || vm_extern_tests() || vm_entry_tests() || vm_sequence_tests() || vm_file_bound_tests() || vm_file_place_tests() || vm_net_handle_tests() || vm_net_bound_tests() || vm_stdin_tests() || vm_trap_tests() || vm_recover_tests() || vm_host_query_tests() || vm_debug_hash_tests() || vm_byteblock_tests() || vm_bit_tests() || vm_source_location_tests() || vm_json_report_tests() || vm_package_load_tests()) return 1;
    puts("VM runtime self-tests passed");
    return 0;
  }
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
  if (!program) {
    fprintf(stderr, "load: %s at %u:%zu\n", fault.reason, fault.function, fault.offset);
    return 66;
  }
  mdk_vm_result result;
  mdk_vm_limits limits = {16000000, 2000000, 100000000};
  int ok = mdk_vm_initialize(program, limits, &fault);
  if (!ok) {
    fprintf(stderr, "initialize: %s at %u:%zu\n", fault.reason, fault.function, fault.offset);
    mdk_vm_program_destroy(program);
    return 68;
  }
  ok = mdk_vm_run(program, (uint32_t)strtoul(argv[2], NULL, 10), limits, &result, &fault);
  mdk_vm_program_destroy(program);
  if (!ok) {
    fprintf(stderr, "run: %s at %u:%zu\n", fault.reason, fault.function, fault.offset);
    return 67;
  }
  printf("%lld %zu %zu\n", (result.value - 1) / 2, result.peak_frames, result.peak_words);
  mdk_vm_result_destroy(&result);
  return 0;
}
