#include "integer.h"
#include "value.h"
#include "opcodes.h"
#include "../medaka_abi.h"
#include <stdint.h>
#include <string.h>

extern void *mdk_alloc_atomic(long long);

static mdk_vm_word bits_word(uint64_t bits) {
  mdk_vm_word result;
  memcpy(&result, &bits, sizeof(result));
  return result;
}

static mdk_vm_word tagged(uint64_t bits) {
  return bits_word(bits << 1 | 1);
}

static int payload(mdk_vm_word word, mdk_vm_word header, uint64_t *bits) {
  mdk_vm_word *cell = mdk_vm_cell(word, 2);
  if (!cell || cell[0] != header) return 0;
  memcpy(bits, cell + 1, sizeof(*bits));
  return 1;
}

int mdk_vm_integer(unsigned opcode, const mdk_vm_word *input, mdk_vm_word *result) {
  uint64_t a, b = 0, bits;
  mdk_vm_word header = MDK_U64_TAG;
  if (opcode >= MDK_BC_U8_TRUNCATE && opcode <= MDK_BC_I32_TO_INT) {
    if (!(input[0] & 1)) return 0;
    long long value = (input[0] - 1) / 2;
    switch (opcode) {
      case MDK_BC_U8_TRUNCATE: *result = tagged((uint64_t)value & UINT8_MAX); return 1;
      case MDK_BC_U16_TRUNCATE: *result = tagged((uint64_t)value & UINT16_MAX); return 1;
      case MDK_BC_U32_TRUNCATE: *result = tagged((uint64_t)value & UINT32_MAX); return 1;
      case MDK_BC_I32_TRUNCATE:
        bits = (uint64_t)value & UINT32_MAX;
        if (bits & UINT64_C(0x80000000)) bits |= UINT64_C(0xffffffff00000000);
        *result = tagged(bits); return 1;
      case MDK_BC_U8_TO_INT: if (value < 0 || value > UINT8_MAX) return 0; break;
      case MDK_BC_U16_TO_INT: if (value < 0 || value > UINT16_MAX) return 0; break;
      case MDK_BC_U32_TO_INT: if (value < 0 || (uint64_t)value > UINT32_MAX) return 0; break;
      case MDK_BC_I32_TO_INT: if (value < INT32_MIN || value > INT32_MAX) return 0; break;
      default: return 0;
    }
    *result = input[0];
    return 1;
  }
  if (opcode == MDK_BC_U64_TRUNCATE) {
    if (!(input[0] & 1)) return 0;
    bits = (uint64_t)((input[0] - 1) / 2);
  } else {
    if (!payload(input[0], opcode == MDK_BC_I64_TO_BITS ? MDK_I64_TAG : MDK_U64_TAG, &a))
      return 0;
    if (opcode >= MDK_BC_U64_AND && opcode <= MDK_BC_U64_MUL_HIGH) {
      if (opcode == MDK_BC_U64_SHL || opcode == MDK_BC_U64_SHR) {
        if (!(input[1] & 1)) return 0;
        long long shift = (input[1] - 1) / 2;
        b = shift < 0 || shift >= 64 ? 64 : (uint64_t)shift;
      } else if (!payload(input[1], MDK_U64_TAG, &b)) return 0;
    }
    switch (opcode) {
      case MDK_BC_U64_TO_INT: *result = tagged(a); return 1;
      case MDK_BC_U64_AND: bits = a & b; break;
      case MDK_BC_U64_OR: bits = a | b; break;
      case MDK_BC_U64_XOR: bits = a ^ b; break;
      case MDK_BC_U64_SHL: bits = b == 64 ? 0 : a << b; break;
      case MDK_BC_U64_SHR: bits = b == 64 ? 0 : a >> b; break;
      case MDK_BC_U64_MUL_HIGH: bits = (uint64_t)(((unsigned __int128)a * b) >> 64); break;
      case MDK_BC_I64_FROM_BITS: header = MDK_I64_TAG; bits = a; break;
      case MDK_BC_I64_TO_BITS: bits = a; break;
      default: return 0;
    }
  }
  mdk_vm_word *cell = mdk_alloc_atomic(2 * sizeof(*cell));
  if (!cell) return 0;
  cell[0] = header;
  cell[MDK_BOX_PAYLOAD_SLOT] = bits_word(bits);
  *result = (mdk_vm_word)(uintptr_t)cell;
  return 1;
}
