#include "integer.h"
#include "opcodes.h"
#include <stdint.h>
#include <string.h>

static mdk_vm_word bits_word(uint64_t bits) {
  mdk_vm_word result;
  memcpy(&result, &bits, sizeof(result));
  return result;
}

static mdk_vm_word tagged(uint64_t bits) {
  return bits_word(bits << 1 | 1);
}

int mdk_vm_integer_cached(unsigned opcode, const mdk_vm_word *input, mdk_vm_word *result,
                          mdk_vm_u64_cache *recent) {
  uint64_t a, b = 0, bits;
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
    if (opcode == MDK_BC_I64_TO_BITS) {
      if (!mdk_vm_number_bits(MDK_BC_KIND_I64, input[0], &a)) return 0;
    } else if (!mdk_vm_u64_bits(recent, input[0], &a)) return 0;
    if (opcode >= MDK_BC_U64_AND && opcode <= MDK_BC_U64_MUL_HIGH) {
      if (opcode == MDK_BC_U64_SHL || opcode == MDK_BC_U64_SHR) {
        if (!(input[1] & 1)) return 0;
        long long shift = (input[1] - 1) / 2;
        b = shift < 0 || shift >= 64 ? 64 : (uint64_t)shift;
      } else if (!mdk_vm_u64_bits(recent, input[1], &b)) return 0;
    }
    switch (opcode) {
      case MDK_BC_U64_TO_INT: *result = tagged(a); return 1;
      case MDK_BC_U64_AND: bits = a & b; break;
      case MDK_BC_U64_OR: bits = a | b; break;
      case MDK_BC_U64_XOR: bits = a ^ b; break;
      case MDK_BC_U64_SHL: bits = b == 64 ? 0 : a << b; break;
      case MDK_BC_U64_SHR: bits = b == 64 ? 0 : a >> b; break;
      case MDK_BC_U64_MUL_HIGH: bits = (uint64_t)(((unsigned __int128)a * b) >> 64); break;
      case MDK_BC_I64_FROM_BITS:
        *result = mdk_vm_number(MDK_BC_KIND_I64, a);
        return *result != 0;
      case MDK_BC_I64_TO_BITS: bits = a; break;
      default: return 0;
    }
  }
  *result = mdk_vm_box_u64(recent, bits);
  return *result != 0;
}

int mdk_vm_integer(unsigned opcode, const mdk_vm_word *input, mdk_vm_word *result) {
  return mdk_vm_integer_cached(opcode, input, result, NULL);
}
