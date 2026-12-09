#include "medaka_abi.h"
#include "vm/integer.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include <gc.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static mdk_vm_word scalar(int64_t n) {
  uint64_t bits = ((uint64_t)n << 1) | 1;
  mdk_vm_word result;
  memcpy(&result, &bits, sizeof(result));
  return result;
}

static mdk_vm_word box(mdk_vm_word header, uint64_t bits) {
  mdk_vm_word field;
  memcpy(&field, &bits, sizeof(field));
  return mdk_vm_make_cell(header, 1, &field);
}

static int scalar_case(unsigned op, int64_t input, int64_t expected) {
  mdk_vm_word in[] = {scalar(input)}, out = 0;
  return mdk_vm_integer(op, in, &out) && out == scalar(expected);
}

static int box_case(unsigned op, mdk_vm_word left, mdk_vm_word right,
                    mdk_vm_word header, uint64_t expected) {
  mdk_vm_word in[] = {left, right}, out = 0;
  if (!mdk_vm_integer(op, in, &out)) return 0;
  mdk_vm_word *cell = mdk_vm_cell(out, 2);
  uint64_t actual;
  if (!cell || cell[0] != header) return 0;
  memcpy(&actual, cell + MDK_BOX_PAYLOAD_SLOT, sizeof(actual));
  return actual == expected;
}

static int rejects(unsigned op, mdk_vm_word left, mdk_vm_word right) {
  mdk_vm_word in[] = {left, right}, out = 0;
  return !mdk_vm_integer(op, in, &out);
}

static int cached_boxes(void) {
  mdk_vm_u64_cache recent = {0};
  uint64_t bits;
  mdk_vm_word first = mdk_vm_box_u64(&recent, UINT64_MAX);
  if (!first || !mdk_vm_u64_bits(&recent, first, &bits) || bits != UINT64_MAX) return 0;
  /* Evict entries while a live value can also reach the ordinary cell reader. */
  for (uint64_t n = 0; n < 128; ++n) {
    mdk_vm_word value = mdk_vm_box_u64(&recent, n);
    if (!value || !mdk_vm_u64_bits(&recent, value, &bits) || bits != n) return 0;
  }
  GC_gcollect();
  return mdk_vm_u64_bits(&recent, first, &bits) && bits == UINT64_MAX &&
         !mdk_vm_u64_bits(&recent, box(MDK_I64_TAG, UINT64_MAX), &bits);
}

static int repeated_small_results(void) {
  mdk_vm_u64_cache recent = {0};
  mdk_vm_word zero = mdk_vm_box_u64(&recent, 0);
  mdk_vm_word one = mdk_vm_box_u64(&recent, 1);
  if (!zero || !one || zero == one) return 0;
  for (uint64_t bits = 2; bits < 130; ++bits)
    if (!mdk_vm_box_u64(&recent, bits)) return 0;
  GC_gcollect();
  if (mdk_vm_box_u64(&recent, 0) != zero || mdk_vm_box_u64(&recent, 1) != one) return 0;
  uint64_t bits;
  return mdk_vm_u64_bits(&recent, zero, &bits) && bits == 0 &&
         mdk_vm_u64_bits(&recent, one, &bits) && bits == 1;
}

int vm_integer_test(void) {
  if (!cached_boxes() || !repeated_small_results()) goto fail;
  const struct { unsigned op; int64_t input, expected; } cases[] = {
    {MDK_BC_U8_TRUNCATE, -1, 255}, {MDK_BC_U8_TRUNCATE, 256, 0},
    {MDK_BC_U16_TRUNCATE, -1, 65535}, {MDK_BC_U16_TRUNCATE, 65536, 0},
    {MDK_BC_U32_TRUNCATE, -1, INT64_C(4294967295)},
    {MDK_BC_U32_TRUNCATE, INT64_C(4294967296), 0},
    {MDK_BC_I32_TRUNCATE, INT64_C(2147483648), INT32_MIN},
    {MDK_BC_I32_TRUNCATE, INT64_C(4294967295), -1},
    {MDK_BC_I32_TRUNCATE, -INT64_C(2147483649), INT32_MAX},
    {MDK_BC_U8_TO_INT, 0, 0}, {MDK_BC_U8_TO_INT, 255, 255},
    {MDK_BC_U16_TO_INT, 0, 0}, {MDK_BC_U16_TO_INT, 65535, 65535},
    {MDK_BC_U32_TO_INT, 0, 0}, {MDK_BC_U32_TO_INT, INT64_C(4294967295), INT64_C(4294967295)},
    {MDK_BC_I32_TO_INT, INT32_MIN, INT32_MIN}, {MDK_BC_I32_TO_INT, INT32_MAX, INT32_MAX},
  };
  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i)
    if (!scalar_case(cases[i].op, cases[i].input, cases[i].expected)) goto fail;
  if (!rejects(MDK_BC_U8_TO_INT, scalar(-1), 0) ||
      !rejects(MDK_BC_U8_TO_INT, scalar(256), 0) ||
      !rejects(MDK_BC_U16_TO_INT, scalar(-1), 0) ||
      !rejects(MDK_BC_U16_TO_INT, scalar(65536), 0) ||
      !rejects(MDK_BC_U32_TO_INT, scalar(-1), 0) ||
      !rejects(MDK_BC_U32_TO_INT, scalar(INT64_C(4294967296)), 0) ||
      !rejects(MDK_BC_I32_TO_INT, scalar(INT64_C(2147483648)), 0) ||
      !rejects(MDK_BC_I32_TO_INT, scalar(-INT64_C(2147483649)), 0)) goto fail;

  mdk_vm_word a = box(MDK_U64_TAG, UINT64_C(0xf0f0000000000001));
  mdk_vm_word b = box(MDK_U64_TAG, UINT64_C(0x0ff0ffffffffffff));
  mdk_vm_word top = box(MDK_U64_TAG, UINT64_MAX);
  mdk_vm_word signed_box = box(MDK_I64_TAG, UINT64_C(0x8000000000000001));
  if (!a || !b || !top || !signed_box) goto fail;
  if (!box_case(MDK_BC_U64_TRUNCATE, scalar(-1), 0, MDK_U64_TAG, UINT64_MAX) ||
      !box_case(MDK_BC_U64_AND, a, b, MDK_U64_TAG, UINT64_C(0x00f0000000000001)) ||
      !box_case(MDK_BC_U64_OR, a, b, MDK_U64_TAG, UINT64_C(0xfff0ffffffffffff)) ||
      !box_case(MDK_BC_U64_XOR, a, b, MDK_U64_TAG, UINT64_C(0xff00fffffffffffe)) ||
      !box_case(MDK_BC_U64_MUL_HIGH, top, top, MDK_U64_TAG, UINT64_C(0xfffffffffffffffe)) ||
      !box_case(MDK_BC_I64_FROM_BITS, a, 0, MDK_I64_TAG, UINT64_C(0xf0f0000000000001)) ||
      !box_case(MDK_BC_I64_TO_BITS, signed_box, 0, MDK_U64_TAG, UINT64_C(0x8000000000000001))) goto fail;
  mdk_vm_word input[] = {top}, out = 0;
  if (!mdk_vm_integer(MDK_BC_U64_TO_INT, input, &out) || out != scalar(-1)) goto fail;
  input[0] = a;
  if (!mdk_vm_integer(MDK_BC_I64_FROM_BITS, input, &out) ||
      !box_case(MDK_BC_I64_TO_BITS, out, 0, MDK_U64_TAG, UINT64_C(0xf0f0000000000001))) goto fail;
  const struct { int64_t n; uint64_t left, right; } shifts[] = {
    {-1, 0, 0}, {0, UINT64_MAX, UINT64_MAX},
    {63, UINT64_C(0x8000000000000000), 1}, {64, 0, 0},
    {INT64_C(4611686018427387903), 0, 0},
  };
  for (size_t i = 0; i < sizeof(shifts) / sizeof(shifts[0]); ++i)
    if (!box_case(MDK_BC_U64_SHL, top, scalar(shifts[i].n), MDK_U64_TAG, shifts[i].left) ||
        !box_case(MDK_BC_U64_SHR, top, scalar(shifts[i].n), MDK_U64_TAG, shifts[i].right)) goto fail;
  if (!rejects(MDK_BC_U8_TRUNCATE, a, 0) ||
      !rejects(MDK_BC_U64_TRUNCATE, a, 0) ||
      !rejects(MDK_BC_U64_TO_INT, scalar(1), 0) ||
      !rejects(MDK_BC_U64_AND, a, signed_box) ||
      !rejects(MDK_BC_U64_SHL, a, b) ||
      !rejects(MDK_BC_I64_FROM_BITS, signed_box, 0) ||
      !rejects(MDK_BC_I64_TO_BITS, a, 0) ||
      !rejects(MDK_BC_U64_TO_INT, 0, 0)) goto fail;
  return 0;
fail:
  fprintf(stderr, "VM integer primitive regression failed\n");
  return 1;
}
