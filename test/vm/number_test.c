#include "medaka_abi.h"
#include "vm/number.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include "vm/vm.h"
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static uint64_t double_bits(double value) {
  uint64_t bits; memcpy(&bits, &value, sizeof(bits)); return bits;
}

static int constant(unsigned kind, uint64_t bits, mdk_vm_word expected_header) {
  if (!mdk_vm_number_fits(kind, bits)) return 0;
  mdk_vm_word value = mdk_vm_number(kind, bits);
  uint64_t got;
  if (!value || !mdk_vm_number_bits(kind, value, &got) || got != bits) return 0;
  if (expected_header) {
    mdk_vm_word *cell = mdk_vm_cell(value, 2);
    uint64_t payload;
    if (!cell || cell[0] != expected_header) return 0;
    memcpy(&payload, cell + MDK_BOX_PAYLOAD_SLOT, sizeof(payload));
    if (payload != bits) return 0;
  }
  return 1;
}

static int binary(unsigned op, unsigned kind, uint64_t a, uint64_t b, uint64_t expected, int cmp) {
  mdk_vm_word left = mdk_vm_number(kind, a), right = mdk_vm_number(kind, b), result = 0;
  uint64_t actual;
  if (!left || !right || !mdk_vm_number_binary(op, kind, left, right, &result)) return 0;
  if (cmp) return result == (expected ? 3 : 1);
  return mdk_vm_number_bits(kind, result, &actual) && actual == expected;
}

static int conversion(unsigned op, unsigned kind, uint64_t input, unsigned result_kind, uint64_t expected) {
  mdk_vm_word value = mdk_vm_number(kind, input), result = 0; uint64_t got;
  return value && mdk_vm_number_conversion(op, value, &result) &&
      mdk_vm_number_bits(result_kind, result, &got) && got == expected;
}

typedef struct { unsigned char data[160]; size_t size; } numeric_object;
static void object_word(numeric_object *o, uint32_t v) {
  for (unsigned i = 0; i < 4; ++i) o->data[o->size++] = (unsigned char)(v >> (8 * i));
}
static void object_constant(numeric_object *o, unsigned kind, uint64_t value) {
  o->data[o->size++] = 0; o->data[o->size++] = (unsigned char)kind;
  object_word(o, (uint32_t)value); object_word(o, (uint32_t)(value >> 32));
}

/* op == RETURN means a literal-only function; NEGATE is unary. */
static numeric_object numeric_fixture(unsigned kind, uint64_t a, uint64_t b, unsigned op) {
  numeric_object o = {{'M', 'D', 'K', 'B'}, 4};
  object_word(&o, MDK_BCO_FORMAT_VERSION); object_word(&o, MDK_BC_ISA_VERSION); object_word(&o, MDK_ABI_VERSION);
  object_word(&o, 1); o.data[o.size++] = 'm'; o.data[o.size++] = 0; object_word(&o, 0);
  object_word(&o, 2); object_constant(&o, kind, a); object_constant(&o, kind, b);
  object_word(&o, 0); /* references */
  object_word(&o, 1); object_word(&o, 1); o.data[o.size++] = 'f';
  object_word(&o, 0); object_word(&o, 0); object_word(&o, 0);
  unsigned len = op == MDK_BC_RETURN ? 6 : (op == MDK_BC_NEGATE || op == MDK_BC_TEST_LITERAL) ? 11 : 16;
  object_word(&o, len);
  o.data[o.size++] = MDK_BC_CONST; object_word(&o, 0);
  if (op != MDK_BC_RETURN) {
    if (op != MDK_BC_NEGATE && op != MDK_BC_TEST_LITERAL) { o.data[o.size++] = MDK_BC_CONST; object_word(&o, 1); }
    o.data[o.size++] = (unsigned char)op; object_word(&o, op == MDK_BC_TEST_LITERAL ? 1 : kind);
  }
  o.data[o.size++] = MDK_BC_RETURN;
  object_word(&o, 1); o.data[o.size++] = 0; o.data[o.size++] = 0;
  return o;
}

static int numeric_run(unsigned kind, uint64_t a, uint64_t b, unsigned op, uint64_t expected, int cmp) {
  numeric_object o = numeric_fixture(kind, a, b, op); mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(o.data, o.size, &fault);
  if (!program) return 0;
  mdk_vm_result result = {0}; uint64_t bits = 0;
  int ok = mdk_vm_run(program, 0, (mdk_vm_limits){64, 4, 100}, &result, &fault);
  if (ok) ok = cmp ? result.value == (expected ? 3 : 1) :
      mdk_vm_number_bits(kind, result.value, &bits) && bits == expected;
  mdk_vm_program_destroy(program); mdk_vm_result_destroy(&result);
  return ok;
}

static int numeric_refused(unsigned kind, uint64_t value, const char *reason) {
  numeric_object o = numeric_fixture(kind, value, 0, MDK_BC_RETURN); mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(o.data, o.size, &fault);
  if (program) { mdk_vm_program_destroy(program); return 0; }
  return fault.reason && !strcmp(fault.reason, reason);
}

int vm_number_tests(void) {
  const struct { unsigned kind; uint64_t bits; mdk_vm_word header; } constants[] = {
    {MDK_BC_KIND_INT, UINT64_C(0x3fffffffffffffff), 0},
    {MDK_BC_KIND_INT, UINT64_C(0xc000000000000000), 0},
    {MDK_BC_KIND_U8, UINT8_MAX, 0}, {MDK_BC_KIND_U16, UINT16_MAX, 0},
    {MDK_BC_KIND_U32, UINT32_MAX, 0}, {MDK_BC_KIND_I32, UINT32_C(0x7fffffff), 0},
    {MDK_BC_KIND_I32, UINT32_C(0x80000000), 0},
    {MDK_BC_KIND_I32, UINT32_MAX, 0},
    {MDK_BC_KIND_U64, UINT64_MAX, MDK_U64_TAG},
    {MDK_BC_KIND_I64, UINT64_C(0x8000000000000000), MDK_I64_TAG},
    {MDK_BC_KIND_FLOAT, UINT64_C(0x8000000000000000), MDK_FLOAT_TAG},
    {MDK_BC_KIND_FLOAT, UINT64_C(0x7ff8000000001234), MDK_FLOAT_TAG},
  };
  for (size_t i = 0; i < sizeof(constants) / sizeof(constants[0]); ++i)
    if (!constant(constants[i].kind, constants[i].bits, constants[i].header) ||
        !numeric_run(constants[i].kind, constants[i].bits, 0, MDK_BC_RETURN, constants[i].bits, 0)) goto fail;
  if (!numeric_refused(99, 0, "unsupported numeric representation") ||
      !numeric_refused(MDK_BC_KIND_U8, 256, "numeric constant exceeds its representation") ||
      !numeric_refused(MDK_BC_KIND_U16, 65536, "numeric constant exceeds its representation") ||
      !numeric_refused(MDK_BC_KIND_U32, UINT64_C(0x100000000), "numeric constant exceeds its representation") ||
      !numeric_refused(MDK_BC_KIND_I32, UINT64_C(0xffffffff80000000), "numeric constant exceeds its representation") ||
      !numeric_refused(MDK_BC_KIND_INT, UINT64_C(0x4000000000000000), "numeric constant exceeds its representation")) goto fail;
  if (mdk_vm_number_fits(MDK_BC_KIND_INT, UINT64_C(0x4000000000000000)) ||
      mdk_vm_number_fits(MDK_BC_KIND_INT, UINT64_C(0xbfffffffffffffff)) ||
      mdk_vm_number_fits(MDK_BC_KIND_U8, 256) ||
      mdk_vm_number_fits(MDK_BC_KIND_U16, 65536) ||
      mdk_vm_number_fits(MDK_BC_KIND_U32, UINT64_C(0x100000000)) ||
      mdk_vm_number_fits(MDK_BC_KIND_I32, UINT64_C(0xffffffff80000000)) ||
      mdk_vm_number_fits(99, 0)) goto fail;
  const struct { unsigned op, kind; uint64_t a, b, expected; int cmp; } tests[] = {
    {MDK_BC_ADD, MDK_BC_KIND_U8, 255, 1, 0, 0},
    {MDK_BC_SUB, MDK_BC_KIND_U16, 0, 1, 65535, 0},
    {MDK_BC_MUL, MDK_BC_KIND_U32, UINT32_MAX, 2, UINT32_C(0xfffffffe), 0},
    {MDK_BC_ADD, MDK_BC_KIND_U64, UINT64_MAX, 1, 0, 0},
    {MDK_BC_MUL, MDK_BC_KIND_U64, UINT64_MAX, 2, UINT64_MAX - 1, 0},
    {MDK_BC_DIV, MDK_BC_KIND_U64, UINT64_MAX, 2, UINT64_C(0x7fffffffffffffff), 0},
    {MDK_BC_GT, MDK_BC_KIND_U64, UINT64_MAX, 1, 1, 1},
    {MDK_BC_LT, MDK_BC_KIND_U32, UINT32_MAX, 1, 0, 1},
    {MDK_BC_LT, MDK_BC_KIND_I32, UINT32_C(0x80000000), 1, 1, 1},
    {MDK_BC_LT, MDK_BC_KIND_I64, UINT64_C(0x8000000000000000), 1, 1, 1},
    {MDK_BC_DIV, MDK_BC_KIND_I32, UINT32_C(0x80000000), UINT32_MAX, UINT32_C(0x80000000), 0},
    {MDK_BC_REM, MDK_BC_KIND_I32, UINT32_C(0x80000000), UINT32_MAX, 0, 0},
    {MDK_BC_DIV, MDK_BC_KIND_I64, UINT64_C(0x8000000000000000), UINT64_MAX, UINT64_C(0x8000000000000000), 0},
    {MDK_BC_REM, MDK_BC_KIND_I64, UINT64_C(0x8000000000000000), UINT64_MAX, 0, 0},
    {MDK_BC_EQ, MDK_BC_KIND_FLOAT, 0, UINT64_C(0x8000000000000000), 1, 1},
    {MDK_BC_EQ, MDK_BC_KIND_FLOAT, UINT64_C(0x7ff8000000000000), UINT64_C(0x7ff8000000000000), 0, 1},
    {MDK_BC_NE, MDK_BC_KIND_FLOAT, UINT64_C(0x7ff8000000000000), 0, 1, 1},
    {MDK_BC_LE, MDK_BC_KIND_FLOAT, UINT64_C(0x7ff8000000000000), 0, 0, 1},
    {MDK_BC_GT, MDK_BC_KIND_FLOAT, UINT64_C(0x7ff0000000000000), 0, 1, 1},
    {MDK_BC_ADD, MDK_BC_KIND_FLOAT, UINT64_C(0x3ff0000000000000), UINT64_C(0x4000000000000000), UINT64_C(0x4008000000000000), 0},
    {MDK_BC_SUB, MDK_BC_KIND_FLOAT, UINT64_C(0x3ff0000000000000), UINT64_C(0x4000000000000000), UINT64_C(0xbff0000000000000), 0},
    {MDK_BC_REM, MDK_BC_KIND_FLOAT, UINT64_C(0x4014000000000000), UINT64_C(0x4000000000000000), UINT64_C(0x3ff0000000000000), 0},
    {MDK_BC_DIV, MDK_BC_KIND_FLOAT, UINT64_C(0x3ff0000000000000), 0, UINT64_C(0x7ff0000000000000), 0},
    {MDK_BC_MUL, MDK_BC_KIND_FLOAT, UINT64_C(0x8000000000000000), UINT64_C(0x4000000000000000), UINT64_C(0x8000000000000000), 0},
  };
  for (size_t i = 0; i < sizeof(tests) / sizeof(tests[0]); ++i)
    if (!binary(tests[i].op, tests[i].kind, tests[i].a, tests[i].b, tests[i].expected, tests[i].cmp) ||
        !numeric_run(tests[i].kind, tests[i].a, tests[i].b, tests[i].op, tests[i].expected, tests[i].cmp)) goto fail;
  if (!numeric_run(MDK_BC_KIND_U64, UINT64_MAX, UINT64_MAX, MDK_BC_TEST_LITERAL, 1, 1) ||
      !numeric_run(MDK_BC_KIND_U64, UINT64_MAX, UINT64_MAX - 1, MDK_BC_TEST_LITERAL, 0, 1) ||
      !numeric_run(MDK_BC_KIND_I64, UINT64_C(0x8000000000000000), UINT64_C(0x8000000000000000), MDK_BC_TEST_LITERAL, 1, 1) ||
      !numeric_run(MDK_BC_KIND_I64, UINT64_C(0x8000000000000000), UINT64_C(0x7fffffffffffffff), MDK_BC_TEST_LITERAL, 0, 1) ||
      !numeric_run(MDK_BC_KIND_FLOAT, 0, UINT64_C(0x8000000000000000), MDK_BC_TEST_LITERAL, 1, 1) ||
      !numeric_run(MDK_BC_KIND_FLOAT, UINT64_C(0x7ff8000000001234), UINT64_C(0x7ff8000000001234), MDK_BC_TEST_LITERAL, 0, 1) ||
      !numeric_run(MDK_BC_KIND_FLOAT, 0, UINT64_C(0x3ff0000000000000), MDK_BC_TEST_LITERAL, 0, 1)) goto fail;
  if (!numeric_run(MDK_BC_KIND_I32, UINT32_C(0x80000000), 0, MDK_BC_NEGATE, UINT32_C(0x80000000), 0) ||
      !numeric_run(MDK_BC_KIND_I64, UINT64_C(0x8000000000000000), 0, MDK_BC_NEGATE, UINT64_C(0x8000000000000000), 0) ||
      !numeric_run(MDK_BC_KIND_U8, 1, 0, MDK_BC_NEGATE, 255, 0) ||
      !numeric_run(MDK_BC_KIND_U16, 1, 0, MDK_BC_NEGATE, 65535, 0) ||
      !numeric_run(MDK_BC_KIND_U32, 1, 0, MDK_BC_NEGATE, UINT32_MAX, 0)) goto fail;
  mdk_vm_word out = 0; uint64_t bits;
  if (!mdk_vm_number_negate(MDK_BC_KIND_FLOAT, mdk_vm_number(MDK_BC_KIND_FLOAT, 0), &out) ||
      !mdk_vm_number_bits(MDK_BC_KIND_FLOAT, out, &bits) || bits != UINT64_C(0x8000000000000000)) goto fail;
  if (!mdk_vm_number_negate(MDK_BC_KIND_I32, mdk_vm_number(MDK_BC_KIND_I32, UINT32_C(0x80000000)), &out) ||
      !mdk_vm_number_bits(MDK_BC_KIND_I32, out, &bits) || bits != UINT32_C(0x80000000)) goto fail;
  const struct { uint64_t input, expected; } float_int[] = {
    {UINT64_C(0x7ff8000000000000), 0}, {UINT64_C(0x7ff0000000000000), UINT64_C(0x3fffffffffffffff)},
    {UINT64_C(0xfff0000000000000), UINT64_C(0xc000000000000000)},
    {UINT64_C(0x43d0000000000000), UINT64_C(0x3fffffffffffffff)},
    {UINT64_C(0xc3d0000000000000), UINT64_C(0xc000000000000000)},
    {UINT64_C(0x43cfffffffffffff), UINT64_C(0x3ffffffffffffe00)},
    {UINT64_C(0xc3cfffffffffffff), UINT64_C(0xc000000000000200)},
    {UINT64_C(0xc00e000000000000), UINT64_MAX - 2},
  };
  for (size_t i = 0; i < sizeof(float_int) / sizeof(float_int[0]); ++i)
    if (!conversion(MDK_BC_FLOAT_TO_INT, MDK_BC_KIND_FLOAT, float_int[i].input, MDK_BC_KIND_INT, float_int[i].expected)) goto fail;
  if (!conversion(MDK_BC_INT_TO_FLOAT, MDK_BC_KIND_INT, UINT64_MAX, MDK_BC_KIND_FLOAT, double_bits(-1.0)) ||
      !mdk_vm_number_conversion(MDK_BC_PI, 0, &out) || !mdk_vm_number_bits(MDK_BC_KIND_FLOAT, out, &bits) || bits != UINT64_C(0x400921fb54442d18) ||
      !mdk_vm_number_conversion(MDK_BC_E, 0, &out) || !mdk_vm_number_bits(MDK_BC_KIND_FLOAT, out, &bits) || bits != UINT64_C(0x4005bf0a8b145769)) goto fail;
  mdk_vm_word u64 = mdk_vm_number(MDK_BC_KIND_U64, 9);
  if (mdk_vm_number_bits(MDK_BC_KIND_FLOAT, u64, &bits) ||
      mdk_vm_number_bits(MDK_BC_KIND_U64, 3, &bits) ||
      mdk_vm_number_bits(MDK_BC_KIND_U8, mdk_vm_number(MDK_BC_KIND_INT, UINT64_MAX), &bits) ||
      mdk_vm_number_binary(MDK_BC_ADD, MDK_BC_KIND_I64, u64, u64, &out) ||
      mdk_vm_number_conversion(MDK_BC_FLOAT_TO_INT, u64, &out)) goto fail;
  return 0;
fail:
  fprintf(stderr, "VM number primitive regression failed\n");
  return 1;
}
