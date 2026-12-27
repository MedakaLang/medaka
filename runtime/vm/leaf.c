#include "leaf.h"
#include "budget.h"
#include "closure.h"
#include "constructor.h"
#include "dictionary.h"
#include "number.h"
#include "scalar.h"
#include "value.h"
#include <gc.h>
#include <string.h>

extern long long mdk_nil(void);
extern long long mdk_string_eq(long long, long long);
extern long long mdk_string_append(long long, long long);
extern long long mdk_string_compare_raw(long long, long long);

int mdk_vm_leaf_instruction(const mdk_vm_program *program, const unsigned char *code) {
  switch (*code) {
    case MDK_BC_CONST: case MDK_BC_LOAD_SLOT: case MDK_BC_STORE_SLOT: case MDK_BC_LOAD_CAPTURE:
    case MDK_BC_DROP: case MDK_BC_DUP: case MDK_BC_GLOBAL_GET: case MDK_BC_CELL_GET:
    case MDK_BC_CONSTRUCTOR: case MDK_BC_TUPLE: case MDK_BC_CONS: case MDK_BC_NIL:
    case MDK_BC_FIELD_GET: case MDK_BC_JUMP: case MDK_BC_BRANCH_FALSE: case MDK_BC_SWITCH_HEADER:
    case MDK_BC_SOME_PAYLOAD:
    case MDK_BC_TEST_TAG: case MDK_BC_TEST_TUPLE: case MDK_BC_TEST_CONS: case MDK_BC_TEST_NIL:
    case MDK_BC_TEST_UNIT: case MDK_BC_NOT: case MDK_BC_RETURN:
    /* The run stops here, and the trap is raised by an execution. */
    case MDK_BC_MATCH_FAIL: case MDK_BC_LET_REFUTED:
    case MDK_BC_APPEND: case MDK_BC_APPEND_SEQUENCE: case MDK_BC_CHAR_CODE:
    case MDK_BC_STRING_LENGTH: case MDK_BC_STRING_BYTE_LENGTH:
    case MDK_BC_ARRAY_LENGTH: case MDK_BC_ARRAY_GET_UNSAFE: case MDK_BC_ARRAY_INDEX:
      return 1;
    case MDK_BC_EXTERN_CALL: return program->references[mdk_vm_u32(code + 1)].external->total;
    case MDK_BC_TEST_LITERAL: {
      mdk_vm_word literal = program->constants[mdk_vm_u32(code + 1)].value;
      return (literal & 1) || mdk_vm_string(literal);
    }
    case MDK_BC_DIV: case MDK_BC_DIV_CHECKED: case MDK_BC_REM: case MDK_BC_REM_CHECKED:
    case MDK_BC_NEGATE: case MDK_BC_NEGATE_CHECKED:
      return mdk_vm_u32(code + 1) == MDK_BC_KIND_INT;
    case MDK_BC_ADD: case MDK_BC_ADD_CHECKED: case MDK_BC_SUB: case MDK_BC_SUB_CHECKED:
    case MDK_BC_MUL: case MDK_BC_MUL_CHECKED:
    case MDK_BC_EQ: case MDK_BC_NE: case MDK_BC_LT: case MDK_BC_LE: case MDK_BC_GT: case MDK_BC_GE:
      /* The loader renames U64 arithmetic when it marks sequences. */
      return mdk_vm_u32(code + 1) != MDK_BC_KIND_U64;
    default: return 0;
  }
}

/* An operation of two tagged words, or 0 where it would trap or a word is not
   a scalar. */
static inline int int_binary(unsigned opcode, mdk_vm_word left, mdk_vm_word right, mdk_vm_word *result) {
  if (!(left & right & 1)) return 0;
  long long a = left >> 1, b = right >> 1;
  switch (opcode) {
    case MDK_BC_ADD: case MDK_BC_ADD_CHECKED: return !__builtin_add_overflow(left, right - 1, result);
    case MDK_BC_SUB: case MDK_BC_SUB_CHECKED: return !__builtin_sub_overflow(left, right - 1, result);
    case MDK_BC_MUL: case MDK_BC_MUL_CHECKED:
      if (__builtin_mul_overflow(a, right - 1, result)) return 0;
      *result |= 1;
      return 1;
    case MDK_BC_DIV: case MDK_BC_DIV_CHECKED:
      if (!b || (a == MDK_VM_INT_LOW && b == -1)) return 0;
      *result = mdk_vm_tag(a / b);
      return 1;
    case MDK_BC_REM: case MDK_BC_REM_CHECKED:
      if (!b) return 0;
      *result = mdk_vm_tag(a % b);
      return 1;
    default: *result = mdk_vm_compare(opcode, left, right); return 1;
  }
}

static int typed_binary(unsigned opcode, unsigned kind, mdk_vm_word left, mdk_vm_word right,
                        mdk_vm_word *result) {
  if (kind == MDK_BC_KIND_STRING) {
    if (!mdk_vm_string(left) || !mdk_vm_string(right)) return 0;
    *result = mdk_vm_compare(opcode, mdk_string_compare_raw(left, right), 0);
    return 1;
  }
  if (kind == MDK_BC_KIND_U64 || opcode == MDK_BC_DIV || opcode == MDK_BC_DIV_CHECKED ||
      opcode == MDK_BC_REM || opcode == MDK_BC_REM_CHECKED) return 0;
  if (kind <= MDK_BC_KIND_I64) return mdk_vm_number_binary(opcode, kind, left, right, result);
  return int_binary(opcode, left, right, result);
}

/* A try that stops costs a second start and a copy of its words, and one that
   finishes saves an execution's start. */
enum { MISS = 4, MISSED = 256 };

/* Where the thread's last stopped leaf run left off, until the execution that
   goes on from it takes it. In a block the collector scans, since building that
   execution's stack allocates; the words past `count` are zero. */
static _Thread_local mdk_vm_leaf_stop *stopped_run;

/* Keep the words a run stopped with, laid out as a frame's: the closure is
   between the locals and the operands. */
static int keep_stop(mdk_vm_word *words, uint32_t slots, size_t count, mdk_vm_word closure, size_t pc) {
  mdk_vm_leaf_stop *stop = stopped_run;
  if (!stop && !(stop = stopped_run = GC_malloc_uncollectable(sizeof(*stop)))) return 0;
  size_t left = stop->count;
  stop->pc = pc;
  stop->count = count + 1;
  mdk_vm_move_down(stop->words, words, slots);
  stop->words[slots] = closure;
  mdk_vm_move_down(stop->words + slots + 1, words + slots, count - slots);
  for (size_t i = count + 1; i < left; ++i) stop->words[i] = 0;
  /* This C frame is under the execution's, which would keep its words alive. */
  memset(words, 0, MDK_VM_LEAF_WORDS * sizeof(*words));
  __asm__ volatile("" : : "r"(words) : "memory");
  return 1;
}

int mdk_vm_leaf_resume(mdk_vm_stack *stack, uint32_t entry, uint32_t slots) {
  mdk_vm_leaf_stop *stop = stopped_run;
  if (!mdk_vm_stack_grow(stack, stop->count) ||
      !mdk_vm_stack_frame(stack, (mdk_vm_frame){entry, stop->pc, 0, (size_t)slots + 1})) return 0;
  mdk_vm_move_down(stack->words, stop->words, stop->count);
  for (size_t i = 0; i < stop->count; ++i) stop->words[i] = 0;
  stop->count = 0;
  return 1;
}

static mdk_vm_leaf_outcome leaf_run(const mdk_vm_program *program, const mdk_vm_function *function, mdk_vm_word closure,
                    const mdk_vm_word *arguments, mdk_vm_word *result) {
  mdk_vm_budget *caller = mdk_vm_budget_checkpoint();
  if (!caller) return MDK_VM_LEAF_REFUSED;
  mdk_vm_stack *stack = caller->stack;
  if (stack->word_limit - stack->word_count < function->leaf_words ||
      stack->frame_limit == stack->frame_count ||
      caller->deadline - caller->root->steps < function->leaf_steps) return MDK_VM_LEAF_REFUSED;
  /* The collector scans the C stack. */
  mdk_vm_word words[MDK_VM_LEAF_WORDS];
  uint32_t slots = function->slots, count = function->arguments;
  mdk_vm_move_down(words, arguments, count);
  for (uint32_t i = count; i < slots; ++i) words[i] = 0;
  /* `begun` is `top` before the instruction at `pc`. */
  mdk_vm_word *top = words + slots, *peak = top, *begun;
  const unsigned char *pc = function->code, *next;
  /* The application itself is a step. */
  uint64_t steps = 1;
  mdk_vm_word value;
#define OPERAND() mdk_vm_u32(pc + 1)
  for (;;) {
    unsigned opcode = *pc;
    begun = top;
    ++steps;
    switch (opcode) {
      case MDK_BC_CONST: value = program->constants[OPERAND()].value; pc += 5; break;
      /* A marked sequence starts with a load and keeps the rest as it was. */
      case MDK_BC_LOAD_SLOT: case MDK_VM_SLOT_CONST_INT: case MDK_VM_SLOT_INT_BRANCH:
      case MDK_VM_SLOT_MOVE: case MDK_VM_SLOT_PAIR: case MDK_VM_SLOT_FIELD:
      case MDK_VM_SLOT_FIELD_STORE: case MDK_VM_SLOT_TEST_BRANCH: case MDK_VM_SLOT_SLOT_INT:
      case MDK_VM_SLOT_INT_RIGHT:
        value = words[OPERAND()]; pc += 5; break;
      case MDK_BC_LOAD_CAPTURE:
        value = ((const mdk_vm_word *)(uintptr_t)closure)[MDK_VM_CAPTURE_START + OPERAND()]; pc += 5; break;
      case MDK_BC_GLOBAL_GET: {
        const mdk_vm_reference *ref = program->references + OPERAND();
        if (ref->cell ? !*ref->cell : !ref->global->written) goto stopped;
        value = ref->cell ? *ref->cell : ref->global->value;
        pc += 5;
        break;
      }
      case MDK_BC_NIL: value = mdk_nil(); pc += 1; break;
      case MDK_BC_DUP: value = top[-1]; pc += 1; break;
      case MDK_BC_STORE_SLOT: words[OPERAND()] = *--top; pc += 5; continue;
      case MDK_BC_DROP: --top; pc += 1; continue;
      /* A jump back is a loop, whose steps have no bound here. */
      case MDK_BC_JUMP:
        next = function->code + OPERAND();
        if (next <= pc) goto stopped;
        pc = next;
        continue;
      case MDK_BC_BRANCH_FALSE:
        value = *--top;
        if (value != 1 && value != 3) goto stopped;
        next = value == 1 ? function->code + OPERAND() : pc + 5;
        if (next <= pc) goto stopped;
        pc = next;
        continue;
      case MDK_BC_SWITCH_HEADER:
        next = function->code + mdk_vm_switch_target(program->constants[OPERAND()].table, *--top);
        if (next <= pc) goto stopped;
        pc = next;
        continue;
      case MDK_BC_NOT:
        if (top[-1] != 1 && top[-1] != 3) goto stopped;
        top[-1] ^= 2; pc += 1; continue;
      case MDK_BC_NEGATE: case MDK_BC_NEGATE_CHECKED:
        if (OPERAND() != MDK_BC_KIND_INT || !(top[-1] & 1) || top[-1] >> 1 == MDK_VM_INT_LOW) goto stopped;
        top[-1] = mdk_vm_tag(-(top[-1] >> 1));
        pc += opcode == MDK_BC_NEGATE ? 5 : 9;
        continue;
      case MDK_BC_TEST_UNIT: top[-1] = top[-1] == 1 ? 3 : 1; pc += 1; continue;
      case MDK_BC_TEST_NIL: top[-1] = top[-1] == mdk_nil() ? 3 : 1; pc += 1; continue;
      case MDK_BC_TEST_CONS: top[-1] = mdk_vm_cons(top[-1]) ? 3 : 1; pc += 1; continue;
      case MDK_BC_TEST_TUPLE: top[-1] = mdk_vm_tuple(top[-1], OPERAND()) ? 3 : 1; pc += 5; continue;
      case MDK_BC_TEST_TAG:
        top[-1] = mdk_vm_constructor_test(top[-1],
          program->references[program->constants[OPERAND()].reference].constructor) ? 3 : 1;
        pc += 5;
        continue;
      case MDK_BC_TEST_LITERAL: {
        mdk_vm_word literal = program->constants[OPERAND()].value;
        if (literal & 1) top[-1] = top[-1] == literal ? 3 : 1;
        else if (!mdk_vm_string(literal)) goto stopped;
        else top[-1] = mdk_vm_string(top[-1]) ? mdk_string_eq(top[-1], literal) : 1;
        pc += 5;
        continue;
      }
      case MDK_BC_CELL_GET: {
        const mdk_vm_word *cell = mdk_vm_heap_cell(top[-1], 2);
        if (!cell || cell[0] != MDK_REF_TAG) goto stopped;
        top[-1] = cell[1]; pc += 1;
        continue;
      }
      case MDK_BC_FIELD_GET: {
        uint32_t field = OPERAND();
        if (!mdk_vm_project_field(program, top[-1], field, &value) &&
            !mdk_vm_dictionary_field(program, top[-1], field, 0, &value)) goto stopped;
        top[-1] = value; pc += 5;
        continue;
      }
      case MDK_BC_SOME_PAYLOAD:
        if (!mdk_vm_some_payload(top[-1], &value)) goto stopped;
        top[-1] = value; pc += 1;
        continue;
      case MDK_BC_EXTERN_CALL: {
        const mdk_vm_extern *external = program->references[OPERAND()].external;
        uint32_t taken = mdk_vm_u32(pc + 5);
        if (!external->total || !external->invoke(top - taken, &value, NULL)) goto stopped;
        top -= taken; pc += 13;
        break;
      }
      case MDK_BC_APPEND: case MDK_BC_APPEND_SEQUENCE: {
        mdk_vm_word left = top[-2], right = top[-1];
        if (!mdk_vm_string(left) || !mdk_vm_string(right) ||
            ((const mdk_vm_word *)(uintptr_t)left)[1] >
              MDK_VM_INT_HIGH - ((const mdk_vm_word *)(uintptr_t)right)[1]) goto stopped;
        *--top = 0;
        top[-1] = mdk_string_append(left, right);
        pc += opcode == MDK_BC_APPEND ? 5 : 1;
        continue;
      }
      case MDK_BC_CHAR_CODE: {
        long long code = top[-1] >> 1;
        if (!(top[-1] & 1) || code < 0 || code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff)) goto stopped;
        pc += 1;
        continue;
      }
      case MDK_BC_STRING_LENGTH: case MDK_BC_STRING_BYTE_LENGTH:
        if (!mdk_vm_string(top[-1])) goto stopped;
        top[-1] = mdk_vm_tag(((const mdk_vm_word *)(uintptr_t)top[-1])[opcode == MDK_BC_STRING_LENGTH ? 2 : 1]);
        pc += 1;
        continue;
      case MDK_BC_ARRAY_LENGTH: {
        size_t length;
        if (!mdk_vm_array(top[-1], &length)) goto stopped;
        top[-1] = mdk_vm_tag((long long)length);
        pc += 1;
        continue;
      }
      case MDK_BC_ARRAY_GET_UNSAFE: case MDK_BC_ARRAY_INDEX: {
        mdk_vm_word array = top[opcode == MDK_BC_ARRAY_INDEX ? -2 : -1];
        mdk_vm_word index = top[opcode == MDK_BC_ARRAY_INDEX ? -1 : -2];
        size_t length;
        if (!mdk_vm_array(array, &length) || !(index & 1) || index < 0 ||
            (uint64_t)(index >> 1) >= length) goto stopped;
        *--top = 0;
        top[-1] = ((const mdk_vm_word *)(uintptr_t)array)[(size_t)(index >> 1) + 1];
        pc += opcode == MDK_BC_ARRAY_INDEX ? 5 : 1;
        continue;
      }
      case MDK_BC_CONS:
        value = mdk_vm_make_cell(MDK_TAG_CONS, 2, top - 2);
        if (!value) goto stopped;
        top -= 2; pc += 1;
        break;
      case MDK_BC_TUPLE: {
        uint32_t fields = OPERAND();
        value = mdk_vm_make_cell(MDK_TUPLE_TAG, fields, top - fields);
        if (!value) goto stopped;
        top -= fields; pc += 5;
        break;
      }
      case MDK_BC_CONSTRUCTOR: {
        uint32_t fields = mdk_vm_u32(pc + 5);
        value = mdk_vm_construct(
          program->references[program->constants[OPERAND()].reference].constructor, top - fields);
        if (!value) goto stopped;
        top -= fields; pc += 9;
        break;
      }
      case MDK_BC_ADD: case MDK_BC_SUB: case MDK_BC_MUL: case MDK_BC_DIV: case MDK_BC_REM:
      case MDK_BC_EQ: case MDK_BC_NE: case MDK_BC_LT: case MDK_BC_LE: case MDK_BC_GT: case MDK_BC_GE:
      case MDK_BC_ADD_CHECKED: case MDK_BC_SUB_CHECKED: case MDK_BC_MUL_CHECKED:
      case MDK_BC_DIV_CHECKED: case MDK_BC_REM_CHECKED: {
        unsigned kind = OPERAND();
        if (!(kind == MDK_BC_KIND_INT ? int_binary(opcode, top[-2], top[-1], &value)
                                      : typed_binary(opcode, kind, top[-2], top[-1], &value))) goto stopped;
        *--top = 0;
        top[-1] = value;
        pc += 1 + 4 * mdk_bc_shape_at(opcode)->operands;
        continue;
      }
      case MDK_BC_RETURN:
        value = top[-1];
        if (!(value & 1) && !mdk_vm_option_word(value) && !mdk_vm_cell(value, 1) &&
            !mdk_vm_dictionary(program, value)) goto stopped;
        caller->root->steps += steps;
        mdk_vm_stack_peak(stack, stack->word_count + 1 + (size_t)(peak - words), stack->frame_count + 1);
        GC_reachable_here((void *)(uintptr_t)closure);
        *result = value;
        return MDK_VM_LEAF_FINISHED;
      default: goto stopped;
    }
    *top++ = value;
    if (top > peak) peak = top;
  }
#undef OPERAND
  /* No handler changes a word or `pc` before the last of its tests, so the
     words up to `begun` are what the instruction needs. The execution charges
     that instruction itself. */
stopped:
  if (!keep_stop(words, slots, (size_t)(begun - words), closure, (size_t)(pc - function->code)))
    return MDK_VM_LEAF_REFUSED;
  caller->root->steps += steps - 1;
  mdk_vm_stack_peak(stack, stack->word_count + 1 + (size_t)(peak - words), stack->frame_count + 1);
  return MDK_VM_LEAF_STOPPED;
}

mdk_vm_leaf_outcome mdk_vm_leaf_run(const mdk_vm_program *program, mdk_vm_function *function, mdk_vm_word closure,
                    const mdk_vm_word *arguments, mdk_vm_word *result) {
  unsigned misses = __atomic_load_n(&function->leaf_misses, __ATOMIC_RELAXED);
  if (misses >= MISSED) return MDK_VM_LEAF_REFUSED;
  mdk_vm_leaf_outcome outcome = leaf_run(program, function, closure, arguments, result);
  if (outcome != MDK_VM_LEAF_FINISHED)
    __atomic_store_n(&function->leaf_misses, (uint16_t)(misses + MISS), __ATOMIC_RELAXED);
  else if (misses) __atomic_store_n(&function->leaf_misses, (uint16_t)(misses - 1), __ATOMIC_RELAXED);
  return outcome;
}
