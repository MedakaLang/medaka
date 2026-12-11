#include "vm/vm.h"
#include "vm/object.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include "medaka_abi.h"
#include <gc.h>
#include <stdio.h>
#include <string.h>

extern long long mdk_str_lit(const char *, long long);
extern long long mdk_string_eq(long long, long long);
extern long long mdk_list_index(long long, long long);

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
  word(&b, MDK_BCO_FORMAT_VERSION); word(&b, MDK_BC_ISA_VERSION); word(&b, MDK_ABI_VERSION);
  word(&b, 1); byte(&b, 'm'); byte(&b, 0); word(&b, 0);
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
  if (ok || !fault.reason || strcmp(fault.reason, reason) ||
      fault.stack_limit != (strcmp(reason, "VM stack limit reached") == 0)) {
    fprintf(stderr, "expected run refusal '%s', got '%s'\n", reason,
            ok ? "accepted" : fault.reason ? fault.reason : "no reason");
    return 1;
  }
  return 0;
}

static int scalar_sum(object b) {
  mdk_vm_fault fault;
  mdk_vm_result result;
  mdk_vm_program *p = mdk_vm_load(b.bytes, b.size, &fault);
  if (!p) return 0;
  int ok = mdk_vm_run(p, 0, (mdk_vm_limits){4, 1, 5}, &result, &fault);
  if (ok) {
    ok = result.value == 169 && result.steps == 5 && result.peak_words == 4;
    mdk_vm_result_destroy(&result);
  }
  mdk_vm_program_destroy(p);
  return ok;
}

static int u64_sequence_case(const unsigned char *code, size_t length, const unsigned *offsets,
                             unsigned count, unsigned slots, mdk_vm_word expected) {
  object b = make_object(code, (unsigned)length, slots);
  mdk_vm_fault fault;
  mdk_vm_result result;
  mdk_vm_program *p = mdk_vm_load(b.bytes, b.size, &fault);
  if (!p) return 1;
  int ok = mdk_vm_run(p, 0, (mdk_vm_limits){4 + slots, 1, count}, &result, &fault);
  if (ok) {
    ok = result.value == expected && result.steps == count && result.peak_words == 4 + slots;
    mdk_vm_result_destroy(&result);
  }
  for (unsigned steps = 1; ok && steps < count; ++steps)
    ok = !mdk_vm_run(p, 0, (mdk_vm_limits){4 + slots, 1, steps}, &result, &fault) &&
         fault.function == 0 && fault.offset == offsets[steps] && fault.reason &&
         !strcmp(fault.reason, "VM instruction limit reached");
  ok = ok && !mdk_vm_run(p, 0, (mdk_vm_limits){3 + slots, 1, count}, &result, &fault) &&
       fault.stack_limit && fault.offset == 7;
  mdk_vm_program_destroy(p);
  if (!ok) fprintf(stderr, "U64 sequence changed value, stack height, or instruction offset\n");
  return !ok;
}

static int u64_sequences(void) {
  /* 42 - (42 + 42), first with a scalar truncate, then entering the add
     directly with three boxed operands. */
  const unsigned char straight[] = {
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_U64_TRUNCATE, MDK_BC_DUP,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_U64_TRUNCATE,
    MDK_BC_ADD, MDK_BC_KIND_U64, 0, 0, 0, MDK_BC_SUB, MDK_BC_KIND_U64, 0, 0, 0,
    MDK_BC_U64_TO_INT, MDK_BC_RETURN
  };
  const unsigned char jump[] = {
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_U64_TRUNCATE, MDK_BC_DUP, MDK_BC_DUP,
    MDK_BC_JUMP, 14, 0, 0, 0, MDK_BC_U64_TRUNCATE,
    MDK_BC_ADD, MDK_BC_KIND_U64, 0, 0, 0, MDK_BC_SUB, MDK_BC_KIND_U64, 0, 0, 0,
    MDK_BC_U64_TO_INT, MDK_BC_RETURN
  };
  const unsigned straight_offsets[] = {0, 5, 6, 7, 12, 13, 18, 23, 24};
  const unsigned jump_offsets[] = {0, 5, 6, 7, 8, 14, 19, 24, 25};
  unsigned char shift[] = {
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_U64_TRUNCATE, MDK_BC_DUP,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_U64_SHL, MDK_BC_SUB, MDK_BC_KIND_U64, 0, 0, 0,
    MDK_BC_U64_TO_INT, MDK_BC_RETURN
  };
  const unsigned shift_offsets[] = {0, 5, 6, 7, 12, 13, 18, 19};
  /* Keep zero in a local. Subtract it from 84, then shift left and right by
     two loaded counts. Subtraction checks the operand order after a load. */
  const unsigned char loaded[] = {
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_U64_TRUNCATE, MDK_BC_DUP,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_U64_SHR, MDK_BC_STORE_SLOT, 0, 0, 0, 0,
    MDK_BC_DUP, MDK_BC_ADD, MDK_BC_KIND_U64, 0, 0, 0,
    MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_SUB, MDK_BC_KIND_U64, 0, 0, 0,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_U64_SHL,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_U64_SHR, MDK_BC_U64_TO_INT, MDK_BC_RETURN
  };
  const unsigned loaded_offsets[] = {0, 5, 6, 7, 12, 13, 18, 19, 24, 29, 34, 39, 40, 45, 46, 47};
  /* The tagged result of 42 - (42 << 42), then 42 - (42 >> 42). */
  mdk_vm_word left = 2 * (42 - (INT64_C(42) << 42)) + 1;
  if (u64_sequence_case(shift, sizeof(shift), shift_offsets, 8, 0, left)) return 1;
  shift[12] = MDK_BC_U64_SHR;
  return u64_sequence_case(shift, sizeof(shift), shift_offsets, 8, 0, 85) ||
         u64_sequence_case(straight, sizeof(straight), straight_offsets, 9, 0, -83) ||
         u64_sequence_case(jump, sizeof(jump), jump_offsets, 9, 0, -83) ||
         u64_sequence_case(loaded, sizeof(loaded), loaded_offsets, 16, 1, 169);
}

static int scalar_sequence(void) {
  const unsigned char code[] = {
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_STORE_SLOT, 0, 0, 0, 0,
    MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_CONST, 0, 0, 0, 0,
    MDK_BC_ADD, MDK_BC_KIND_INT, 0, 0, 0, MDK_BC_RETURN
  };
  object b = make_object(code, sizeof(code), 1);
  mdk_vm_fault fault;
  mdk_vm_result result;
  mdk_vm_program *program = mdk_vm_load(b.bytes, b.size, &fault);
  if (!program) return 1;
  int ok = mdk_vm_run(program, 0, (mdk_vm_limits){4, 1, 6}, &result, &fault);
  if (ok) {
    ok = result.value == 169 && result.steps == 6 && result.peak_words == 4;
    mdk_vm_result_destroy(&result);
  }
  for (unsigned steps = 1; ok && steps <= 5; ++steps) {
    ok = !mdk_vm_run(program, 0, (mdk_vm_limits){4, 1, steps}, &result, &fault) &&
      fault.function == 0 && fault.offset == steps * 5 && fault.reason &&
      !strcmp(fault.reason, "VM instruction limit reached");
  }
  ok = ok && !mdk_vm_run(program, 0, (mdk_vm_limits){3, 1, 6}, &result, &fault) &&
    fault.function == 0 && fault.offset == 15 && fault.reason &&
    !strcmp(fault.reason, "VM stack limit reached");
  mdk_vm_program_destroy(program);
  /* Both interior instructions can be independent branch targets. */
  b.bytes[b.code + 5] = MDK_BC_JUMP;
  patch(&b, b.code + 6, 15);
  const unsigned char to_binary[] = {
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_DUP, MDK_BC_JUMP, 21, 0, 0, 0,
    MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_CONST, 0, 0, 0, 0,
    MDK_BC_ADD, MDK_BC_KIND_INT, 0, 0, 0, MDK_BC_RETURN
  };
  ok = ok && scalar_sum(b) && scalar_sum(make_object(to_binary, sizeof(to_binary), 1));
  if (!ok) fprintf(stderr, "scalar sequence changed a result, limit, or byte offset\n");
  return !ok;
}

static int integer_branch(unsigned comparison, int negate, int taken) {
  const unsigned char code[] = {
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_JUMP, 10, 0, 0, 0,
    MDK_BC_STORE_SLOT, 0, 0, 0, 0, MDK_BC_LOAD_SLOT, 0, 0, 0, 0,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_EQ, MDK_BC_KIND_INT, 0, 0, 0,
    MDK_BC_BRANCH_FALSE, 41, 0, 0, 0,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_RETURN,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_NEGATE, MDK_BC_KIND_INT, 0, 0, 0, MDK_BC_RETURN
  };
  object b = make_object(code, sizeof(code), 1);
  b.bytes[b.code + 25] = comparison;
  if (negate) {
    b.bytes[b.code + 5] = MDK_BC_NEGATE;
    patch(&b, b.code + 6, MDK_BC_KIND_INT);
  }
  mdk_vm_fault fault;
  mdk_vm_result result;
  mdk_vm_program *p = mdk_vm_load(b.bytes, b.size, &fault);
  if (!p) return 1;
  unsigned steps = taken ? 10 : 9;
  int ok = mdk_vm_run(p, 0, (mdk_vm_limits){4, 1, steps}, &result, &fault);
  if (ok) {
    ok = result.value == (taken ? -83 : 85) && result.steps == steps && result.peak_words == 4;
    mdk_vm_result_destroy(&result);
  }
  for (unsigned budget = 4; ok && budget <= 7; ++budget) {
    size_t offset = taken && budget == 7 ? 41 : 5 * budget;
    ok = !mdk_vm_run(p, 0, (mdk_vm_limits){4, 1, budget}, &result, &fault) &&
      fault.offset == offset && fault.reason && !strcmp(fault.reason, "VM instruction limit reached");
  }
  ok = ok && !mdk_vm_run(p, 0, (mdk_vm_limits){3, 1, steps}, &result, &fault) &&
    fault.stack_limit && fault.offset == 20;
  mdk_vm_program_destroy(p);
  /* A jump directly to the branch must still check its own operand. */
  b.bytes[b.code + 5] = MDK_BC_JUMP;
  patch(&b, b.code + 6, 30);
  if (!ok) fprintf(stderr, "integer branch %u (negate %d) changed result or limits\n", comparison, negate);
  return !ok || run_fault(b, (mdk_vm_limits){4, 1, 10}, "branch operand is not Bool");
}

/* A listing of instructions and the byte offset of each. */
typedef struct { unsigned char code[160]; unsigned size, starts[48], count; } listing;
static unsigned emit(listing *l, unsigned opcode, int operands, unsigned first) {
  l->starts[l->count] = l->size;
  l->code[l->size++] = (unsigned char)opcode;
  for (int i = 0; i < operands; ++i) {
    unsigned value = i ? 0 : first;
    for (unsigned b = 0; b < 4; ++b) l->code[l->size++] = (unsigned char)(value >> (8 * b));
  }
  return l->count++;
}
static void aim(listing *l, unsigned branch, unsigned target) {
  unsigned at = l->starts[branch] + 1, value = l->starts[target];
  for (unsigned b = 0; b < 4; ++b) l->code[at + b] = (unsigned char)(value >> (8 * b));
}

/* `trace` lists the instructions a run executes, in order. The run returns
   `expected` after exactly that many steps at exactly `peak` words; a step
   limit of k stops it at the k-th traced instruction after the first, and a
   word limit one below the peak stops it at instruction `tight`. `fused`
   lists instructions and the opcode the loader gives each. */
static int slot_case(const char *name, const listing *l, unsigned slots, const unsigned *trace,
                     unsigned steps, mdk_vm_word expected, size_t peak, unsigned tight,
                     const unsigned (*fused)[2], unsigned fused_count) {
  object b = make_object(l->code, l->size, slots);
  mdk_vm_fault fault;
  mdk_vm_result result;
  mdk_vm_program *p = mdk_vm_load(b.bytes, b.size, &fault);
  if (!p) { fprintf(stderr, "slot sequence %s refused: %s\n", name, fault.reason); return 1; }
  int ok = 1;
  for (unsigned i = 0; ok && i < fused_count; ++i)
    ok = p->functions[0].code[l->starts[fused[i][0]]] == fused[i][1];
  if (!ok) fprintf(stderr, "slot sequence %s: an instruction has another opcode\n", name);
  ok = ok && mdk_vm_run(p, 0, (mdk_vm_limits){peak, 1, steps}, &result, &fault);
  if (ok) {
    ok = result.value == expected && result.steps == steps && result.peak_words == peak;
    mdk_vm_result_destroy(&result);
  }
  for (unsigned limit = 1; ok && limit < steps; ++limit)
    ok = !mdk_vm_run(p, 0, (mdk_vm_limits){peak, 1, limit}, &result, &fault) &&
         fault.function == 0 && fault.offset == l->starts[trace[limit]] && fault.reason &&
         !strcmp(fault.reason, "VM instruction limit reached");
  ok = ok && !mdk_vm_run(p, 0, (mdk_vm_limits){peak - 1, 1, steps}, &result, &fault) &&
       fault.stack_limit && fault.offset == l->starts[tight];
  mdk_vm_program_destroy(p);
  if (!ok) fprintf(stderr, "slot sequence %s changed a result, limit, or byte offset\n", name);
  return !ok;
}

static int slot_sequences(void) {
  int failed = 0;
  {
    /* Copy a slot, add two slots, then add a slot to the top of the stack. */
    listing l = {0};
    emit(&l, MDK_BC_CONST, 1, 0); emit(&l, MDK_BC_STORE_SLOT, 1, 0);
    unsigned move = emit(&l, MDK_BC_LOAD_SLOT, 1, 0); emit(&l, MDK_BC_STORE_SLOT, 1, 1);
    unsigned both = emit(&l, MDK_BC_LOAD_SLOT, 1, 0);
    unsigned second = emit(&l, MDK_BC_LOAD_SLOT, 1, 1); emit(&l, MDK_BC_ADD, 1, MDK_BC_KIND_INT);
    unsigned right = emit(&l, MDK_BC_LOAD_SLOT, 1, 1); emit(&l, MDK_BC_ADD, 1, MDK_BC_KIND_INT);
    emit(&l, MDK_BC_RETURN, 0, 0);
    const unsigned trace[] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9};
    const unsigned fused[][2] = {{move, MDK_VM_SLOT_MOVE}, {both, MDK_VM_SLOT_SLOT_INT},
                                 {second, MDK_VM_SLOT_INT_RIGHT}, {right, MDK_VM_SLOT_INT_RIGHT}};
    failed |= slot_case("sum", &l, 2, trace, 10, 2 * 126 + 1, 5, second, fused, 4);
  }
  {
    /* A jump into a sequence runs the instructions after its first. */
    listing l = {0};
    emit(&l, MDK_BC_CONST, 1, 0); emit(&l, MDK_BC_STORE_SLOT, 1, 0);
    emit(&l, MDK_BC_CONST, 1, 0);
    unsigned jump = emit(&l, MDK_BC_JUMP, 1, 0);
    unsigned both = emit(&l, MDK_BC_LOAD_SLOT, 1, 0);
    unsigned second = emit(&l, MDK_BC_LOAD_SLOT, 1, 0); emit(&l, MDK_BC_ADD, 1, MDK_BC_KIND_INT);
    emit(&l, MDK_BC_RETURN, 0, 0);
    aim(&l, jump, second);
    const unsigned trace[] = {0, 1, 2, 3, 5, 6, 7};
    const unsigned fused[][2] = {{both, MDK_VM_SLOT_SLOT_INT}, {second, MDK_VM_SLOT_INT_RIGHT}};
    failed |= slot_case("entered", &l, 1, trace, 7, 2 * 84 + 1, 4, second, fused, 2);
  }
  {
    /* Test a list twice, read its head into a slot and its tail onto the
       stack, and add the head to itself. */
    listing l = {0};
    emit(&l, MDK_BC_CONST, 1, 0);
    unsigned nil = emit(&l, MDK_BC_NIL, 0, 0);
    emit(&l, MDK_BC_CONS, 0, 0); emit(&l, MDK_BC_STORE_SLOT, 1, 0);
    unsigned empty = emit(&l, MDK_BC_LOAD_SLOT, 1, 0); emit(&l, MDK_BC_TEST_NIL, 0, 0);
    unsigned to_cons = emit(&l, MDK_BC_BRANCH_FALSE, 1, 0);
    unsigned other = emit(&l, MDK_BC_CONST, 1, 0); emit(&l, MDK_BC_RETURN, 0, 0);
    unsigned cons = emit(&l, MDK_BC_LOAD_SLOT, 1, 0); emit(&l, MDK_BC_TEST_CONS, 0, 0);
    unsigned not_cons = emit(&l, MDK_BC_BRANCH_FALSE, 1, 0);
    unsigned head = emit(&l, MDK_BC_LOAD_SLOT, 1, 0); emit(&l, MDK_BC_FIELD_GET, 1, 0);
    emit(&l, MDK_BC_STORE_SLOT, 1, 1);
    unsigned tail = emit(&l, MDK_BC_LOAD_SLOT, 1, 0); emit(&l, MDK_BC_FIELD_GET, 1, 1);
    emit(&l, MDK_BC_TEST_NIL, 0, 0);
    unsigned not_nil = emit(&l, MDK_BC_BRANCH_FALSE, 1, 0);
    unsigned twice = emit(&l, MDK_BC_LOAD_SLOT, 1, 1);
    emit(&l, MDK_BC_LOAD_SLOT, 1, 1); emit(&l, MDK_BC_ADD, 1, MDK_BC_KIND_INT);
    emit(&l, MDK_BC_RETURN, 0, 0);
    aim(&l, to_cons, cons); aim(&l, not_cons, other); aim(&l, not_nil, other);
    const unsigned trace[] = {0, 1, 2, 3, 4, 5, 6, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22};
    const unsigned fused[][2] = {{empty, MDK_VM_SLOT_TEST_BRANCH}, {cons, MDK_VM_SLOT_TEST_BRANCH},
                                 {head, MDK_VM_SLOT_FIELD_STORE}, {tail, MDK_VM_SLOT_FIELD},
                                 {twice, MDK_VM_SLOT_SLOT_INT}};
    failed |= slot_case("list", &l, 2, trace, 21, 2 * 84 + 1, 5, nil, fused, 5);
  }
  {
    /* Test a slot against a literal and a tuple's size, taking one branch
       and not the other, with two loads in a row before the tuple. */
    listing l = {0};
    emit(&l, MDK_BC_CONST, 1, 0); emit(&l, MDK_BC_STORE_SLOT, 1, 0);
    unsigned literal = emit(&l, MDK_BC_LOAD_SLOT, 1, 0); emit(&l, MDK_BC_TEST_LITERAL, 1, 0);
    unsigned not_literal = emit(&l, MDK_BC_BRANCH_FALSE, 1, 0);
    unsigned pair = emit(&l, MDK_BC_LOAD_SLOT, 1, 0);
    unsigned last = emit(&l, MDK_BC_LOAD_SLOT, 1, 0);
    emit(&l, MDK_BC_TUPLE, 1, 2); emit(&l, MDK_BC_STORE_SLOT, 1, 1);
    unsigned two = emit(&l, MDK_BC_LOAD_SLOT, 1, 1); emit(&l, MDK_BC_TEST_TUPLE, 1, 2);
    unsigned not_two = emit(&l, MDK_BC_BRANCH_FALSE, 1, 0);
    unsigned three = emit(&l, MDK_BC_LOAD_SLOT, 1, 1); emit(&l, MDK_BC_TEST_TUPLE, 1, 9);
    unsigned not_three = emit(&l, MDK_BC_BRANCH_FALSE, 1, 0);
    unsigned other = emit(&l, MDK_BC_NIL, 0, 0); emit(&l, MDK_BC_RETURN, 0, 0);
    unsigned field = emit(&l, MDK_BC_LOAD_SLOT, 1, 1); emit(&l, MDK_BC_FIELD_GET, 1, 1);
    emit(&l, MDK_BC_RETURN, 0, 0);
    aim(&l, not_literal, other); aim(&l, not_two, other); aim(&l, not_three, field);
    const unsigned trace[] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 17, 18, 19};
    const unsigned fused[][2] = {{literal, MDK_VM_SLOT_TEST_BRANCH}, {pair, MDK_VM_SLOT_PAIR},
                                 {last, MDK_BC_LOAD_SLOT}, {two, MDK_VM_SLOT_TEST_BRANCH},
                                 {three, MDK_VM_SLOT_TEST_BRANCH}, {field, MDK_VM_SLOT_FIELD}};
    failed |= slot_case("tuple", &l, 2, trace, 18, 2 * 42 + 1, 5, last, fused, 6);
  }
  return failed;
}

static int native_layout(object b, unsigned array_length) {
  mdk_vm_fault fault;
  mdk_vm_result result;
  mdk_vm_program *program = mdk_vm_load(b.bytes, b.size, &fault);
  if (!program) return 1;
  int ok = mdk_vm_run(program, 0, (mdk_vm_limits){100, 100, 100}, &result, &fault);
  mdk_vm_program_destroy(program);
  if (!ok) return 1;
  GC_gcollect();
  long long *cell = (long long *)(uintptr_t)result.value;
  ok = result.root && cell[1] == 85;
  if (!array_length) ok = ok && cell[0] == MDK_TAG_CONS && mdk_list_index(result.value, 1) == 85;
  else ok = ok && cell[MDK_ARRAY_LENGTH_SLOT] == array_length && cell[MDK_ARRAY_ELEMENTS_SLOT] == 85;
  mdk_vm_result_destroy(&result);
  if (!ok) fprintf(stderr, "VM aggregate disagrees with native layout\n");
  return !ok;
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
  if (mdk_vm_run(program, 0, (mdk_vm_limits){100, 100, 1}, &result, &fault) ||
      !fault.reason || strcmp(fault.reason, "VM instruction limit reached") ||
      fault.function != 0 || fault.offset != 5) {
    fprintf(stderr, "budget fault did not name the pending return instruction\n");
    mdk_vm_program_destroy(program); return 1;
  }
  int ok = mdk_vm_run(program, 0, limits, &result, &fault);
  mdk_vm_program_destroy(program);
  if (!ok || result.value != 85 || result.peak_frames != 1 || result.peak_words != 2) {
    fprintf(stderr, "copied object did not return 42\n"); return 1;
  }
  valid = changed;
  const unsigned char text[] = {'h', 0, 0xc3, 0xa9, 'x'};
  changed.bytes[changed.constant] = 1;
  patch(&changed, changed.constant + 1, sizeof(text));
  memcpy(changed.bytes + changed.constant + 5, text, sizeof(text));
  program = mdk_vm_load(changed.bytes, changed.size, &fault);
  if (!program || !mdk_vm_run(program, 0, limits, &result, &fault)) {
    fprintf(stderr, "UTF-8 text object did not execute\n");
    mdk_vm_program_destroy(program); return 1;
  }
  mdk_vm_program_destroy(program);
  GC_gcollect();
  long long native_text = mdk_str_lit((const char *)text, sizeof(text));
  long long *text_cell = (long long *)(uintptr_t)result.value;
  if (!result.root || !mdk_vm_string(result.value) || text_cell[1] != 5 || text_cell[2] != 4 ||
      mdk_string_eq(result.value, native_text) != 3) {
    fprintf(stderr, "VM string disagrees with native UTF-8 layout\n");
    mdk_vm_result_destroy(&result); return 1;
  }
  mdk_vm_result_destroy(&result);
  changed.bytes[changed.constant + 7] = 0xc0;
  if (rejected(changed, "invalid UTF-8 string constant")) return 1;
  changed = valid;
  patch(&changed, 4, 1);
  if (rejected(changed, "incompatible object format")) return 1;
  changed = valid; patch(&changed, 8, MDK_BC_ISA_VERSION + 1);
  if (rejected(changed, "incompatible instruction set")) return 1;
  changed = valid; patch(&changed, 12, MDK_ABI_VERSION + 1);
  if (rejected(changed, "incompatible native ABI")) return 1;
  changed = valid; patch(&changed, changed.code + 1, 1);
  if (rejected(changed, "constant index out of bounds")) return 1;
  changed = valid; changed.bytes[changed.code] = MDK_BC_FIELD_UPDATE;
  if (rejected(changed, "unsupported opcode")) return 1;
  changed = valid;
  for (unsigned opcode = MDK_BC_OPCODE_COUNT; opcode <= UINT8_MAX; ++opcode) {
    changed.bytes[changed.code] = (unsigned char)opcode;
    if (rejected(changed, "unsupported opcode")) return 1;
  }
  if (scalar_sequence() || u64_sequences() || slot_sequences()) return 1;
  if (integer_branch(MDK_BC_EQ, 0, 0) || integer_branch(MDK_BC_NE, 0, 1) ||
      integer_branch(MDK_BC_LT, 1, 0) || integer_branch(MDK_BC_LE, 0, 0) ||
      integer_branch(MDK_BC_GT, 1, 1) || integer_branch(MDK_BC_GE, 0, 0)) return 1;
  changed = valid; changed.bytes[changed.code] = MDK_BC_CLOSURE;
  if (rejected(changed, "truncated instruction")) return 1;
  changed = valid; changed.bytes[changed.constant + 1] = 8;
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
  if (run_fault(changed, limits, "VM entry requires a closure")) return 1;
  changed = valid; patch(&changed, changed.arguments, 1);
  if (rejected(changed, "invalid function frame or empty code")) return 1;
  changed = valid; changed.bytes[changed.site] = 1;
  if (rejected(changed, "truncated object")) return 1;
  changed = valid; changed.bytes[changed.size - 1] = 1;
  if (rejected(changed, "truncated object")) return 1;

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
  /* A nullary tail call must clear the local from the previous activation.
     If 42 survives, the second iteration returns instead of looping. */
  const unsigned char fresh_local[] = {
    MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_TEST_LITERAL, 0, 0, 0, 0,
    MDK_BC_BRANCH_FALSE, 21, 0, 0, 0, MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_RETURN,
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_STORE_SLOT, 0, 0, 0, 0,
    MDK_BC_TAIL_EXACT, 0, 0, 0, 0, 0, 0, 0, 0
  };
  if (run_fault(make_object(fresh_local, sizeof(fresh_local), 1),
                (mdk_vm_limits){3, 1, 13}, "VM instruction limit reached")) return 1;
  const unsigned char recurse[] = {MDK_BC_CALL_EXACT, 0, 0, 0, 0, 0, 0, 0, 0, MDK_BC_RETURN};
  changed = make_object(recurse, sizeof(recurse), 1);
  patch(&changed, changed.arguments, 1);
  if (rejected(changed, "call arity disagrees with target")) return 1;
  if (run_fault(make_object(recurse, sizeof(recurse), 0), (mdk_vm_limits){100, 8, 100},
                "VM stack limit reached")) return 1;
  const unsigned char tail[] = {MDK_BC_TAIL_EXACT, 0, 0, 0, 0, 0, 0, 0, 0};
  if (run_fault(make_object(tail, sizeof(tail), 0), (mdk_vm_limits){1, 1, 100},
                "VM instruction limit reached")) return 1;
  if (run_fault(valid, (mdk_vm_limits){0, 1, 100}, "invalid VM stack limits")) return 1;
  if (run_fault(make_object(returning, sizeof(returning), 2), (mdk_vm_limits){1, 1, 100},
                "VM stack limit reached")) return 1;
  const unsigned char uninitialized[] = {MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_RETURN};
  if (run_fault(make_object(uninitialized, sizeof(uninitialized), 1), limits, "VM result is not a value")) return 1;
  const unsigned char bad_field[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_FIELD_GET, 0, 0, 0, 0, MDK_BC_RETURN};
  if (run_fault(make_object(bad_field, sizeof(bad_field), 0), limits, "invalid field projection")) return 1;
  const unsigned char bad_index[] = {
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_CONST, 0, 0, 0, 0,
    MDK_BC_ARRAY, 1, 0, 0, 0, MDK_BC_ARRAY_GET_UNSAFE, MDK_BC_RETURN
  };
  if (run_fault(make_object(bad_index, sizeof(bad_index), 0), limits, "array index out of bounds")) return 1;
  const unsigned char empty_cell[] = {MDK_BC_CELL_NEW, MDK_BC_CELL_GET, MDK_BC_RETURN};
  changed = make_object(empty_cell, sizeof(empty_cell), 0);
  program = mdk_vm_load(changed.bytes, changed.size, &fault);
  if (!program || !mdk_vm_run(program, 0, limits, &result, &fault) || result.value != 1) return 1;
  mdk_vm_result_destroy(&result); mdk_vm_program_destroy(program);
  const unsigned char bad_cell[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_CELL_GET, MDK_BC_RETURN};
  if (run_fault(make_object(bad_cell, sizeof(bad_cell), 0), limits, "invalid reference cell")) return 1;
  const unsigned char bad_partial[] = {MDK_BC_CALL_PARTIAL, 0, 0, 0, 0, 0, 0, 0, 0, MDK_BC_RETURN};
  if (rejected(make_object(bad_partial, sizeof(bad_partial), 0), "call mode disagrees with target arity")) return 1;
  const unsigned char bad_over[] = {MDK_BC_CALL_OVER, 0, 0, 0, 0, 0, 0, 0, 0, MDK_BC_RETURN};
  if (rejected(make_object(bad_over, sizeof(bad_over), 0), "call mode disagrees with target arity")) return 1;
  const unsigned char bad_dynamic[] = {
    MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_CALL_DYNAMIC, 0, 0, 0, 0, MDK_BC_RETURN
  };
  if (run_fault(make_object(bad_dynamic, sizeof(bad_dynamic), 0), limits,
                "dynamic target is not a local VM callable")) return 1;
  const unsigned char bad_dynamic_arity[] = {
    MDK_BC_CLOSURE, 0, 0, 0, 0, 0, 0, 0, 0, MDK_BC_CONST, 0, 0, 0, 0,
    MDK_BC_CALL_DYNAMIC, 1, 0, 0, 0, MDK_BC_RETURN
  };
  if (run_fault(make_object(bad_dynamic_arity, sizeof(bad_dynamic_arity), 0), limits,
                "VM instruction limit reached")) return 1;
  const unsigned char list[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_NIL, MDK_BC_CONS, MDK_BC_RETURN};
  if (native_layout(make_object(list, sizeof(list), 0), 0)) return 1;
  const unsigned lengths[] = {1, 61, 62, 63, 80};
  for (size_t i = 0; i < sizeof(lengths) / sizeof(*lengths); ++i) {
    unsigned count = lengths[i];
    object code = {0};
    byte(&code, MDK_BC_CONST); word(&code, 0);
    for (unsigned j = 1; j < count; ++j) byte(&code, MDK_BC_DUP);
    byte(&code, MDK_BC_ARRAY); word(&code, count); byte(&code, MDK_BC_RETURN);
    if (native_layout(make_object(code.bytes, (unsigned)code.size, 0), count)) return 1;
  }
  return 0;
}
