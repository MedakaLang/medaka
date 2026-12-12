#include "externs.h"
#include "value.h"
#include "number.h"
#include "opcodes.h"
#include "../medaka_abi.h"
#include "../medaka_runtime.h"
#include "../medaka_process.h"
#include <string.h>

static int mdk_vm_native_float(mdk_vm_word value, double *result) {
  uint64_t bits;
  if (!mdk_vm_number_bits(MDK_BC_KIND_FLOAT, value, &bits)) return 0;
  memcpy(result, &bits, sizeof(bits));
  return 1;
}

static int mdk_vm_native_char(mdk_vm_word value) {
  if (!(value & 1) || value < 1) return 0;
  uint64_t code = (uint64_t)value >> 1;
  return code <= 0x10ffff && !(code >= 0xd800 && code <= 0xdfff);
}

static int mdk_vm_native_array(mdk_vm_word value, int characters) {
  size_t length;
  if (!mdk_vm_array(value, &length)) return 0;
  const mdk_vm_word *array = (const mdk_vm_word *)(uintptr_t)value;
  for (size_t i = 0; i < length; ++i)
    if (characters ? !mdk_vm_native_char(array[i + 1]) : !(array[i + 1] & 1)) return 0;
  return 1;
}

static int mdk_vm_native_list(mdk_vm_word value, int strings) {
  return strings ? mdk_vm_string_list(value) : mdk_vm_list(value);
}

static int mdk_vm_native_word(mdk_vm_word value, const char *head) {
  if (!strcmp(head, "Unit")) return value == 1;
  if (!strcmp(head, "Int")) return (value & 1) != 0;
  if (!strcmp(head, "U64")) {
    uint64_t bits;
    return mdk_vm_number_bits(MDK_BC_KIND_U64, value, &bits);
  }
  if (!strcmp(head, "Char")) return mdk_vm_native_char(value);
  if (!strcmp(head, "Bool")) return value == 1 || value == 3;
  if (!strcmp(head, "String")) return mdk_vm_string(value);
  if (!strcmp(head, "Array")) { size_t length; return mdk_vm_array(value, &length); }
  if (!strcmp(head, "ByteBlock")) { size_t length; return mdk_vm_byteblock(value, &length); }
  if (!strcmp(head, "List")) return mdk_vm_native_list(value, 0);
  if (!strcmp(head, "Process") || !strcmp(head, "LaunchTicket")) return mdk_process_owner(value);
  /* Polymorphic array elements are opaque words, never native callbacks. */
  return !strcmp(head, "a");
}

/* A child's environment: a list of (String, String). */
static int mdk_vm_native_pairs(mdk_vm_word value) {
  if (!mdk_vm_list(value)) return 0;
  while (value != MDK_TAG_NIL * 2 + 1) {
    const mdk_vm_word *cell = (const mdk_vm_word *)(uintptr_t)value;
    if (!mdk_vm_tuple(cell[1], 2)) return 0;
    const mdk_vm_word *pair = (const mdk_vm_word *)(uintptr_t)cell[1];
    if (!mdk_vm_string(pair[1]) || !mdk_vm_string(pair[2])) return 0;
    value = cell[2];
  }
  return 1;
}

static int mdk_vm_native_slice(const mdk_vm_word *args) {
  const mdk_vm_word *string = (const mdk_vm_word *)(uintptr_t)args[2];
  const unsigned char *bytes = (const unsigned char *)(string + 3);
  long long lo = (args[0] - 1) / 2, hi = (args[1] - 1) / 2;
  uint64_t length = (uint64_t)string[1];
  if (lo < 0 || hi < lo || (uint64_t)hi > length) return 0;
  return ((uint64_t)lo == length || (bytes[lo] & 0xc0) != 0x80) &&
      ((uint64_t)hi == length || (bytes[hi] & 0xc0) != 0x80);
}

static int mdk_vm_native_blit(const mdk_vm_word *args) {
  size_t source, destination;
  if (!mdk_vm_array(args[0], &source) || !mdk_vm_array(args[2], &destination)) return 0;
  long long from = (args[1] - 1) / 2, to = (args[3] - 1) / 2, count = (args[4] - 1) / 2;
  return from >= 0 && to >= 0 && count >= 0 &&
      (uint64_t)from <= source && (uint64_t)to <= destination &&
      (uint64_t)count <= source - (size_t)from && (uint64_t)count <= destination - (size_t)to;
}

static int mdk_vm_native_byteblock_span(mdk_vm_word block, mdk_vm_word offset,
                                        mdk_vm_word count) {
  size_t length;
  long long start = (offset - 1) / 2, size = (count - 1) / 2;
  return mdk_vm_byteblock(block, &length) && start >= 0 && size >= 0 &&
      (uint64_t)start <= length && (uint64_t)size <= length - (size_t)start;
}

static int mdk_vm_native_tag(long long value, const char *head, mdk_vm_word *result) {
  if (value < -INT64_C(4611686018427387904) || value > INT64_C(4611686018427387903)) return 0;
  if (!strcmp(head, "Bool") && value != 0 && value != 1) return 0;
  *result = (mdk_vm_word)((uint64_t)value * 2 + 1);
  return 1;
}

static int mdk_vm_native_box(double value, mdk_vm_word *result) {
  uint64_t bits;
  memcpy(&bits, &value, sizeof(bits));
  *result = mdk_vm_number(MDK_BC_KIND_FLOAT, bits);
  return *result != 0;
}

#include "externs_table.h"

const mdk_vm_extern *mdk_vm_extern_find(const unsigned char *name, size_t length) {
  size_t lo = 0, hi = sizeof(externs) / sizeof(externs[0]);
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2, n = strlen(externs[mid].name);
    int order = memcmp(name, externs[mid].name, length < n ? length : n);
    if (!order) order = (length > n) - (length < n);
    if (!order) return externs + mid;
    if (order > 0) lo = mid + 1;
    else hi = mid;
  }
  return NULL;
}
