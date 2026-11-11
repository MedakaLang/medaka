#include "enter.h"
#include "object.h"
#include "value.h"
#include "../medaka_runtime.h"
#include <gc.h>
#include <stdio.h>
#include <stdint.h>

static const char handle_identity;
typedef struct { const void *identity; mdk_vm_program *program; } program_handle;
static const mdk_vm_limits limits = {64000000, 4000000, 1000000000};

static long long error(const char *reason) {
  return mdk_err(mdk_runtime_string(reason));
}

static long long fault_result(const char *phase, const mdk_vm_fault *fault) {
  char message[512];
  snprintf(message, sizeof(message), "%s: %s at %u:%zu", phase,
           fault->reason ? fault->reason : "VM failure", fault->function, fault->offset);
  return error(message);
}

long long mdk_vm_load_object(long long bytes) {
  long long *block = mdk_vm_cell(bytes, 2);
  if (!block || block[0] != MDK_BYTEBLOCK_TAG || block[1] < 0 ||
      (uint64_t)block[1] > GC_size(block) - 2 * sizeof(*block))
    return error("invalid VM bytecode buffer");
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(block + 2, (size_t)block[1], &fault);
  if (!program) return fault_result("load", &fault);
  if (!mdk_vm_initialize(program, limits, &fault)) {
    mdk_vm_program_destroy(program);
    return fault_result("initialize", &fault);
  }
  program_handle *handle = mdk_alloc(sizeof(*handle));
  handle->identity = &handle_identity;
  handle->program = program;
  /* The scanned handle now owns reachability; no permanent C root remains. */
  mdk_vm_program_destroy(program);
  long long result = mdk_ok((long long)(uintptr_t)handle);
  GC_reachable_here(handle);
  return result;
}

long long mdk_vm_run_int(long long word, long long entry) {
  program_handle *handle = (program_handle *)mdk_vm_cell(word, 2);
  if (!handle || handle->identity != &handle_identity)
    return error("invalid VM program handle");
  mdk_vm_program *program = handle->program;
  if (!program || GC_base(program) != program || GC_size(program) < sizeof(*program) ||
      program->identity != &mdk_vm_program_identity)
    return error("invalid VM program handle");
  if (!(entry & 1) || entry < 1 || (uint64_t)((entry - 1) / 2) > UINT32_MAX)
    return error("invalid VM entry index");
  mdk_vm_fault fault;
  mdk_vm_result value = {0};
  int ok = mdk_vm_run(program, (uint32_t)((entry - 1) / 2), limits, &value, &fault);
  GC_reachable_here(handle);
  if (!ok) return fault_result("run", &fault);
  /* The compiler must prove main : Int; tagging alone cannot distinguish Bool. */
  long long result = (value.value & 1) ? mdk_ok(value.value) : error("VM entry did not return an Int");
  mdk_vm_result_destroy(&value);
  return result;
}
