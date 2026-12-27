#include "object.h"
#include "value.h"
#include "integer.h"
#include "closure.h"
#include "apply.h"
#include "budget.h"
#include "exports.h"
#include "number.h"
#include "dictionary.h"
#include "constructor.h"
#include "package.h"
#include "scalar.h"
#include "leaf.h"
#include "../medaka_runtime.h"
#include <gc.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>

extern _Noreturn void mdk_dispatch_no_impl(void);
extern _Noreturn void mdk_div_zero_at(unsigned long long);
extern _Noreturn void mdk_mod_zero_at(unsigned long long);
extern _Noreturn void mdk_int_overflow_at(long long, long long, long long, unsigned long long);
extern _Noreturn void mdk_nonexhaustive_match_at(unsigned long long);
extern _Noreturn void mdk_let_refute_at(unsigned long long);
extern long long mdk_nil(void);
extern long long mdk_array_make(long long, long long);
extern long long mdk_string_eq(long long, long long);
extern long long mdk_string_compare_raw(long long, long long);
extern long long mdk_string_append(long long, long long);
extern long long mdk_list_append(long long, long long);

static mdk_vm_word pop(mdk_vm_stack *stack) {
  mdk_vm_word word = stack->words[--stack->word_count];
  stack->words[stack->word_count] = 0;
  return word;
}

static mdk_vm_word arithmetic(unsigned opcode, mdk_vm_word left, mdk_vm_word right,
                              const struct mdk_source_location *source) {
  switch (opcode) {
    case MDK_BC_ADD: case MDK_BC_ADD_CHECKED: return mdk_tagged_add(left, right, source);
    case MDK_BC_SUB: case MDK_BC_SUB_CHECKED: return mdk_tagged_sub(left, right, source);
    case MDK_BC_MUL: case MDK_BC_MUL_CHECKED: return mdk_tagged_mul(left, right, source);
    case MDK_BC_DIV: case MDK_BC_DIV_CHECKED: {
      long long a = left >> 1, b = right >> 1;
      if (!b) mdk_div_zero_source(source);
      if (a == MDK_VM_INT_LOW && b == -1) mdk_int_overflow_source(3, a, b, source);
      return mdk_vm_tag(a / b);
    }
    case MDK_BC_REM: case MDK_BC_REM_CHECKED: {
      long long b = right >> 1;
      if (!b) mdk_mod_zero_source(source);
      return mdk_vm_tag((left >> 1) % b);
    }
    default: return mdk_vm_compare(opcode, left, right);
  }
}

static inline const struct mdk_source_location *int_source(const mdk_vm_program *program,
                                                            const unsigned char *binary,
                                                            unsigned words) {
  return words == 2 ? &program->sites[mdk_vm_u32(binary + 5)] : NULL;
}

static void reverse_words(mdk_vm_word *words, size_t count) {
  for (size_t i = 0; i < count / 2; ++i) {
    mdk_vm_word temporary = words[i];
    words[i] = words[count - i - 1];
    words[count - i - 1] = temporary;
  }
}

/* The root of a pointer result lives from the execution's return to the
   caller's `mdk_vm_result_destroy`. One released root is kept per thread for
   the next result, for the reason the stack keeps spare blocks; it is cleared,
   since the collector still scans it. */
static _Thread_local mdk_vm_word *spare_root;

static mdk_vm_word *take_root(void) {
  mdk_vm_word *root = spare_root;
  if (!root) return GC_malloc_uncollectable(sizeof(*root));
  spare_root = NULL;
  return root;
}

static void release_root(mdk_vm_word *root) {
  if (spare_root) {
    GC_free(root);
    return;
  }
  *root = 0;
  spare_root = root;
}

void mdk_vm_result_destroy(mdk_vm_result *result) {
  if (!result) return;
  if (result->root) release_root(result->root);
  memset(result, 0, sizeof(*result));
}

/* Entry preparation stays out of the dispatch loop's register allocation. */
static __attribute__((noinline)) const char *start_frame(mdk_vm_budget *budget, uint32_t entry,
                                                         mdk_vm_word closure, const mdk_vm_word *arguments,
                                                         uint32_t count) {
  mdk_vm_stack *stack = budget->stack;
  size_t entry_words = closure ? (size_t)count + 1 : (size_t)budget->program->functions[entry].slots + 1;
  if (!mdk_vm_stack_grow(stack, entry_words) ||
      !mdk_vm_stack_frame(stack, closure
        ? (mdk_vm_frame){MDK_VM_APPLY_FRAME, count, 0, count}
        : (mdk_vm_frame){entry, 0, 0, entry_words}))
    return "VM allocation failure";
  mdk_vm_move_down(stack->words, arguments, count);
  stack->words[entry_words - 1] = closure;
  return NULL;
}

/* A validated bytecode closure with all its arguments already has the callee's
   slot order. The application is charged, with its owner, before the locals
   grow, as the general apply continuation does. */
static __attribute__((noinline)) const char *start_callback(mdk_vm_budget *budget, uint32_t entry,
                                                            mdk_vm_word closure, const mdk_vm_word *arguments,
                                                            uint32_t *owner) {
  mdk_vm_stack *stack = budget->stack;
  const mdk_vm_function *function = budget->program->functions + entry;
  size_t count = function->arguments, slots = function->slots;
  if (!mdk_vm_stack_grow(stack, count + 1) ||
      !mdk_vm_stack_frame(stack, (mdk_vm_frame){entry, 0, 0, slots + 1})) return "VM allocation failure";
  if (!mdk_vm_budget_tick(budget)) {
    *owner = MDK_VM_APPLY_FRAME;
    return "VM instruction limit reached";
  }
  if (!mdk_vm_stack_grow(stack, slots + 1)) {
    *owner = MDK_VM_APPLY_FRAME;
    return "VM allocation failure";
  }
  mdk_vm_move_down(stack->words, arguments, count);
  stack->words[slots] = closure;
  return NULL;
}

/* The argument count of a callback whose leaf run stopped: the execution goes on
   from there, and its arguments are among the words the run left. */
enum { RESUMED = UINT32_MAX };

static __attribute__((noinline)) const char *resume_callback(mdk_vm_budget *budget, uint32_t entry) {
  return mdk_vm_leaf_resume(budget->stack, entry, budget->program->functions[entry].slots)
    ? NULL : "VM allocation failure";
}

static const char *u64_operand_error(unsigned opcode) {
  switch (opcode) {
    case MDK_VM_U64_CHAIN_ADD: case MDK_VM_U64_CHAIN_SUB: case MDK_VM_U64_CHAIN_MUL:
    case MDK_BC_ADD: case MDK_BC_SUB: case MDK_BC_MUL:
      return "invalid numeric operands or allocation failure";
    default:
      return "invalid integer primitive operand or allocation failure";
  }
}

static int u64_binary_bits(unsigned opcode, uint64_t left, uint64_t right, uint64_t *bits) {
  switch (opcode) {
    case MDK_VM_U64_CHAIN_ADD: case MDK_BC_ADD: *bits = left + right; return 1;
    case MDK_VM_U64_CHAIN_SUB: case MDK_BC_SUB: *bits = left - right; return 1;
    case MDK_VM_U64_CHAIN_MUL: case MDK_BC_MUL: *bits = left * right; return 1;
    case MDK_VM_U64_CHAIN_AND: case MDK_BC_U64_AND: *bits = left & right; return 1;
    case MDK_VM_U64_CHAIN_OR: case MDK_BC_U64_OR: *bits = left | right; return 1;
    case MDK_VM_U64_CHAIN_XOR: case MDK_BC_U64_XOR: *bits = left ^ right; return 1;
    default: return 0;
  }
}

static int u64_with_word(mdk_vm_u64_cache *recent, unsigned opcode, uint64_t left,
                         mdk_vm_word word, uint64_t *bits) {
  switch (opcode) {
    case MDK_VM_U64_CHAIN_SHL: case MDK_VM_U64_CHAIN_SHR:
    case MDK_BC_U64_SHL: case MDK_BC_U64_SHR:
      if (!(word & 1)) return 0;
      *bits = mdk_vm_u64_shift(left, (uint64_t)((word - 1) / 2),
                               opcode == MDK_VM_U64_CHAIN_SHL || opcode == MDK_BC_U64_SHL);
      return 1;
    default: {
      uint64_t right;
      return mdk_vm_u64_bits(recent, word, &right) && u64_binary_bits(opcode, left, right, bits);
    }
  }
}

/* Each tick names the original byte offset, including a load between two U64
   operations. The linker only admits such a load after a binary producer. */
static const char *u64_sequence(mdk_vm_budget *budget, mdk_vm_u64_cache *recent,
                                const mdk_vm_function *function, unsigned opcode,
                                uint32_t pc, uint32_t *offset) {
  mdk_vm_stack *stack = budget->stack;
  const mdk_vm_frame *frame = stack->frames + stack->frame_count - 1;
  size_t top = stack->word_count - 1;
  uint64_t bits;
  if (opcode == MDK_VM_U64_CHAIN_TRUNCATE) {
    mdk_vm_word integer = stack->words[top];
    if (!(integer & 1)) return u64_operand_error(opcode);
    bits = (uint64_t)((integer - 1) / 2);
  } else {
    if (top == frame->operands) return "VM operand stack underflow";
    mdk_vm_word right = stack->words[top--];
    uint64_t left;
    if (!mdk_vm_u64_bits(recent, stack->words[top], &left) ||
        !u64_with_word(recent, opcode, left, right, &bits)) return u64_operand_error(opcode);
  }
  while (opcode >= MDK_VM_U64_CHAIN_ADD) {
    *offset = pc;
    if (!mdk_vm_budget_tick(budget)) return "VM instruction limit reached";
    opcode = function->code[pc];
    if (opcode == MDK_BC_LOAD_SLOT || opcode == MDK_BC_CONST) {
      uint32_t index = mdk_vm_u32(function->code + pc + 1);
      mdk_vm_word right = opcode == MDK_BC_LOAD_SLOT ? stack->words[frame->base + index]
                          : budget->current_program->constants[index].value;
      pc += 5;
      *offset = pc;
      if (!mdk_vm_budget_tick(budget)) return "VM instruction limit reached";
      opcode = function->code[pc];
      if (!u64_with_word(recent, opcode, bits, right, &bits)) return u64_operand_error(opcode);
    } else if (opcode != MDK_BC_U64_TO_INT) {
      if (top == frame->operands) return "VM operand stack underflow";
      uint64_t left;
      if (!mdk_vm_u64_bits(recent, stack->words[--top], &left) ||
          !u64_binary_bits(opcode, left, bits, &bits)) return u64_operand_error(opcode);
    }
    pc += 1 + 4 * ((function->layout[pc] - 1u) & 3u);
  }
  if (opcode == MDK_BC_U64_TO_INT) {
    uint64_t tagged = (bits << 1) | 1;
    memcpy(stack->words + top, &tagged, sizeof(tagged));
  } else {
    mdk_vm_word result = mdk_vm_box_u64(recent, bits);
    if (!result) return u64_operand_error(opcode);
    stack->words[top] = result;
  }
  *offset = pc;
  mdk_vm_stack_shrink(stack, top + 1);
  return NULL;
}

/* The caller has checked the entry (`check_entry`) and cleared the result and
   the fault, or reads neither of them after a success. */
static int execute(const mdk_vm_program *program, uint32_t entry, mdk_vm_word closure,
                   const mdk_vm_word *arguments, uint32_t count, const mdk_vm_limits *limits,
                   mdk_vm_result *result, mdk_vm_fault *fault) {
  mdk_vm_stack stack;
  if (!mdk_vm_stack_init(&stack, limits->words, limits->frames))
    return mdk_vm_error(fault, entry, 0, "invalid VM stack limits");
  mdk_vm_budget budget;
  if (!mdk_vm_budget_enter(&budget, &stack, program, limits->steps)) {
    mdk_vm_error(fault, entry, 0, "VM nested stack limit reached");
    if (fault) fault->stack_limit = 1;
    return 0;
  }
  struct mdk_file_bound *file_checkpoint = mdk_file_bound_checkpoint();

  mdk_vm_u64_cache *recent = mdk_vm_u64_recent();
  /* Every byte has a target, so dispatch needs no check of its own. */
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Woverride-init"
  static void *const dispatch[UINT8_MAX + 1] = {
    [0 ... UINT8_MAX] = &&unsupported,
    [MDK_VM_U64_CHAIN_ADD] = &&u64_chain, [MDK_VM_U64_CHAIN_SUB] = &&u64_chain,
    [MDK_VM_U64_CHAIN_MUL] = &&u64_chain, [MDK_VM_U64_CHAIN_AND] = &&u64_chain,
    [MDK_VM_U64_CHAIN_OR] = &&u64_chain, [MDK_VM_U64_CHAIN_XOR] = &&u64_chain,
    [MDK_VM_U64_CHAIN_TRUNCATE] = &&u64_chain,
    [MDK_VM_U64_CHAIN_SHL] = &&u64_chain, [MDK_VM_U64_CHAIN_SHR] = &&u64_chain,
    [MDK_VM_SLOT_CONST_INT] = &&slot_const_int,
    [MDK_VM_SLOT_INT_BRANCH] = &&slot_int_branch,
    [MDK_VM_SLOT_INT_CALL] = &&slot_int_call,
    [MDK_VM_SLOT_MOVE] = &&slot_move, [MDK_VM_SLOT_PAIR] = &&slot_pair,
    [MDK_VM_SLOT_FIELD] = &&slot_field, [MDK_VM_SLOT_FIELD_STORE] = &&slot_field,
    [MDK_VM_SLOT_TEST_BRANCH] = &&slot_test_branch,
    [MDK_VM_SLOT_SLOT_INT] = &&slot_slot_int, [MDK_VM_SLOT_INT_RIGHT] = &&slot_int_right,
    [MDK_BC_CONST] = &&constant,
    [MDK_BC_WITH_FILE_READ] = &&file_bound,
    [MDK_BC_WITH_FILE_WRITE] = &&file_bound,
    [MDK_BC_TAIL_FILE_READ] = &&file_bound,
    [MDK_BC_TAIL_FILE_WRITE] = &&file_bound,
    [MDK_BC_WITH_EXEC] = &&file_bound,
    [MDK_BC_TAIL_EXEC] = &&file_bound,
    [MDK_BC_WITH_NET] = &&file_bound,
    [MDK_BC_TAIL_NET] = &&file_bound,
    [MDK_BC_EXTERN_CALL] = &&external_call,
    [MDK_BC_CONSTRUCTOR] = &&constructor, [MDK_BC_TEST_TAG] = &&test_tag,
    [MDK_BC_SWITCH_HEADER] = &&switch_header,
    [MDK_BC_VARIANT_CHECK] = &&variant_check,
    [MDK_BC_GLOBAL_GET] = &&global_get, [MDK_BC_GLOBAL_INIT] = &&global_init,
    [MDK_BC_MAKE_DICT] = &&make_dictionary, [MDK_BC_NULL_DICT] = &&null_dictionary,
    [MDK_BC_DICT_SLOT] = &&dictionary_slot,
    [MDK_BC_INT_TO_FLOAT] = &&number_conversion, [MDK_BC_FLOAT_TO_INT] = &&number_conversion,
    [MDK_BC_PI] = &&number_conversion, [MDK_BC_E] = &&number_conversion,
    [MDK_BC_CHAR_MIN] = &&char_bound, [MDK_BC_CHAR_MAX] = &&char_bound,
    [MDK_BC_CELL_NEW] = &&new_cell, [MDK_BC_REF] = &&new_cell,
    [MDK_BC_CELL_GET] = &&get_cell,
    [MDK_BC_CELL_SET] = &&set_cell, [MDK_BC_SET_REF] = &&set_cell,
    [MDK_BC_CLOSURE] = &&make_closure, [MDK_BC_LOAD_CAPTURE] = &&load_capture,
    [MDK_BC_CALL_DYNAMIC] = &&bytecode_dynamic_call, [MDK_BC_TAIL_DYNAMIC] = &&bytecode_dynamic_call,
    [MDK_BC_CALL_DYNAMIC_AT] = &&bytecode_dynamic_call, [MDK_BC_TAIL_DYNAMIC_AT] = &&bytecode_dynamic_call,
    [MDK_BC_CALL_PARTIAL] = &&apply_known, [MDK_BC_CALL_OVER] = &&apply_known,
    [MDK_BC_U8_TRUNCATE] = &&integer,
    [MDK_BC_U8_TO_INT] = &&integer,
    [MDK_BC_U16_TRUNCATE] = &&integer,
    [MDK_BC_U16_TO_INT] = &&integer,
    [MDK_BC_U32_TRUNCATE] = &&integer,
    [MDK_BC_U32_TO_INT] = &&integer,
    [MDK_BC_I32_TRUNCATE] = &&integer,
    [MDK_BC_I32_TO_INT] = &&integer,
    [MDK_BC_U64_TRUNCATE] = &&integer,
    [MDK_BC_U64_TO_INT] = &&integer,
    [MDK_BC_U64_AND] = &&integer,
    [MDK_BC_U64_OR] = &&integer,
    [MDK_BC_U64_XOR] = &&integer,
    [MDK_BC_U64_SHL] = &&integer,
    [MDK_BC_U64_SHR] = &&integer,
    [MDK_BC_U64_MUL_HIGH] = &&integer,
    [MDK_BC_I64_FROM_BITS] = &&integer,
    [MDK_BC_I64_TO_BITS] = &&integer,

    [MDK_BC_LOAD_SLOT] = &&load_slot, [MDK_BC_STORE_SLOT] = &&store_slot,
    [MDK_BC_DROP] = &&drop, [MDK_BC_DUP] = &&duplicate,
    [MDK_BC_JUMP] = &&jump, [MDK_BC_BRANCH_FALSE] = &&branch,
    [MDK_BC_TEST_LITERAL] = &&test_literal, [MDK_BC_TEST_UNIT] = &&test_unit,
    [MDK_BC_MATCH_FAIL] = &&match_fail, [MDK_BC_LET_REFUTED] = &&let_refuted,
    [MDK_BC_VARIANT_MISS] = &&variant_miss,
    [MDK_BC_CALL_EXACT] = &&call, [MDK_BC_TAIL_EXACT] = &&tail_call,
    [MDK_BC_CALL_EXACT_AT] = &&call, [MDK_BC_TAIL_EXACT_AT] = &&tail_call_at,
    [MDK_BC_CALL_OVER_AT] = &&apply_known,
    [MDK_BC_RETURN] = &&return_value,
    [MDK_BC_ADD] = &&binary, [MDK_BC_ADD_CHECKED] = &&binary,
    [MDK_BC_SUB] = &&binary, [MDK_BC_SUB_CHECKED] = &&binary,
    [MDK_BC_MUL] = &&binary, [MDK_BC_MUL_CHECKED] = &&binary,
    [MDK_BC_DIV] = &&binary, [MDK_BC_DIV_CHECKED] = &&binary,
    [MDK_BC_REM] = &&binary, [MDK_BC_REM_CHECKED] = &&binary,
    [MDK_BC_EQ] = &&binary, [MDK_BC_NE] = &&binary,
    [MDK_BC_LT] = &&binary, [MDK_BC_LE] = &&binary,
    [MDK_BC_GT] = &&binary, [MDK_BC_GE] = &&binary,
    [MDK_BC_NEGATE] = &&negate, [MDK_BC_NEGATE_CHECKED] = &&negate,
    [MDK_BC_NOT] = &&logical_not,
    [MDK_BC_TUPLE] = &&aggregate, [MDK_BC_ARRAY] = &&aggregate,
    [MDK_BC_CONS] = &&cons, [MDK_BC_NIL] = &&nil,
    [MDK_BC_LIST_BUILDER_NEW] = &&list_builder_new,
    [MDK_BC_LIST_BUILDER_APPEND] = &&list_builder_append,
    [MDK_BC_LIST_BUILDER_FINISH] = &&list_builder_finish,
    [MDK_BC_TEST_TUPLE] = &&test_tuple, [MDK_BC_TEST_CONS] = &&test_cons,
    [MDK_BC_TEST_NIL] = &&test_nil, [MDK_BC_FIELD_GET] = &&field_get,
    [MDK_BC_SOME_PAYLOAD] = &&some_payload,
    [MDK_BC_APPEND] = &&append, [MDK_BC_APPEND_SEQUENCE] = &&append_sequence,
    [MDK_BC_ARRAY_LENGTH] = &&array_length,
    [MDK_BC_ARRAY_MAKE_WITH] = &&array_make_with,
    [MDK_BC_ARRAY_GET_UNSAFE] = &&array_access, [MDK_BC_ARRAY_SET_UNSAFE] = &&array_access,
    [MDK_BC_ARRAY_INDEX] = &&array_index,
    [MDK_BC_STRING_LENGTH] = &&string_length, [MDK_BC_STRING_BYTE_LENGTH] = &&string_length,
    [MDK_BC_CHAR_CODE] = &&char_code,
    [MDK_BC_INT_MIN] = &&int_bound, [MDK_BC_INT_MAX] = &&int_bound,
  };
#pragma GCC diagnostic pop
  const char *reason = "VM allocation failure";
  uint32_t owner = entry, at = 0, pc, apply_count;
  unsigned opcode = 0;
  mdk_vm_word value = 1;
  mdk_vm_word *result_root = NULL;
  mdk_vm_native_fn native_entry;
  /* Declared once: each address taken in a handler of its own would be a slot
     of its own in the C frame, which every nested callback pays for. */
  mdk_vm_callable_info info;
  size_t length;
  mdk_vm_frame *frame;
  const mdk_vm_function *function;
  const char *entry_error = count == RESUMED ? resume_callback(&budget, entry) :
    closure && entry != MDK_VM_NATIVE_FRAME && count == program->functions[entry].arguments &&
    ((const mdk_vm_word *)(uintptr_t)closure)[0] != MDK_PAP_HEADER
      ? start_callback(&budget, entry, closure, arguments, &owner)
      : start_frame(&budget, entry, closure, arguments, count);
  if (entry_error) { reason = entry_error; goto failed; }

  /* A call or continuation can replace the frame or grow the frame array.
     Ordinary instructions keep their cursor locally. A caller saves its next
     byte offset before it installs a callee or continuation. Synthetic frames
     use their pc as continuation state and enter dynamic_call directly. */
next_frame:
  native_entry = NULL;
enter_frame:
  frame = stack.frames + stack.frame_count - 1;
  owner = frame->function;
  if (owner < MDK_VM_CALL_SITE_FRAME) {
    function = program->functions + owner;
    pc = (uint32_t)frame->pc;
    goto next_instruction;
  }
  if (owner == MDK_VM_CALL_SITE_FRAME) {
    if (!mdk_vm_budget_resume(&budget, frame)) { reason = "invalid call site continuation"; goto failed; }
    goto next_frame;
  }
  if (owner == MDK_VM_RESUME_FRAME) {
    frame->function = budget.boundary->function;
    program = budget.boundary->caller;
    budget.boundary = budget.boundary->outer;
    budget.current_program = program;
    budget.last_tail = NULL;
    mdk_swap_site_files(&program->site_files);
    goto next_frame;
  }
  at = 0;
  if (!mdk_vm_budget_tick(&budget)) goto exhausted;
  if (owner == MDK_VM_NATIVE_FRAME) {
    size_t base = frame->base, end = frame->operands;
    if (stack.word_count != end || end <= base) goto invalid_native_frame;
    mdk_vm_word native_closure = stack.words[end - 1];
    if (!native_entry) {
      if (!mdk_vm_callable(native_closure, program, &info) || !info.native ||
          (info.owner && info.owner != program) || (size_t)info.arity + 1 != end - base)
        goto invalid_native_frame;
      native_closure = info.closure;
      native_entry = mdk_vm_resolve_native_entry(program->adapters, native_closure, info.native);
    }
    mdk_vm_native_result transfer = {0};
    native_entry(native_closure, stack.words + base, &transfer);
    /* A synchronous callback may allocate, but owns a separate VM stack. */
    frame = stack.frames + stack.frame_count - 1;
    if (transfer.kind == MDK_VM_NATIVE_VALUE) {
      if (!mdk_vm_stack_push(&stack, transfer.value)) goto failed;
      goto return_value;
    }
    int located = transfer.kind == MDK_VM_NATIVE_TRANSFER_AT;
    uint64_t vector_words = (uint64_t)transfer.count + located;
    if ((!located && transfer.kind != MDK_VM_NATIVE_TRANSFER) ||
        !mdk_vm_transfer_owns(transfer.arguments, vector_words)) {
      reason = "invalid native VM transfer"; goto failed;
    }
    if (located) {
      uint64_t packed;
      memcpy(&packed, transfer.arguments + transfer.count, sizeof(packed));
      if (!mdk_vm_budget_locate_package(&budget, stack.frame_count, packed)) goto failed;
    }
    size_t words = (size_t)transfer.count + 1;
    if (words > stack.word_limit - base) goto stack_limited;
    if (!mdk_vm_stack_resize(&stack, base + words)) goto failed;
    mdk_vm_move_down(stack.words + base, transfer.arguments, transfer.count);
    stack.words[base + transfer.count] = transfer.value;
    *frame = (mdk_vm_frame){MDK_VM_APPLY_FRAME, transfer.count, base, base + transfer.count};
    GC_reachable_here(transfer.arguments);
    GC_reachable_here((void *)(uintptr_t)transfer.value);
    goto next_frame;
  }
  if (owner == MDK_VM_FILE_FRAME) {
    size_t base = frame->base;
    if (stack.word_count != base + 2) {
      reason = "invalid file bound continuation"; goto failed;
    }
    struct mdk_file_bound *scope = (void *)(uintptr_t)stack.words[base];
    if (mdk_file_bound_checkpoint() != scope) {
      reason = "file bounds returned out of order"; goto failed;
    }
    mdk_file_bound_restore(scope->parent);
    goto return_value;
  }
  if (owner == MDK_VM_APPLY_FRAME) {
    size_t remaining = frame->pc, base = frame->base;
    if (stack.word_count != base + remaining + 1) {
      reason = "invalid apply continuation"; goto failed;
    }
    value = stack.words[base + remaining];
    mdk_vm_move_up(stack.words + base + 1, stack.words + base, remaining);
    stack.words[base] = value;
    frame->operands = base;
    apply_count = (uint32_t)remaining;
    opcode = MDK_BC_TAIL_DYNAMIC;
    goto dynamic_call;
  }
  { /* MDK_VM_ARRAY_FRAME */
    size_t base = frame->base;
    if (!mdk_vm_array(stack.words[base], &length) || frame->pc > length ||
        (stack.word_count != base + 2 && stack.word_count != base + 3)) {
      reason = "invalid array continuation"; goto failed;
    }
    if (stack.word_count == base + 3) {
      if (frame->pc == length) { reason = "array callback returned past end"; goto failed; }
      mdk_vm_word *array = (void *)(uintptr_t)stack.words[base];
      array[frame->pc + 1] = pop(&stack);
      ++frame->pc;
    }
    if (frame->pc == length) {
      value = stack.words[base];
      --stack.frame_count;
      if (!mdk_vm_stack_resize(&stack, base)) goto failed;
      goto push_to_frame;
    }
    mdk_vm_word callback = stack.words[base + 1];
    size_t index = frame->pc;
    if (!mdk_vm_stack_push(&stack, callback) || !mdk_vm_stack_push(&stack, mdk_vm_tag((long long)index))) goto failed;
    apply_count = 1;
    opcode = MDK_BC_CALL_DYNAMIC;
    goto dynamic_call;
  }

next_instruction:
  at = pc;
  if (!mdk_vm_budget_tick(&budget)) goto exhausted;
  opcode = function->code[pc++];
  unsigned layout = function->layout[at] - 1u;
  unsigned count_operands = layout & 3u;
  /* Each handler reads only the operands validated for its opcode. */
  const unsigned char *operands = function->code + pc;
#define OPERAND(i) mdk_vm_u32(operands + 4 * (i))
  pc += count_operands * 4;
  uint64_t pops = layout >> 2;
  if (pops == MDK_VM_WIDE_POPS)
    pops = mdk_vm_stack_inputs(mdk_bc_shape_at(opcode), operands);
  /* A frame offset fits the word buffer (at most SIZE_MAX / sizeof(word)).
     Adding the instruction's 32-bit count and fixed inputs fits uint64_t. */
  if (stack.word_count < frame->operands + pops) {
    reason = "VM operand stack underflow"; goto failed;
  }
  goto *dispatch[opcode];

global_get:
  {
    const mdk_vm_reference *ref = program->references + OPERAND(0);
    int written = ref->cell ? *ref->cell != 0 : ref->global->written;
    if (!written) { reason = "global read before initialization"; goto failed; }
    value = ref->cell ? *ref->cell : ref->global->value;
  }
  goto push;
global_init:
  {
    mdk_vm_global *global = program->references[OPERAND(0)].global;
    if (program->init_state != MDK_VM_INITIALIZING || owner != program->initializer || global->written) {
      reason = "invalid or repeated global initialization"; goto failed;
    }
    global->value = pop(&stack);
    global->written = 1;
  }
  goto next_instruction;
external_call:
  {
    size_t base = stack.word_count - OPERAND(1);
    const mdk_vm_extern *external = program->references[OPERAND(0)].external;
    const struct mdk_source_location *source = NULL;
    if (external->located) {
      mdk_vm_word site = stack.words[base];
      if (!(site & 1) || site < 1 || (uint64_t)(site / 2) >= program->site_count) {
        reason = "invalid runtime source site"; goto failed;
      }
      if (site != 1) source = &program->sites[site / 2];
    }
    if (!external->invoke(stack.words + base, &value, source)) {
      reason = "invalid runtime extern value"; goto failed;
    }
    if (!mdk_vm_stack_resize(&stack, base)) goto failed;
    goto push;
  }
constructor:
  {
    size_t base = stack.word_count - OPERAND(1);
    const mdk_vm_constructor *constructor = program->references[program->constants[OPERAND(0)].reference].constructor;
    value = mdk_vm_construct(constructor, stack.words + base);
    if (!value) { reason = "constructor allocation failed"; goto failed; }
    if (!mdk_vm_stack_resize(&stack, base)) goto failed;
  }
  goto push;
variant_check:
  value = stack.words[stack.word_count - 1];
  if (!mdk_vm_constructor_test(value,
      program->references[program->constants[OPERAND(0)].reference].constructor)) {
    reason = "variant update constructor mismatch"; goto failed;
  }
  goto next_instruction;
test_tag:
  value = mdk_vm_constructor_test(stack.words[stack.word_count - 1],
      program->references[program->constants[OPERAND(0)].reference].constructor) ? 3 : 1;
  goto replace_top;
switch_header:
  pc = mdk_vm_switch_target(program->constants[OPERAND(0)].table, pop(&stack));
  goto next_instruction;
constant:
  value = program->constants[OPERAND(0)].value;
  goto push;
new_cell:
  {
    mdk_vm_word initial = opcode == MDK_BC_CELL_NEW ? 1 : stack.words[stack.word_count - 1];
    value = mdk_vm_make_cell(MDK_REF_TAG, 1, &initial);
    if (!value) { reason = "reference allocation failed"; goto failed; }
    if (opcode == MDK_BC_REF) goto replace_top;
  }
  goto push;
get_cell:
  {
    mdk_vm_word *cell = mdk_vm_heap_cell(stack.words[stack.word_count - 1], 2);
    if (!cell || cell[0] != MDK_REF_TAG) { reason = "invalid reference cell"; goto failed; }
    value = cell[1];
  }
  goto replace_top;
set_cell:
  {
    size_t base = stack.word_count - 2;
    mdk_vm_word *cell = mdk_vm_heap_cell(stack.words[base], 2);
    if (!cell || cell[0] != MDK_REF_TAG) { reason = "invalid reference cell"; goto failed; }
    cell[1] = stack.words[base + 1];
    if (!mdk_vm_stack_resize(&stack, base)) goto failed;
    if (opcode == MDK_BC_CELL_SET) goto next_instruction;
    value = 1;
  }
  goto push;
make_closure:
  {
    size_t base = stack.word_count - OPERAND(1);
    value = mdk_vm_closure_of(program, program->references + OPERAND(0), stack.words + base);
    if (!value) { reason = "closure allocation failed"; goto failed; }
    if (!mdk_vm_stack_resize(&stack, base)) goto failed;
  }
  goto push;
load_capture:
  {
    mdk_vm_word *cell = (mdk_vm_word *)(uintptr_t)stack.words[frame->operands - 1];
    if (!cell) { reason = "missing frame closure"; goto failed; }
    value = cell[MDK_VM_CAPTURE_START + OPERAND(0)];
  }
  goto push;
load_slot:
  value = stack.words[frame->base + OPERAND(0)];
  goto push;
slot_int_call: {
  const mdk_vm_unary_call *call = program->unary_calls + OPERAND(0);
  value = stack.words[frame->base + call->slot];
  if ((value & 1) && stack.word_capacity - stack.word_count >= 2 &&
      stack.frame_count < stack.frame_capacity && budget.deadline - budget.root->steps >= 3) {
    value = arithmetic(call->opcode, value, call->constant, call->source);
    size_t base = stack.word_count;
    frame->pc = call->return_pc;
    /* The argument and the cleared closure slot occupy the same two words
       the unfused arithmetic needed for its operands. */
    mdk_vm_stack_grow_reserved(&stack, base + 2);
    stack.words[base] = value;
    mdk_vm_stack_frame_reserved(&stack, (mdk_vm_frame){call->target, 0, base, base + 2});
    budget.root->steps += 3;
    goto next_frame;
  }
  goto push;
}
slot_int_branch:
  value = stack.words[frame->base + OPERAND(0)];
  if ((value & 1) && stack.word_capacity - stack.word_count >= 2 &&
      budget.deadline - budget.root->steps >= 3) {
    const unsigned char *constant = function->code + pc;
    mdk_vm_word right = program->constants[mdk_vm_u32(constant + 1)].value;
    budget.root->steps += 3;
    if (stack.word_count + 2 > stack.peak_words) stack.peak_words = stack.word_count + 2;
    pc = mdk_vm_compare(constant[5], value, right) == 1 ? mdk_vm_u32(constant + 11) : pc + 15;
    goto next_instruction;
  }
  goto push;
slot_const_int:
  value = stack.words[frame->base + OPERAND(0)];
  /* A tight budget, a stack growth or a non-scalar local follows the
     ordinary path so limits and faults retain their original location. */
  if ((value & 1) && stack.word_capacity - stack.word_count >= 2 &&
      budget.deadline - budget.root->steps >= 2) {
    mdk_vm_word right = program->constants[mdk_vm_u32(function->code + pc + 1)].value;
    at = pc + 5;
    opcode = function->code[at];
    unsigned words = (function->layout[at] - 1u) & 3u;
    budget.root->steps += 2;
    if (stack.word_count + 2 > stack.peak_words) stack.peak_words = stack.word_count + 2;
    pc = at + 1 + 4 * words;
    value = arithmetic(opcode, value, right, int_source(program, function->code + at, words));
  }
  goto push;
/* The sequences below begin with a slot load and run the instructions after
   it too, when none of them can fault, reach a limit or grow the stack: then
   the skipped instructions are counted and the words they would have pushed
   set the peak, as if each had run. Otherwise only the load runs, and the
   instructions after it run on their own, so a limit or a fault is reported
   where the unfused code reports it. */
#define SKIPPED(instructions, words) do { \
    budget.root->steps += (instructions); \
    if (stack.word_count + (words) > stack.peak_words) stack.peak_words = stack.word_count + (words); \
  } while (0)
#define CAN_SKIP(instructions, words) \
  (stack.word_capacity - stack.word_count >= (words) && \
   budget.deadline - budget.root->steps >= (instructions))
slot_move:
  value = stack.words[frame->base + OPERAND(0)];
  if (CAN_SKIP(1, 1)) {
    stack.words[frame->base + mdk_vm_u32(function->code + pc + 1)] = value;
    SKIPPED(1, 1);
    pc += 5;
    goto next_instruction;
  }
  goto push;
slot_pair:
  value = stack.words[frame->base + OPERAND(0)];
  if (CAN_SKIP(1, 2)) {
    size_t top = stack.word_count;
    stack.words[top] = value;
    stack.words[top + 1] = stack.words[frame->base + mdk_vm_u32(function->code + pc + 1)];
    mdk_vm_stack_grow_reserved(&stack, top + 2);
    budget.root->steps += 1;
    pc += 5;
    goto next_instruction;
  }
  goto push;
slot_field:
  value = stack.words[frame->base + OPERAND(0)];
  {
    unsigned skipped = opcode == MDK_VM_SLOT_FIELD_STORE ? 2 : 1;
    mdk_vm_word field;
    if (CAN_SKIP(skipped, 1) &&
        mdk_vm_project_field(program, value, mdk_vm_u32(function->code + pc + 1), &field)) {
      SKIPPED(skipped, 1);
      if (skipped == 2) {
        stack.words[frame->base + mdk_vm_u32(function->code + pc + 6)] = field;
        pc += 10;
        goto next_instruction;
      }
      value = field;
      pc += 5;
    }
  }
  goto push;
slot_test_branch:
  value = stack.words[frame->base + OPERAND(0)];
  if (CAN_SKIP(2, 1)) {
    const unsigned char *test = function->code + pc;
    uint32_t branch = pc + 5;
    int holds;
    switch (*test) {
      case MDK_BC_TEST_NIL: holds = value == mdk_nil(); branch = pc + 1; break;
      case MDK_BC_TEST_CONS: holds = mdk_vm_cons(value); branch = pc + 1; break;
      case MDK_BC_TEST_UNIT: holds = value == 1; branch = pc + 1; break;
      case MDK_BC_TEST_TUPLE: holds = mdk_vm_tuple(value, mdk_vm_u32(test + 1)); break;
      case MDK_BC_TEST_LITERAL: holds = value == program->constants[mdk_vm_u32(test + 1)].value; break;
      default:
        holds = mdk_vm_constructor_test(value,
            program->references[program->constants[mdk_vm_u32(test + 1)].reference].constructor);
    }
    SKIPPED(2, 1);
    pc = holds ? branch + 5 : mdk_vm_u32(function->code + branch + 1);
    goto next_instruction;
  }
  goto push;
slot_slot_int:
  value = stack.words[frame->base + OPERAND(0)];
  {
    mdk_vm_word right = stack.words[frame->base + mdk_vm_u32(function->code + pc + 1)];
    if ((value & right & 1) && CAN_SKIP(2, 2)) {
      at = pc + 5;
      opcode = function->code[at];
      unsigned words = (function->layout[at] - 1u) & 3u;
      SKIPPED(2, 2);
      pc = at + 1 + 4 * words;
      value = arithmetic(opcode, value, right, int_source(program, function->code + at, words));
    }
  }
  goto push;
slot_int_right:
  value = stack.words[frame->base + OPERAND(0)];
  if (stack.word_count > frame->operands && (value & stack.words[stack.word_count - 1] & 1) &&
      CAN_SKIP(1, 1)) {
    at = pc;
    opcode = function->code[at];
    unsigned words = (function->layout[at] - 1u) & 3u;
    SKIPPED(1, 1);
    pc = at + 1 + 4 * words;
    value = arithmetic(opcode, stack.words[stack.word_count - 1], value,
                       int_source(program, function->code + at, words));
    goto replace_top;
  }
  goto push;
#undef CAN_SKIP
#undef SKIPPED
store_slot:
  stack.words[frame->base + OPERAND(0)] = pop(&stack);
  goto next_instruction;
drop:
  (void)pop(&stack);
  goto next_instruction;
duplicate:
  value = stack.words[stack.word_count - 1];
  goto push;
jump:
  pc = OPERAND(0);
  goto next_instruction;
branch:
  value = pop(&stack);
  if (value != 1 && value != 3) { reason = "branch operand is not Bool"; goto failed; }
  if (value == 1) pc = OPERAND(0);
  goto next_instruction;
test_literal:
  {
    mdk_vm_word literal = program->constants[OPERAND(0)].value;
    value = stack.words[stack.word_count - 1];
    if (literal & 1)
      value = value == literal ? 3 : 1;
    else if (mdk_vm_string(literal))
      value = mdk_vm_string(value) ? mdk_string_eq(value, literal) : 1;
    else {
      mdk_vm_word header = ((mdk_vm_word *)(uintptr_t)literal)[0];
      unsigned kind = header == MDK_FLOAT_TAG ? MDK_BC_KIND_FLOAT : header == MDK_U64_TAG ? MDK_BC_KIND_U64 : MDK_BC_KIND_I64;
      if (!mdk_vm_number_binary(MDK_BC_EQ, kind, value, literal, &value)) value = 1;
    }
  }
  goto replace_top;
test_unit:
  value = stack.words[stack.word_count - 1] == 1 ? 3 : 1;
  goto replace_top;
logical_not:
  value = stack.words[stack.word_count - 1];
  if (value != 1 && value != 3) { reason = "not operand is not Bool"; goto failed; }
  value ^= 2;
  goto replace_top;
negate:
  {
    unsigned kind = OPERAND(0);
    if (kind != MDK_BC_KIND_INT) {
      if (!mdk_vm_number_negate(kind, stack.words[stack.word_count - 1], &value)) {
        reason = "invalid numeric negation operand or allocation failure"; goto failed;
      }
      goto replace_top;
    }
    value = stack.words[stack.word_count - 1];
    if (!(value & 1)) { reason = "arithmetic operand is not scalar"; goto failed; }
    {
      long long a = (value - 1) / 2;
      if (a == MDK_VM_INT_LOW) mdk_int_overflow_source(4, a, 0,
        count_operands == 2 ? &program->sites[OPERAND(1)] : NULL);
      value = mdk_vm_tag(-a);
    }
  }
  goto replace_top;
binary:
  {
    unsigned kind = OPERAND(0);
    mdk_vm_word right = stack.words[stack.word_count - 1];
    mdk_vm_word left = stack.words[stack.word_count - 2];
    const struct mdk_source_location *source = count_operands == 2 ? &program->sites[OPERAND(1)] : NULL;
    if (kind != MDK_BC_KIND_INT && kind <= MDK_BC_KIND_I64) {
      if (!mdk_vm_number_binary_source(opcode, kind, left, right, &value, source, recent)) {
        reason = "invalid numeric operands or allocation failure"; goto failed;
      }
    } else if (kind == MDK_BC_KIND_STRING) {
      if (!mdk_vm_string(left) || !mdk_vm_string(right)) {
        reason = "comparison operand is not String"; goto failed;
      }
      value = mdk_vm_compare(opcode, mdk_string_compare_raw(left, right), 0);
    } else {
      if (!(right & 1) || !(left & 1)) { reason = "arithmetic operand is not scalar"; goto failed; }
      value = arithmetic(opcode, left, right, source);
    }
  }
  goto replace_pair;
u64_chain: {
    uint32_t offset = at;
    const char *fault_reason = u64_sequence(&budget, recent, function, opcode, pc, &offset);
    if (fault_reason) {
      at = offset;
      reason = fault_reason;
      goto failed;
    }
    pc = offset;
    goto next_instruction;
  }
integer:
  {
    size_t base = stack.word_count - (size_t)pops;
    if (!mdk_vm_integer_cached(opcode, stack.words + base, &value, recent)) {
      reason = "invalid integer primitive operand or allocation failure"; goto failed;
    }
    if (!mdk_vm_stack_resize(&stack, base)) goto failed;
  }
  goto push;
aggregate:
  {
    size_t count = OPERAND(0), base = stack.word_count - count;
    value = mdk_vm_make_cell(opcode == MDK_BC_TUPLE ? MDK_TUPLE_TAG : (mdk_vm_word)count,
                            count, count ? stack.words + base : NULL);
    if (!value) { reason = "aggregate allocation failed"; goto failed; }
    if (!mdk_vm_stack_resize(&stack, base)) goto failed;
  }
  goto push;
list_builder_new:
  value = mdk_vm_list_builder_new();
  if (!value) { reason = "list builder allocation failed"; goto failed; }
  goto push;
list_builder_append:
  if (!mdk_vm_list_builder_append(stack.words[stack.word_count - 2],
                                  stack.words[stack.word_count - 1])) {
    reason = "invalid list builder or allocation failure"; goto failed;
  }
  if (!mdk_vm_stack_resize(&stack, stack.word_count - 2)) goto failed;
  goto next_instruction;
list_builder_finish:
  if (!mdk_vm_list_builder_finish(stack.words[stack.word_count - 2],
                                  stack.words[stack.word_count - 1], &value)) {
    reason = "invalid list builder or final tail"; goto failed;
  }
  goto replace_pair;
cons:
  value = mdk_vm_make_cell(MDK_TAG_CONS, 2, stack.words + stack.word_count - 2);
  if (!value) { reason = "list allocation failed"; goto failed; }
  goto replace_pair;
nil:
  value = mdk_nil();
  goto push;
test_tuple:
  value = mdk_vm_tuple(stack.words[stack.word_count - 1], OPERAND(0)) ? 3 : 1;
  goto replace_top;
test_cons:
  value = mdk_vm_cons(stack.words[stack.word_count - 1]) ? 3 : 1;
  goto replace_top;
test_nil:
  value = stack.words[stack.word_count - 1] == mdk_nil() ? 3 : 1;
  goto replace_top;
field_get:
  {
    uint32_t field = OPERAND(0);
    value = stack.words[stack.word_count - 1];
    if (!mdk_vm_project_field(program, value, field, &value) &&
        !mdk_vm_dictionary_field(program, value, field, 0, &value)) {
      reason = "invalid field projection"; goto failed;
    }
  }
  goto replace_top;
some_payload:
  if (!mdk_vm_some_payload(stack.words[stack.word_count - 1], &value)) {
    reason = "payload of a None"; goto failed;
  }
  goto replace_top;
append_sequence:
  {
    mdk_vm_word left = stack.words[stack.word_count - 2], right = stack.words[stack.word_count - 1];
    if (mdk_vm_string(left) && mdk_vm_string(right)) goto append;
    if (!mdk_vm_list(left) || !mdk_vm_list(right)) {
      reason = "append operands are not matching String or List values"; goto failed;
    }
    value = mdk_list_append(left, right);
    mdk_vm_list_appended(value, right);
  }
  goto replace_pair;
append:
  {
    mdk_vm_word left = stack.words[stack.word_count - 2], right = stack.words[stack.word_count - 1];
    if (!mdk_vm_string(left) || !mdk_vm_string(right)) {
      reason = "append operand is not String"; goto failed;
    }
    if (((mdk_vm_word *)(uintptr_t)left)[1] > MDK_VM_INT_HIGH - ((mdk_vm_word *)(uintptr_t)right)[1]) {
      reason = "string length exceeds representation"; goto failed;
    }
    value = mdk_string_append(left, right);
  }
  goto replace_pair;
file_bound:
  frame->pc = pc;
  {
    size_t source = stack.word_count - 2;
    int tail = opcode == MDK_BC_TAIL_FILE_READ || opcode == MDK_BC_TAIL_FILE_WRITE ||
               opcode == MDK_BC_TAIL_EXEC || opcode == MDK_BC_TAIL_NET;
    int kind = opcode == MDK_BC_WITH_EXEC || opcode == MDK_BC_TAIL_EXEC ? MDK_BOUND_EXEC
             : opcode == MDK_BC_WITH_NET || opcode == MDK_BC_TAIL_NET ? MDK_BOUND_NET
             : opcode == MDK_BC_WITH_FILE_WRITE || opcode == MDK_BC_TAIL_FILE_WRITE ? MDK_BOUND_WRITE
             : MDK_BOUND_READ;
    if (tail && source != frame->operands) { reason = "tail file bound leaves operands"; goto failed; }
    mdk_vm_word grant = stack.words[source], thunk = stack.words[source + 1];
    if (!mdk_vm_string_list(grant)) { reason = "invalid file bound grant"; goto failed; }
    struct mdk_file_bound *scope = GC_malloc(sizeof(*scope));
    if (!scope) { reason = "file bound allocation failed"; goto failed; }
    if (!mdk_file_bound_push(scope, kind, grant)) {
      stack.words[source] = thunk;
      stack.words[source + 1] = 1;
      apply_count = 1;
      opcode = tail ? MDK_BC_TAIL_DYNAMIC : MDK_BC_CALL_DYNAMIC;
      goto dynamic_call;
    }
    size_t base = tail ? frame->base : source;
    stack.words[base] = (mdk_vm_word)(uintptr_t)scope;
    if (!mdk_vm_stack_resize(&stack, base + 1)) goto failed;
    mdk_vm_frame continuation = {MDK_VM_FILE_FRAME, 0, base, base + 1};
    if (tail) *frame = continuation;
    else if (!mdk_vm_stack_frame(&stack, continuation)) goto failed;
    if (!mdk_vm_stack_push(&stack, thunk) || !mdk_vm_stack_push(&stack, 1)) goto failed;
    apply_count = 1;
    opcode = MDK_BC_CALL_DYNAMIC;
    goto dynamic_call;
  }
array_make_with:
  frame->pc = pc;
  {
    size_t base = stack.word_count - 2;
    if (!(stack.words[base] & 1)) { reason = "array length is not Int"; goto failed; }
    value = mdk_array_make(stack.words[base], 1);
    stack.words[base] = value;
    if (!mdk_vm_stack_frame(&stack, (mdk_vm_frame){MDK_VM_ARRAY_FRAME, 0, base, base + 2})) goto failed;
  }
  goto next_frame;
array_length:
  {
    if (!mdk_vm_array(stack.words[stack.word_count - 1], &length)) { reason = "invalid array"; goto failed; }
    value = mdk_vm_tag((long long)length);
  }
  goto replace_top;
array_access:
  {
    size_t count = opcode == MDK_BC_ARRAY_SET_UNSAFE ? 3 : 2;
    size_t base = stack.word_count - count;
    mdk_vm_word index = stack.words[base], array = stack.words[base + count - 1];
    if (!mdk_vm_array(array, &length) || !(index & 1)) {
      reason = "invalid array or index"; goto failed;
    }
    long long at_index = (index - 1) / 2;
    if (at_index < 0 || (uint64_t)at_index >= length) {
      reason = "array index out of bounds"; goto failed;
    }
    mdk_vm_word *cell = (mdk_vm_word *)(uintptr_t)array;
    if (count == 3) { cell[(size_t)at_index + 1] = stack.words[base + 1]; value = 1; }
    else value = cell[(size_t)at_index + 1];
    if (!mdk_vm_stack_resize(&stack, base)) goto failed;
  }
  goto push;
/* `xs[i]` on an Array: the read, or the index error located at the read's
   site, as the prelude's `arrayIndexAt` reports it. */
array_index:
  {
    size_t base = stack.word_count - 2;
    mdk_vm_word array = stack.words[base], index = stack.words[base + 1];
    if (!mdk_vm_array(array, &length) || !(index & 1)) {
      reason = "invalid array or index"; goto failed;
    }
    long long at_index = (index - 1) / 2;
    if (at_index < 0 || (uint64_t)at_index >= length)
      mdk_oob_at_source(at_index, OPERAND(0) ? &program->sites[OPERAND(0)] : NULL);
    value = ((mdk_vm_word *)(uintptr_t)array)[(size_t)at_index + 1];
    if (!mdk_vm_stack_resize(&stack, base)) goto failed;
  }
  goto push;
string_length:
  value = stack.words[stack.word_count - 1];
  if (!mdk_vm_string(value)) { reason = "length operand is not String"; goto failed; }
  value = mdk_vm_tag(((mdk_vm_word *)(uintptr_t)value)[opcode == MDK_BC_STRING_LENGTH ? 2 : 1]);
  goto replace_top;
make_dictionary:
  {
    size_t base = stack.word_count - OPERAND(1);
    /* A witness that is the prepared one's is a dictionary already proven. */
    const mdk_vm_dictionary_template *template = program->references[OPERAND(0)].dictionary;
    if (template->prepared && (!OPERAND(1) || (OPERAND(1) == 1 && stack.words[base] == template->prepared_witness))) {
      value = template->prepared;
      if (!OPERAND(1)) goto push;
      goto replace_top;
    }
    for (size_t i = base; i < stack.word_count; ++i)
      if (stack.words[i] && !mdk_vm_dictionary(program, stack.words[i])) {
        reason = "invalid dictionary witness"; goto failed;
      }
    value = mdk_vm_dictionary_new(program->references[OPERAND(0)].dictionary, stack.words + base);
    if (!value) { reason = "dictionary allocation failed"; goto failed; }
    if (!mdk_vm_stack_resize(&stack, base)) goto failed;
  }
  goto push;
null_dictionary:
  value = 0;
  goto push;
dictionary_slot:
  value = stack.words[stack.word_count - 1];
  if (!value) mdk_dispatch_no_impl();
  if (!mdk_vm_dictionary_field(program, value, OPERAND(0), 1, &value)) {
    reason = "invalid dictionary method slot"; goto failed;
  }
  goto replace_top;
number_conversion:
  {
    size_t base = stack.word_count - (size_t)pops;
    if (!mdk_vm_number_conversion(opcode, pops ? stack.words[base] : 1, &value)) {
      reason = "invalid numeric conversion operand or allocation failure"; goto failed;
    }
    if (!mdk_vm_stack_resize(&stack, base)) goto failed;
  }
  goto push;
char_bound:
  value = mdk_vm_tag(opcode == MDK_BC_CHAR_MIN ? 0 : 0x10ffff);
  goto push;
char_code:
  value = stack.words[stack.word_count - 1];
  if (!(value & 1) || (value - 1) / 2 < 0 || (value - 1) / 2 > 0x10ffff ||
      ((value - 1) / 2 >= 0xd800 && (value - 1) / 2 <= 0xdfff)) {
    reason = "invalid Char operand"; goto failed;
  }
  goto replace_top;
int_bound:
  value = mdk_vm_tag(opcode == MDK_BC_INT_MIN ? MDK_VM_INT_LOW : MDK_VM_INT_HIGH);
  goto push;
call:
  frame->pc = pc;
  {
    const mdk_vm_reference *ref = program->references + OPERAND(0);
    if (ref->kind == 1) goto call_native;
    uint32_t target = ref->function;
    const mdk_vm_function *callee = program->functions + target;
    size_t base = stack.word_count - OPERAND(1);
    size_t words = (size_t)callee->slots + 1;
    if (words > stack.word_limit - base) goto stack_limited;
    if (!mdk_vm_stack_grow(&stack, base + words) ||
        !mdk_vm_stack_frame(&stack, (mdk_vm_frame){target, 0, base, base + words}))
      goto failed;
  }
  goto next_frame;
tail_call_at:
  if (budget.last_tail != operands || budget.tail_depth != stack.frame_count) {
    if (!mdk_vm_budget_locate(&budget, stack.frame_count, program->sites, OPERAND(2))) goto failed;
    budget.last_tail = operands;
    budget.tail_depth = stack.frame_count;
  }
  opcode = MDK_BC_TAIL_EXACT;
tail_call:
  {
    const mdk_vm_reference *ref = program->references + OPERAND(0);
    if (ref->kind == 1) goto call_native;
    uint32_t target = ref->function;
    const mdk_vm_function *callee = program->functions + target;
    uint32_t arity = OPERAND(1);
    size_t source = stack.word_count - arity, base = frame->base;
    if (source != frame->operands) { reason = "tail call leaves operands"; goto failed; }
    if (callee->slots == function->slots) {
      /* The next activation has the same layout. Its outgoing arguments
         start above all frame slots and can be copied without overlap. */
      mdk_vm_move_down(stack.words + base, stack.words + source, arity);
      memset(stack.words + base + arity, 0, (source - base) * sizeof(*stack.words));
      stack.word_count = source;
      frame->function = owner = target;
      function = callee;
      frame->pc = pc = 0;
      goto next_instruction;
    }
    size_t words = (size_t)callee->slots + 1;
    if (words > stack.word_limit - base) goto stack_limited;
    size_t end = base + words;
    if (end > stack.word_count && !mdk_vm_stack_resize(&stack, end)) goto failed;
    mdk_vm_move_down(stack.words + base, stack.words + source, arity);
    if (!mdk_vm_stack_resize(&stack, end)) goto failed;
    if (callee->slots > arity)
      memset(stack.words + base + arity, 0, (callee->slots - arity) * sizeof(*stack.words));
    stack.words[end - 1] = 0;
    *frame = (mdk_vm_frame){target, 0, base, end};
  }
  goto next_frame;
call_native:
  /* The linker checked the export and this exact call's arity. Its arguments
     already occupy the prefix of a native frame, followed by its closure. */
  {
    const mdk_vm_reference *ref = program->references + OPERAND(0);
    uint32_t count = OPERAND(1);
    size_t base = stack.word_count - count;
    if (!mdk_vm_stack_push(&stack, ref->native)) goto failed;
    if (opcode == MDK_BC_TAIL_EXACT) {
      if (base != frame->operands) { reason = "tail call leaves operands"; goto failed; }
      size_t words = (size_t)count + 1;
      mdk_vm_move_down(stack.words + frame->base, stack.words + base, words);
      mdk_vm_stack_shrink(&stack, frame->base + words);
      *frame = (mdk_vm_frame){MDK_VM_NATIVE_FRAME, 0, frame->base, stack.word_count};
    } else if (!mdk_vm_stack_frame(&stack,
                 (mdk_vm_frame){MDK_VM_NATIVE_FRAME, 0, base, stack.word_count})) goto failed;
    native_entry = ref->native_entry;
  }
  goto enter_frame;
apply_known:
  frame->pc = pc;
  {
    uint32_t count = OPERAND(1);
    size_t source = stack.word_count - count;
    value = mdk_vm_closure_of(program, program->references + OPERAND(0), NULL);
    if (!value || !mdk_vm_stack_push(&stack, value)) goto failed;
    mdk_vm_move_up(stack.words + source + 1, stack.words + source, count);
    stack.words[source] = value;
    apply_count = count;
    opcode = opcode == MDK_BC_TAIL_EXACT ? MDK_BC_TAIL_DYNAMIC : MDK_BC_CALL_DYNAMIC;
  }
  goto dynamic_call;
bytecode_dynamic_call:
  apply_count = OPERAND(0);
  frame->pc = pc;
dynamic_call:
  {
    size_t source = stack.word_count - apply_count - 1;
    mdk_vm_word callable = stack.words[source];
    if (!mdk_vm_callable(callable, program, &info)) {
      reason = "dynamic target is not a local VM callable"; goto failed;
    }
    const mdk_vm_program *callee = info.owner ? info.owner : program;
    if ((callee != program && (!program->session || callee->session != program->session)) ||
        (!info.native && info.target == callee->initializer)) {
      reason = "dynamic target is not a local VM callable"; goto failed;
    }
    if (callee != program && callee->init_state != MDK_VM_READY &&
        !mdk_vm_budget_initializing(callee)) {
      reason = "VM program is not initialized"; goto failed;
    }
    uint32_t target = info.target, saved = info.saved;
    mdk_vm_word callee_closure = info.closure;
    int tail = opcode == MDK_BC_TAIL_DYNAMIC || opcode == MDK_BC_TAIL_DYNAMIC_AT;
    if (tail && source != frame->operands) { reason = "tail call leaves operands"; goto failed; }
    if (saved) {
      if (saved > UINT32_MAX - apply_count) { reason = "VM argument count overflow"; goto failed; }
      if (saved > stack.word_limit - stack.word_count) goto stack_limited;
      if (!mdk_vm_stack_resize(&stack, stack.word_count + saved)) goto failed;
      mdk_vm_word *pap = (mdk_vm_word *)(uintptr_t)callable;
      if (apply_count)
        memmove(stack.words + source + 1 + saved, stack.words + source + 1,
                (size_t)apply_count * sizeof(*stack.words));
      memcpy(stack.words + source + 1, pap + MDK_PAP_ARGS_SLOT, (size_t)saved * sizeof(*stack.words));
      apply_count += saved;
    }
    stack.words[source] = callee_closure;
    uint32_t slots = info.native ? info.arity : callee->functions[target].slots;
    if (apply_count < info.arity) {
      value = mdk_vm_pap(callee_closure, apply_count, stack.words + source + 1);
      if (!value) { reason = "partial application allocation failed"; goto failed; }
      if (!mdk_vm_stack_resize(&stack, source)) goto failed;
      if (tail) {
        if (!mdk_vm_stack_push(&stack, value)) goto failed;
        goto return_value;
      }
      goto push_to_frame;
    }
    if ((opcode == MDK_BC_CALL_DYNAMIC_AT || opcode == MDK_BC_TAIL_DYNAMIC_AT) &&
        !mdk_vm_budget_locate(&budget, stack.frame_count + !tail, program->sites, OPERAND(1))) goto failed;
    size_t base = tail ? frame->base : source;
    if (apply_count > info.arity) {
      size_t count = (size_t)apply_count + 1;
      uint32_t remaining = apply_count - info.arity;
      if (source != base) mdk_vm_move_down(stack.words + base, stack.words + source, count);
      /* Rotate [closure, saturated args, surplus] to [surplus, closure, args].
         The continuation's words stay below the callee's cleanup boundary. */
      reverse_words(stack.words + base, (size_t)info.arity + 1);
      reverse_words(stack.words + base + info.arity + 1, remaining);
      reverse_words(stack.words + base, count);
      if (!mdk_vm_stack_resize(&stack, base + count)) goto failed;
      mdk_vm_frame continuation = {MDK_VM_APPLY_FRAME, remaining, base, base + remaining};
      if (tail) *frame = continuation;
      else if (!mdk_vm_stack_frame(&stack, continuation)) goto failed;
      source = base + remaining;
      base = source;
      apply_count = info.arity;
      tail = 0;
    }
    size_t words = (size_t)slots + 1;
    if (words > stack.word_limit - base) goto stack_limited;
    size_t end = base + words;
    if (end > stack.word_count && !mdk_vm_stack_resize(&stack, end)) goto failed;
    mdk_vm_move_down(stack.words + base, stack.words + source + 1, apply_count);
    if (slots > apply_count)
      memset(stack.words + base + apply_count, 0, (slots - apply_count) * sizeof(*stack.words));
    stack.words[end - 1] = callee_closure;
    if (!mdk_vm_stack_resize(&stack, end)) goto failed;
    if (tail) *frame = (mdk_vm_frame){target, 0, base, end};
    else if (!mdk_vm_stack_frame(&stack, (mdk_vm_frame){target, 0, base, end})) goto failed;
    if (callee != program) {
      if (stack.frame_count > 1) {
        mdk_vm_frame *caller = stack.frames + stack.frame_count - 2;
        if (caller->function != MDK_VM_RESUME_FRAME) {
          program_return *next = GC_malloc(sizeof(*next));
          if (!next) goto failed;
          *next = (program_return){budget.boundary, program, caller->function};
          budget.boundary = next;
          caller->function = MDK_VM_RESUME_FRAME;
        }
      }
      program = callee;
      budget.current_program = callee;
      budget.last_tail = NULL;
      mdk_swap_site_files(&program->site_files);
    }
    /* This frame holds the saturated arguments and the unwrapped closure
       just resolved above. No user code runs before its entry. */
    native_entry = mdk_vm_resolve_native_entry(program->adapters, callee_closure, info.native);
  }
  goto enter_frame;
return_value:
  if (stack.word_count - frame->operands != 1) { reason = "return leaves operands"; goto failed; }
  value = stack.words[stack.word_count - 1];
  if (!(value & 1)) {
    if (!mdk_vm_option_word(value) && !mdk_vm_cell(value, 1) && !mdk_vm_dictionary(program, value)) {
      reason = "VM result is not a value"; goto failed;
    }
    if (stack.frame_count == 1) {
      result_root = take_root();
      if (!result_root) { reason = "result root allocation failed"; goto failed; }
      *result_root = value;
    }
  }
  --stack.frame_count;
  if (stack.frame_count) {
    size_t base = frame->base;
    stack.words[base] = value;
    mdk_vm_stack_shrink(&stack, base + 1);
    goto next_frame;
  }
  *result = (mdk_vm_result){.value = value, .root = result_root};
  mdk_vm_budget_leave(&budget, result);
  mdk_vm_stack_destroy(&stack);
  GC_reachable_here((void *)(uintptr_t)value);
  return 1;
match_fail:
  mdk_nonexhaustive_match_source(&program->sites[OPERAND(0)]);
let_refuted:
  mdk_let_refute_source(&program->sites[OPERAND(0)]);
variant_miss:
  mdk_variant_update_miss_source((long long)pop(&stack), &program->sites[OPERAND(0)]);
replace_pair:
  (void)pop(&stack);
replace_top:
  stack.words[stack.word_count - 1] = value;
  goto next_instruction;
push:
  if (!mdk_vm_stack_push(&stack, value)) goto failed;
  goto next_instruction;
push_to_frame:
  if (!mdk_vm_stack_push(&stack, value)) goto failed;
  goto next_frame;
unsupported:
  reason = "unsupported opcode"; goto failed;
invalid_native_frame:
  reason = "invalid native VM frame"; goto failed;
stack_limited:
  stack.limit_hit = 1;
  goto failed;
exhausted:
  reason = "VM instruction limit reached";
failed:
  mdk_file_bound_restore(file_checkpoint);
  if (result_root) release_root(result_root);
  mdk_vm_error(fault, owner, at, stack.limit_hit ? "VM stack limit reached" : reason);
  if (fault) fault->stack_limit = stack.limit_hit;
  mdk_vm_budget_leave(&budget, NULL);
  mdk_vm_stack_destroy(&stack);
  return 0;
}

#undef OPERAND

static int check_entry(const mdk_vm_program *program, uint32_t entry, mdk_vm_word closure,
                       const mdk_vm_word *arguments, uint32_t count,
                       mdk_vm_result *result, mdk_vm_fault *fault) {
  if (fault) *fault = (mdk_vm_fault){NULL, UINT32_MAX, 0, 0};
  if (result) memset(result, 0, sizeof(*result));
  if (!program || !result || (!closure && entry >= program->function_count))
    return mdk_vm_error(fault, entry, 0, "invalid VM entry");
  if ((!closure && program->functions[entry].arguments != count) || (count && !arguments))
    return mdk_vm_error(fault, entry, 0, "VM entry arity mismatch");
  if (!closure && program->functions[entry].captures)
    return mdk_vm_error(fault, entry, 0, "VM entry requires a closure");
  return 1;
}

int mdk_vm_initialize(mdk_vm_program *program, mdk_vm_limits limits, mdk_vm_fault *fault) {
  if (fault) *fault = (mdk_vm_fault){NULL, UINT32_MAX, 0, 0};
  if (!program) return mdk_vm_error(fault, UINT32_MAX, 0, "invalid VM program");
  if (program->init_state == MDK_VM_READY) return 1;
  if (program->init_state != MDK_VM_LOADED)
    return mdk_vm_error(fault, program->initializer, 0, "VM initialization is running or failed");
  program->init_state = MDK_VM_INITIALIZING;
  mdk_vm_result result = {0};
  int ok = 1;
  const struct mdk_site_file_table *previous = mdk_swap_site_files(&program->site_files);
  mdk_vm_package_initialize(program->library, program->needed, program->needed_count);
  if (program->initializer != UINT32_MAX) {
    /* The performed log holds the compiler's own calls too; a program's are
       the ones between a `begin` line and its `end`. */
    mdk_performed_line("begin\n", 6);
    ok = check_entry(program, program->initializer, 0, NULL, 0, &result, fault) &&
         execute(program, program->initializer, 0, NULL, 0, &limits, &result, fault);
    mdk_performed_line("end\n", 4);
    if (ok && result.value != 1)
      ok = mdk_vm_error(fault, program->initializer, 0, "initializer did not return Unit");
  }
  for (uint32_t i = 0; ok && i < program->reference_count; ++i)
    if (program->references[i].global && !program->references[i].global->written)
      ok = mdk_vm_error(fault, program->initializer, 0, "initializer left a global unset");
  mdk_vm_result_destroy(&result);
  if (!ok)
    for (uint32_t i = 0; i < program->reference_count; ++i)
      if (program->references[i].global) {
        program->references[i].global->value = 0;
        program->references[i].global->written = 0;
      }
  program->init_state = ok ? MDK_VM_READY : MDK_VM_INIT_FAILED;
  mdk_swap_site_files(previous);
  return ok;
}

static int public_entry(const mdk_vm_program *program, uint32_t entry,
                          mdk_vm_result *result, mdk_vm_fault *fault) {
  if (result) memset(result, 0, sizeof(*result));
  if (!program || entry >= program->function_count)
    return mdk_vm_error(fault, entry, 0, "invalid VM entry");
  if (program->init_state != MDK_VM_READY && !mdk_vm_budget_initializing(program))
    return mdk_vm_error(fault, entry, 0, "VM program is not initialized");
  if (entry == program->initializer)
    return mdk_vm_error(fault, entry, 0, "initializer is not a public entry");
  return 1;
}

static int execute_entry(const mdk_vm_program *program, uint32_t entry, mdk_vm_word closure,
                         const mdk_vm_word *arguments, uint32_t count, mdk_vm_limits limits,
                         mdk_vm_result *result, mdk_vm_fault *fault) {
  if (!check_entry(program, entry, closure, arguments, count, result, fault)) return 0;
  const struct mdk_site_file_table *previous = mdk_swap_site_files(&program->site_files);
  int ok = execute(program, entry, closure, arguments, count, &limits, result, fault);
  mdk_swap_site_files(previous);
  return ok;
}

int mdk_vm_run(const mdk_vm_program *program, uint32_t entry, mdk_vm_limits limits,
               mdk_vm_result *result, mdk_vm_fault *fault) {
  if (!public_entry(program, entry, result, fault)) return 0;
  mdk_performed_line("begin\n", 6);
  int ok = execute_entry(program, entry, 0, NULL, 0, limits, result, fault);
  mdk_performed_line("end\n", 4);
  return ok;
}

int mdk_vm_apply(long long closure, const long long *arguments, uint32_t count,
                 mdk_vm_limits limits, mdk_vm_result *result, mdk_vm_fault *fault) {
  mdk_vm_callable_info info;
  /* An ordinary native closure has no program to execute under; hosts call it
     through its own vector. */
  if (!mdk_vm_callable(closure, NULL, &info) || !info.owner) {
    if (result) memset(result, 0, sizeof(*result));
    return mdk_vm_error(fault, UINT32_MAX, 0, "target is not a VM callable");
  }
  return mdk_vm_apply_resolved(info.owner, info.target, closure, arguments, count, limits, result, fault);
}

int mdk_vm_apply_resolved(const mdk_vm_program *program, uint32_t target, mdk_vm_word closure,
                          const mdk_vm_word *arguments, uint32_t count, mdk_vm_limits limits,
                          mdk_vm_result *result, mdk_vm_fault *fault) {
  if (target == MDK_VM_NATIVE_FRAME) {
    if (result) memset(result, 0, sizeof(*result));
    if (program->init_state != MDK_VM_READY && !mdk_vm_budget_initializing(program))
      return mdk_vm_error(fault, target, 0, "VM program is not initialized");
  } else if (!public_entry(program, target, result, fault)) return 0;
  return execute_entry(program, target, closure, arguments, count, limits, result, fault);
}

/* Language callbacks run with the language entry's limits. Their results are
   returned to the C stack, which the collector scans. */
static const mdk_vm_limits callback_limits = {MDK_VM_LANGUAGE_WORDS, MDK_VM_LANGUAGE_FRAMES, 0};

/* Out of line: a callback's C frame is paid at every depth of a recursion
   through library code, and holds no message. */
static _Noreturn __attribute__((noinline, cold)) void callback_failed(const mdk_vm_fault *fault) {
  if (fault->stack_limit) mdk_vm_stack_overflow();
  char message[512];
  snprintf(message, sizeof(message), "VM callback: %s at %u:%zu",
           fault->reason ? fault->reason : "execution failed", fault->function, fault->offset);
  mdk_panic_source(mdk_runtime_string(message), NULL);
}

/* Per thread, not in the C frame, for the same reason. Read as soon as the
   execution that wrote it returns, before another can run. */
static _Thread_local struct {
  mdk_vm_result result;
  mdk_vm_fault fault;
} callback_outcome;

static mdk_vm_word run_callback(mdk_vm_word closure, const mdk_vm_word *arguments,
                                const mdk_vm_program *program, uint32_t target, uint32_t count) {
  mdk_vm_result *result = &callback_outcome.result;
  mdk_vm_fault *fault = &callback_outcome.fault;
  if ((program->init_state != MDK_VM_READY || target == program->initializer) &&
      !public_entry(program, target, NULL, fault)) callback_failed(fault);
  const struct mdk_site_file_table *previous = mdk_swap_site_files(&program->site_files);
  int ok = execute(program, target, closure, arguments, count,
                   &callback_limits, result, fault);
  mdk_swap_site_files(previous);
  if (!ok) callback_failed(fault);
  mdk_vm_word value = result->value;
  if (result->root) release_root(result->root);
  GC_reachable_here((void *)(uintptr_t)closure);
  return value;
}

/* A callback that runs outside its own program sees that program's arguments. */
static __attribute__((noinline)) mdk_vm_word run_scoped_callback(mdk_vm_word closure,
    const mdk_vm_word *arguments, const mdk_vm_program *program, uint32_t target, uint32_t count) {
  struct mdk_args_scope scope;
  mdk_args_scope_enter(&scope, program->arguments);
  mdk_vm_word value = run_callback(closure, arguments, program, target, count);
  mdk_args_scope_leave(&scope);
  return value;
}

mdk_vm_word mdk_vm_enter_closure(mdk_vm_word closure, const mdk_vm_word *arguments) {
  const mdk_vm_program *program;
  uint32_t target;
  if (!mdk_vm_closure_target(closure, mdk_vm_budget_program(), &program, &target))
    mdk_panic_source(mdk_runtime_string("invalid VM callback closure"), NULL);
  mdk_vm_function *function = program->functions + target;
  uint32_t count = function->arguments;
  if (function->leaf_words && program->init_state == MDK_VM_READY) {
    mdk_vm_word value;
    mdk_vm_leaf_outcome outcome = mdk_vm_leaf_run(program, function, closure, arguments, &value);
    if (outcome == MDK_VM_LEAF_FINISHED) return value;
    if (outcome == MDK_VM_LEAF_STOPPED) count = RESUMED;
  }
  if (program->arguments && !mdk_args_scope_holds(program->arguments))
    return run_scoped_callback(closure, arguments, program, target, count);
  return run_callback(closure, arguments, program, target, count);
}
