#include <time.h>
#include "medaka_abi.h"
#include "vm/closure.h"
#include "vm/constructor.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include "vm/vm.h"
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <gc.h>

extern long long mdk_str_lit(const char *, long long);

typedef struct { unsigned char bytes[128]; size_t size; } object;
static void word(object *o, uint32_t value) {
  for (unsigned i = 0; i < 4; ++i) o->bytes[o->size++] = (unsigned char)(value >> (8 * i));
}
static object fixture(void) {
  object o = {{'M','D','K','B'}, 4};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  word(&o, 1); o.bytes[o.size++] = 'm'; o.bytes[o.size++] = 0; word(&o, 0);
  word(&o, 0); /* constants */
  word(&o, 0); /* references */
  word(&o, 1); /* functions */
  word(&o, 1); o.bytes[o.size++] = 'a';
  word(&o, 2); word(&o, 2); word(&o, 0);
  const unsigned char code[] = {
    MDK_BC_LOAD_SLOT, 0, 0, 0, 0, MDK_BC_LOAD_SLOT, 1, 0, 0, 0,
    MDK_BC_APPEND_SEQUENCE, MDK_BC_RETURN,
  };
  word(&o, (uint32_t)sizeof(code));
  memcpy(o.bytes + o.size, code, sizeof(code)); o.size += sizeof(code);
  word(&o, 1); o.bytes[o.size++] = 0; /* no source site */
  o.bytes[o.size++] = 0; /* no initializer */
  return o;
}
static mdk_vm_word cons(mdk_vm_word head, mdk_vm_word tail) {
  mdk_vm_word fields[] = {head, tail};
  return mdk_vm_make_cell(MDK_TAG_CONS, 2, fields);
}
static int append(mdk_vm_word closure, mdk_vm_word left, mdk_vm_word right,
                  mdk_vm_result *result, mdk_vm_fault *fault) {
  mdk_vm_word args[] = {left, right};
  return mdk_vm_apply(closure, args, 2, (mdk_vm_limits){128, 16, 100}, result, fault);
}
static int refuses(mdk_vm_word closure, mdk_vm_word left, mdk_vm_word right) {
  mdk_vm_result result = {0}; mdk_vm_fault fault;
  int ok = append(closure, left, right, &result, &fault);
  if (ok) mdk_vm_result_destroy(&result);
  return !ok && fault.reason &&
    !strcmp(fault.reason, "append operands are not matching String or List values");
}

static int builders(const mdk_vm_program *program) {
  const mdk_vm_word nil = MDK_TAG_NIL * 2 + 1;
  mdk_vm_word builder = mdk_vm_list_builder_new(), result = 0, projected;
  size_t length;
  if (!builder || mdk_vm_array(builder, &length) || mdk_vm_cons(builder) ||
      mdk_vm_tuple(builder, 3) || mdk_vm_project_field(program, builder, 0, &projected) ||
      mdk_vm_list_builder_finish(builder, 3, &result)) return 1;
  mdk_vm_word *cell = mdk_vm_cell(builder, 4);
  mdk_vm_word copy = mdk_vm_make_cell(cell[0], 3, cell + 1);
  if (mdk_vm_list_builder_append(copy, 1) ||
      mdk_vm_list_builder_finish(copy, nil, &result)) return 1;
  for (int i = 0; i < 2000; ++i) {
    if (!mdk_vm_list_builder_append(builder, 2 * i + 1)) return 1;
    if (i % 97 == 0) GC_gcollect();
  }
  mdk_vm_word tail = cons(9001, nil);
  if (!mdk_vm_list_builder_finish(builder, tail, &result) ||
      mdk_vm_list_builder_append(builder, 1) ||
      mdk_vm_list_builder_finish(builder, nil, &projected)) return 1;
  for (int i = 0; i < 2000; ++i) {
    cell = mdk_vm_cell(result, 3);
    if (!cell || cell[0] != MDK_TAG_CONS || cell[1] != 2 * i + 1) return 1;
    result = cell[2];
  }
  if (result != tail || !mdk_vm_list(result)) return 1;
  builder = mdk_vm_list_builder_new();
  if (!mdk_vm_list_builder_finish(builder, tail, &result) || result != tail) return 1;
  builder = mdk_vm_list_builder_new();
  return !mdk_vm_list_builder_finish(builder, nil, &result) || result != nil;
}

/* An accumulator is walked once, not at every append onto it: 40,000 appends
   that each walked the list so far would visit 800 million cells. The memo
   that makes it so vouches only for the list it saw: a long improper list and
   a long cycle are refused after it, as left or right operand. */
static int remembered(mdk_vm_word closure) {
  const mdk_vm_word nil = MDK_TAG_NIL * 2 + 1;
  mdk_vm_result result = {0}; mdk_vm_fault fault;
  mdk_vm_word acc = nil, one = cons(3, nil);
  clock_t start = clock();
  for (int i = 0; i < 40000; ++i) {
    if (!append(closure, one, acc, &result, &fault)) return 1;
    acc = result.value;
    mdk_vm_result_destroy(&result);
  }
  if ((double)(clock() - start) / CLOCKS_PER_SEC > 2.0) return 1;
  size_t length = 0;
  for (mdk_vm_word at = acc; at != nil; at = ((mdk_vm_word *)(uintptr_t)at)[2]) ++length;
  if (length != 40000 || !mdk_vm_list(acc)) return 1;
  mdk_vm_word front = cons(5, acc);
  if (!append(closure, one, front, &result, &fault)) return 1;
  mdk_vm_word *first = mdk_vm_cell(result.value, 3);
  if (!first || first[1] != 3 || first[2] != front) return 1;
  mdk_vm_result_destroy(&result);
  mdk_vm_word improper = 3, ring = cons(3, nil), last = ring;
  for (int i = 0; i < 100; ++i) {
    improper = cons(2 * i + 1, improper);
    ring = cons(2 * i + 1, ring);
  }
  ((mdk_vm_word *)(uintptr_t)last)[2] = ring;
  return !refuses(closure, nil, improper) || !refuses(closure, improper, nil) ||
         !refuses(closure, nil, ring) || !refuses(closure, ring, acc) ||
         !refuses(closure, acc, improper);
}

int vm_sequence_tests(void) {
  object o = fixture(); mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(o.bytes, o.size, &fault);
  mdk_vm_result result = {0};
  if (!program || builders(program)) goto fail;
  mdk_vm_word closure = mdk_vm_closure_new(program, 0, NULL);
  const mdk_vm_word nil = MDK_TAG_NIL * 2 + 1;
  mdk_vm_word tail = cons(7, nil);
  mdk_vm_word left = cons(3, cons(5, nil));
  if (!closure || !tail || !left || !append(closure, left, tail, &result, &fault)) goto fail;
  mdk_vm_word *one = mdk_vm_cell(result.value, 3);
  mdk_vm_word *two = one ? mdk_vm_cell(one[2], 3) : NULL;
  if (!one || one[0] != MDK_TAG_CONS || one[1] != 3 || !two ||
      two[0] != MDK_TAG_CONS || two[1] != 5 || two[2] != tail || result.value == left) goto fail;
  mdk_vm_result_destroy(&result);
  if (!append(closure, nil, tail, &result, &fault) || result.value != tail) goto fail;
  mdk_vm_result_destroy(&result);
  if (!append(closure, nil, nil, &result, &fault) || result.value != nil) goto fail;
  mdk_vm_result_destroy(&result);
  if (!append(closure, left, nil, &result, &fault)) goto fail;
  one = mdk_vm_cell(result.value, 3);
  two = one ? mdk_vm_cell(one[2], 3) : NULL;
  if (!one || one[1] != 3 || !two || two[1] != 5 || two[2] != nil) goto fail;
  mdk_vm_result_destroy(&result);

  mdk_vm_word a = mdk_str_lit("A\xc3\xa9", 3), b = mdk_str_lit("\xf0\x9f\x90\x9f", 4);
  if (!append(closure, a, b, &result, &fault) || !mdk_vm_string(result.value)) goto fail;
  mdk_vm_word *str = mdk_vm_cell(result.value, 3);
  if (str[1] != 7 || str[2] != 3 ||
      memcmp((unsigned char *)str + MDK_STRING_BYTES_OFFSET, "A\xc3\xa9\xf0\x9f\x90\x9f", 7)) goto fail;
  mdk_vm_result_destroy(&result);

  mdk_vm_word improper = cons(3, 3);
  mdk_vm_word cycle = cons(3, nil);
  mdk_vm_word *cycle_cell = mdk_vm_cell(cycle, 3);
  if (!cycle_cell) goto fail;
  cycle_cell[2] = cycle;
  mdk_vm_word tuple_fields[] = {3, 5};
  mdk_vm_word wrong = mdk_vm_make_cell(MDK_TUPLE_TAG, 2, tuple_fields);
  if (!refuses(closure, improper, nil) || !refuses(closure, nil, improper) ||
      !refuses(closure, cycle, nil) || !refuses(closure, nil, cycle) ||
      !refuses(closure, a, tail) || !refuses(closure, tail, a) ||
      !refuses(closure, wrong, nil) || !refuses(closure, nil, wrong)) goto fail;
  if (remembered(closure)) goto fail;
  mdk_vm_program_destroy(program);
  return 0;
fail:
  mdk_vm_result_destroy(&result);
  mdk_vm_program_destroy(program);
  fprintf(stderr, "VM sequence append regression failed\n");
  return 1;
}
