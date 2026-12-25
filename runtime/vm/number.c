#include "number.h"
#include "value.h"
#include "opcodes.h"
#include "../medaka_abi.h"
#include <gc.h>
#include <math.h>
#include <string.h>

extern void *mdk_alloc_atomic(long long);
extern _Noreturn void mdk_div_zero_at(unsigned long long);
extern _Noreturn void mdk_mod_zero_at(unsigned long long);

static mdk_vm_word signed_bits(uint64_t bits) {
  mdk_vm_word value;
  memcpy(&value, &bits, sizeof(value));
  return value;
}

static uint64_t float_bits(double value) {
  uint64_t bits;
  memcpy(&bits, &value, sizeof(bits));
  return bits;
}

static double as_double(uint64_t bits) {
  double value;
  memcpy(&value, &bits, sizeof(value));
  return value;
}

static uint64_t mask(unsigned kind) {
  switch (kind) {
    case MDK_BC_KIND_U8: return UINT8_MAX;
    case MDK_BC_KIND_U16: return UINT16_MAX;
    case MDK_BC_KIND_U32: case MDK_BC_KIND_I32: return UINT32_MAX;
    default: return UINT64_MAX;
  }
}

int mdk_vm_number_fits(unsigned kind, uint64_t bits) {
  if (kind > MDK_BC_KIND_I64) return 0;
  if (kind == MDK_BC_KIND_INT)
    return bits <= UINT64_C(0x3fffffffffffffff) || bits >= UINT64_C(0xc000000000000000);
  return bits <= mask(kind);
}

mdk_vm_word mdk_vm_number(unsigned kind, uint64_t bits) {
  if (!mdk_vm_number_fits(kind, bits)) return 0;
  if (kind == MDK_BC_KIND_FLOAT || kind == MDK_BC_KIND_U64 || kind == MDK_BC_KIND_I64) {
    mdk_vm_word *cell = mdk_alloc_atomic(2 * sizeof(*cell));
    if (!cell) return 0;
    cell[0] = kind == MDK_BC_KIND_FLOAT ? MDK_FLOAT_TAG : kind == MDK_BC_KIND_U64 ? MDK_U64_TAG : MDK_I64_TAG;
    cell[MDK_BOX_PAYLOAD_SLOT] = signed_bits(bits);
    return (mdk_vm_word)(uintptr_t)cell;
  }
  if (kind == MDK_BC_KIND_I32 && (bits & UINT64_C(0x80000000)))
    bits |= UINT64_C(0xffffffff00000000);
  return signed_bits(bits << 1 | 1);
}

int mdk_vm_number_bits(unsigned kind, mdk_vm_word value, uint64_t *bits) {
  if (kind > MDK_BC_KIND_I64) return 0;
  if (kind == MDK_BC_KIND_FLOAT || kind == MDK_BC_KIND_U64 || kind == MDK_BC_KIND_I64) {
    mdk_vm_word *cell = mdk_vm_cell(value, 2);
    mdk_vm_word header = kind == MDK_BC_KIND_FLOAT ? MDK_FLOAT_TAG : kind == MDK_BC_KIND_U64 ? MDK_U64_TAG : MDK_I64_TAG;
    if (!cell || cell[0] != header) return 0;
    memcpy(bits, cell + MDK_BOX_PAYLOAD_SLOT, sizeof(*bits));
    return 1;
  }
  if (!(value & 1)) return 0;
  long long raw = (value - 1) / 2;
  if (kind == MDK_BC_KIND_I32) {
    if (raw < INT32_MIN || raw > INT32_MAX) return 0;
    *bits = (uint64_t)raw & UINT32_MAX;
  } else {
    if (kind != MDK_BC_KIND_INT && (raw < 0 || (uint64_t)raw > mask(kind))) return 0;
    *bits = (uint64_t)raw;
  }
  return 1;
}

mdk_vm_u64_cache *mdk_vm_u64_recent(void) {
  static _Thread_local mdk_vm_u64_cache *recent;
  if (!recent) recent = GC_malloc_uncollectable(sizeof(*recent));
  return recent;
}

static size_t u64_slot(mdk_vm_word word) {
  return ((uintptr_t)word >> 5) % MDK_VM_U64_CACHE_SLOTS;
}

mdk_vm_word mdk_vm_box_u64(mdk_vm_u64_cache *recent, uint64_t bits) {
  mdk_vm_word *slot = recent && bits <= 1 ? &recent->zero_one[bits] : NULL;
  mdk_vm_word box = slot ? *slot : 0;
  const mdk_vm_word *cell = (const mdk_vm_word *)(uintptr_t)box;
  if (!cell || cell[0] != MDK_U64_TAG || (uint64_t)cell[MDK_BOX_PAYLOAD_SLOT] != bits) {
    box = mdk_vm_number(MDK_BC_KIND_U64, bits);
    if (slot) *slot = box;
  }
  if (recent && box) recent->boxes[u64_slot(box)] = box;
  return box;
}

int mdk_vm_u64_bits(const mdk_vm_u64_cache *recent, mdk_vm_word value, uint64_t *bits) {
  if (recent && value && recent->boxes[u64_slot(value)] == value) {
    const mdk_vm_word *cell = (const mdk_vm_word *)(uintptr_t)value;
    if (cell[0] != MDK_U64_TAG) return 0;
    memcpy(bits, cell + MDK_BOX_PAYLOAD_SLOT, sizeof(*bits));
    return 1;
  }
  return mdk_vm_number_bits(MDK_BC_KIND_U64, value, bits);
}

static int compare(unsigned op, int less, int equal, int greater, mdk_vm_word *result) {
  int value;
  switch (op) {
    case MDK_BC_EQ: value = equal; break;
    case MDK_BC_NE: value = !equal; break;
    case MDK_BC_LT: value = less; break;
    case MDK_BC_LE: value = less || equal; break;
    case MDK_BC_GT: value = greater; break;
    case MDK_BC_GE: value = greater || equal; break;
    default: return 0;
  }
  *result = value ? 3 : 1;
  return 1;
}

static int floating(unsigned op, uint64_t a, uint64_t b, mdk_vm_word *result) {
  double left = as_double(a), right = as_double(b), value;
  if (compare(op, left < right, left == right, left > right, result)) return 1;
  switch (op) {
    case MDK_BC_ADD: value = left + right; break;
    case MDK_BC_SUB: value = left - right; break;
    case MDK_BC_MUL: value = left * right; break;
    case MDK_BC_DIV: value = left / right; break;
    case MDK_BC_REM: value = fmod(left, right); break;
    default: return 0;
  }
  *result = mdk_vm_number(MDK_BC_KIND_FLOAT, float_bits(value));
  return *result != 0;
}

int mdk_vm_number_binary_source(unsigned op, unsigned kind, mdk_vm_word left,
                          mdk_vm_word right, mdk_vm_word *result,
                          const struct mdk_source_location *source, mdk_vm_u64_cache *recent) {
  uint64_t a, b, bits;
  if (kind == MDK_BC_KIND_U64) {
    if (!mdk_vm_u64_bits(recent, left, &a) || !mdk_vm_u64_bits(recent, right, &b)) return 0;
  } else if (!mdk_vm_number_bits(kind, left, &a) || !mdk_vm_number_bits(kind, right, &b)) return 0;
  if (kind == MDK_BC_KIND_FLOAT) return floating(op, a, b, result);
  if (kind == MDK_BC_KIND_INT) return 0;
  int is_signed = kind == MDK_BC_KIND_I32 || kind == MDK_BC_KIND_I64;
  uint64_t sign = kind == MDK_BC_KIND_I32 ? UINT64_C(0x80000000) : UINT64_C(0x8000000000000000);
  uint64_t order_a = is_signed ? a ^ sign : a, order_b = is_signed ? b ^ sign : b;
  if (compare(op, order_a < order_b, a == b, order_a > order_b, result)) return 1;
  switch (op) {
    case MDK_BC_ADD: case MDK_BC_ADD_CHECKED: bits = a + b; break;
    case MDK_BC_SUB: case MDK_BC_SUB_CHECKED: bits = a - b; break;
    case MDK_BC_MUL: case MDK_BC_MUL_CHECKED: bits = a * b; break;
    case MDK_BC_DIV: case MDK_BC_DIV_CHECKED:
    case MDK_BC_REM: case MDK_BC_REM_CHECKED: {
      int remainder = op == MDK_BC_REM || op == MDK_BC_REM_CHECKED;
      if (!b) { if (remainder) mdk_mod_zero_source(source); else mdk_div_zero_source(source); }
      if (!is_signed) bits = remainder ? a % b : a / b;
      else {
        long long x = signed_bits(kind == MDK_BC_KIND_I32 && (a & sign) ? a | ~UINT64_C(0xffffffff) : a);
        long long y = signed_bits(kind == MDK_BC_KIND_I32 && (b & sign) ? b | ~UINT64_C(0xffffffff) : b);
        bits = y == -1 ? (remainder ? 0 : 0 - a) : (uint64_t)(remainder ? x % y : x / y);
      }
      break;
    }
    default: return 0;
  }
  *result = kind == MDK_BC_KIND_U64 ? mdk_vm_box_u64(recent, bits)
                                    : mdk_vm_number(kind, bits & mask(kind));
  return *result != 0;
}

int mdk_vm_number_binary(unsigned op, unsigned kind, mdk_vm_word left,
                         mdk_vm_word right, mdk_vm_word *result) {
  return mdk_vm_number_binary_source(op, kind, left, right, result, NULL, NULL);
}

int mdk_vm_number_negate(unsigned kind, mdk_vm_word value, mdk_vm_word *result) {
  uint64_t bits;
  if (!mdk_vm_number_bits(kind, value, &bits) || kind == MDK_BC_KIND_INT) return 0;
  bits = kind == MDK_BC_KIND_FLOAT ? bits ^ UINT64_C(0x8000000000000000) : (0 - bits) & mask(kind);
  *result = mdk_vm_number(kind, bits);
  return *result != 0;
}

int mdk_vm_number_conversion(unsigned op, mdk_vm_word value, mdk_vm_word *result) {
  uint64_t bits;
  switch (op) {
    case MDK_BC_INT_TO_FLOAT:
      if (!mdk_vm_number_bits(MDK_BC_KIND_INT, value, &bits)) return 0;
      *result = mdk_vm_number(MDK_BC_KIND_FLOAT, float_bits((double)signed_bits(bits)));
      break;
    case MDK_BC_FLOAT_TO_INT: {
      if (!mdk_vm_number_bits(MDK_BC_KIND_FLOAT, value, &bits)) return 0;
      double number = as_double(bits);
      long long integer = isnan(number) ? 0 : number >= 0x1p62 ? INT64_C(4611686018427387903) :
                          number <= -0x1p62 ? -INT64_C(4611686018427387904) : (long long)number;
      *result = mdk_vm_number(MDK_BC_KIND_INT, (uint64_t)integer);
      break;
    }
    case MDK_BC_PI: *result = mdk_vm_number(MDK_BC_KIND_FLOAT, UINT64_C(0x400921fb54442d18)); break;
    case MDK_BC_E: *result = mdk_vm_number(MDK_BC_KIND_FLOAT, UINT64_C(0x4005bf0a8b145769)); break;
    default: return 0;
  }
  return *result != 0;
}
