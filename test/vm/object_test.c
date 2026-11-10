#include "vm/vm.h"
#include "vm/opcodes.h"
#include "medaka_abi.h"
#include <stdio.h>
#include <string.h>

typedef struct {
  unsigned char bytes[256];
  size_t size;
  size_t constant, reference, arguments, code, site;
} object;

static void byte(object *b, unsigned value) { b->bytes[b->size++] = (unsigned char)value; }
static void word(object *b, unsigned value) {
  for (unsigned i = 0; i < 4; ++i) byte(b, value >> (8 * i));
}
static void patch(object *b, size_t at, unsigned value) {
  for (unsigned i = 0; i < 4; ++i) b->bytes[at + i] = (unsigned char)(value >> (8 * i));
}

static object make_object(const unsigned char *code, unsigned length, unsigned slots) {
  object b = {0};
  memcpy(b.bytes, "MDKB", 4); b.size = 4;
  word(&b, 2); word(&b, MDK_BC_ISA_VERSION); word(&b, MDK_ABI_VERSION);
  word(&b, 1); byte(&b, 'm');
  word(&b, 1);
  b.constant = b.size;
  byte(&b, 0); byte(&b, 0); word(&b, 42); word(&b, 0);
  word(&b, 1); byte(&b, 0); b.reference = b.size; word(&b, 0);
  word(&b, 1); word(&b, 1); byte(&b, 'f');
  b.arguments = b.size;
  word(&b, 0); word(&b, slots); word(&b, 0); word(&b, length);
  b.code = b.size;
  memcpy(b.bytes + b.size, code, length); b.size += length;
  word(&b, 1); b.site = b.size; byte(&b, 0); byte(&b, 0);
  return b;
}

static int rejected(object b, const char *reason) {
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(b.bytes, b.size, &fault);
  if (program || !fault.reason || strcmp(fault.reason, reason)) {
    fprintf(stderr, "expected loader refusal '%s', got '%s'\n", reason,
            program ? "accepted" : fault.reason ? fault.reason : "no reason");
    mdk_vm_program_destroy(program);
    return 1;
  }
  return 0;
}

static int run_fault(object b, mdk_vm_limits limits, const char *reason) {
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(b.bytes, b.size, &fault);
  if (!program) { fprintf(stderr, "unexpected load refusal: %s\n", fault.reason); return 1; }
  mdk_vm_result result;
  int ok = mdk_vm_run(program, 0, limits, &result, &fault);
  mdk_vm_program_destroy(program);
  if (ok || !fault.reason || strcmp(fault.reason, reason)) {
    fprintf(stderr, "expected run refusal '%s', got '%s'\n", reason,
            ok ? "accepted" : fault.reason ? fault.reason : "no reason");
    return 1;
  }
  return 0;
}

int vm_object_tests(void) {
  const unsigned char returning[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_RETURN};
  object valid = make_object(returning, sizeof(returning), 0);
  mdk_vm_fault fault;
  for (size_t n = 0; n < valid.size; ++n) {
    mdk_vm_program *program = mdk_vm_load(valid.bytes, n, &fault);
    if (program || !fault.reason) {
      fprintf(stderr, "truncated prefix %zu was accepted\n", n);
      mdk_vm_program_destroy(program); return 1;
    }
  }
  mdk_vm_program *program = mdk_vm_load(valid.bytes, valid.size, &fault);
  if (!program) { fprintf(stderr, "valid object refused: %s\n", fault.reason); return 1; }
  object changed = valid;
  memset(valid.bytes, 0, valid.size);
  mdk_vm_result result;
  mdk_vm_limits limits = {100, 100, 100};
  int ok = mdk_vm_run(program, 0, limits, &result, &fault);
  mdk_vm_program_destroy(program);
  if (!ok || result.value != 85 || result.peak_frames != 1 || result.peak_words != 1) {
    fprintf(stderr, "copied object did not return 42\n"); return 1;
  }
  valid = changed;
  patch(&changed, 4, 1);
  if (rejected(changed, "incompatible object format")) return 1;
  changed = valid; patch(&changed, 8, MDK_BC_ISA_VERSION + 1);
  if (rejected(changed, "incompatible instruction set")) return 1;
  changed = valid; patch(&changed, 12, MDK_ABI_VERSION + 1);
  if (rejected(changed, "incompatible native ABI")) return 1;
  changed = valid; patch(&changed, changed.code + 1, 1);
  if (rejected(changed, "constant index out of bounds")) return 1;
  changed = valid; changed.bytes[changed.code] = MDK_BC_CLOSURE;
  if (rejected(changed, "unsupported opcode")) return 1;
  changed = valid; changed.bytes[changed.constant + 1] = 1;
  if (rejected(changed, "unsupported numeric representation")) return 1;
  changed = valid; byte(&changed, 0);
  if (rejected(changed, "trailing object bytes")) return 1;
  changed = valid; patch(&changed, changed.constant - 4, 0xffffffff);
  if (rejected(changed, "table count exceeds remaining bytes")) return 1;
  changed = valid; patch(&changed, changed.reference, 1);
  if (rejected(changed, "function reference out of bounds")) return 1;
  changed = valid; changed.bytes[changed.reference - 1] = 1;
  if (rejected(changed, "unsupported reference kind")) return 1;
  changed = valid; patch(&changed, changed.arguments + 8, 1);
  if (rejected(changed, "capturing functions are not supported")) return 1;
  changed = valid; patch(&changed, changed.arguments, 1);
  if (rejected(changed, "invalid function frame or empty code")) return 1;
  changed = valid; changed.bytes[changed.site] = 1;
  if (rejected(changed, "located sites are not supported")) return 1;
  changed = valid; changed.bytes[changed.size - 1] = 1;
  if (rejected(changed, "module initializers are not supported")) return 1;

  const unsigned char empty_return[] = {MDK_BC_RETURN};
  if (rejected(make_object(empty_return, sizeof(empty_return), 0), "operand stack underflow")) return 1;
  const unsigned char excess[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_DUP, MDK_BC_RETURN};
  if (rejected(make_object(excess, sizeof(excess), 0), "terminal instruction leaves operands")) return 1;
  const unsigned char bad_jump[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_RETURN, MDK_BC_JUMP, 1, 0, 0, 0};
  if (rejected(make_object(bad_jump, sizeof(bad_jump), 0), "target is not an instruction start")) return 1;
  const unsigned char join[] = {
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_BRANCH_FALSE, 20, 0, 0, 0,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_JUMP, 20, 0, 0, 0,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_RETURN
  };
  if (rejected(make_object(join, sizeof(join), 0), "inconsistent stack height at join")) return 1;
  const unsigned char loop[] = {MDK_BC_JUMP, 0, 0, 0, 0};
  if (run_fault(make_object(loop, sizeof(loop), 0), limits, "VM instruction limit reached")) return 1;
  const unsigned char recurse[] = {MDK_BC_CALL_EXACT, 0, 0, 0, 0, 0, 0, 0, 0, MDK_BC_RETURN};
  changed = make_object(recurse, sizeof(recurse), 1);
  patch(&changed, changed.arguments, 1);
  if (rejected(changed, "call arity disagrees with target")) return 1;
  if (run_fault(make_object(recurse, sizeof(recurse), 0), (mdk_vm_limits){100, 8, 100},
                "VM stack limit or allocation failure")) return 1;
  const unsigned char tail[] = {MDK_BC_TAIL_EXACT, 0, 0, 0, 0, 0, 0, 0, 0};
  if (run_fault(make_object(tail, sizeof(tail), 0), (mdk_vm_limits){1, 1, 100},
                "VM instruction limit reached")) return 1;
  if (run_fault(valid, (mdk_vm_limits){0, 1, 100}, "invalid VM stack limits")) return 1;
  if (run_fault(make_object(returning, sizeof(returning), 2), (mdk_vm_limits){1, 1, 100},
                "VM stack limit or allocation failure")) return 1;
  const unsigned char uninitialized[] = {MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_RETURN};
  if (run_fault(make_object(uninitialized, sizeof(uninitialized), 1), limits, "VM result is not scalar")) return 1;
  return 0;
}
