#include "medaka_abi.h"
#include "vm/externs.h"
#include "vm/number.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern long long mdk_str_lit(const char *, long long);

static const mdk_vm_extern *external(const char *name) {
  const mdk_vm_extern *call = mdk_vm_extern_find((const unsigned char *)name, strlen(name));
  return call && call->arity == 1 ? call : NULL;
}
static int invoke(const mdk_vm_extern *call, mdk_vm_word input, mdk_vm_word *out) {
  return call && call->invoke(&input, out, NULL);
}
static int string_is(mdk_vm_word word, const char *expected, size_t size) {
  mdk_vm_word *cell = mdk_vm_cell(word, 3);
  return cell && mdk_vm_string(word) && cell[1] == (mdk_vm_word)size &&
    !memcmp((const unsigned char *)cell + MDK_STRING_BYTES_OFFSET, expected, size);
}
static int refuses(const mdk_vm_extern *call, const mdk_vm_word *invalid, size_t count) {
  mdk_vm_word out;
  if (!call) return 0;
  for (size_t i = 0; i < count; ++i) if (invoke(call, invalid[i], &out)) return 0;
  return 1;
}
static int result_string(const mdk_vm_extern *call, mdk_vm_word input, const char *expected) {
  mdk_vm_word out;
  return invoke(call, input, &out) && string_is(out, expected, strlen(expected));
}
static int result_hash(const mdk_vm_extern *call, mdk_vm_word input, long long expected) {
  mdk_vm_word out;
  return invoke(call, input, &out) && out == 2 * expected + 1;
}
static int cases(void) {
  const mdk_vm_extern *ds = external("debugStringLit"), *dc = external("debugCharLit");
  const mdk_vm_extern *hi = external("hashInt"), *hc = external("hashChar");
  const mdk_vm_extern *hb = external("hashBool"), *hf = external("hashFloat");
  const mdk_vm_extern *hs = external("hashString"), *hex = external("hashStringHex");
  const mdk_vm_word bad_string[] = {0, 2, 3};
  const mdk_vm_word bad_char[] = {0, -1, 0xd800 * 2 + 1, 0x110000 * 2 + 1};
  const mdk_vm_word bad_bool[] = {0, 2, 5};
  const mdk_vm_word bad_float[] = {0, 1, 3};
  if (!refuses(ds, bad_string, 3) || !refuses(hs, bad_string, 3) ||
      !refuses(hex, bad_string, 3) || !refuses(dc, bad_char, 4) ||
      !refuses(hc, bad_char, 4) || !refuses(hi, bad_bool, 2) ||
      !refuses(hb, bad_bool, 3) || !refuses(hf, bad_float, 3)) return 0;
  const char raw[] = {'h', (char)0xc3, (char)0xa9, '\0', '\n', '\t', '\r', '"', '\\'};
  mdk_vm_word text = mdk_str_lit(raw, sizeof(raw));
  if (!result_string(ds, text, "\"hé\\0\\n\\t\\r\\\"\\\\\"") ||
      !result_string(dc, 0x1f41f * 2 + 1, "'🐟'") ||
      !result_string(dc, '\n' * 2 + 1, "'\\n'") ||
      !result_string(dc, 1, "'\\0'") ||
      !result_string(dc, '\'' * 2 + 1, "'\\\''")) return 0;
  if (!result_hash(hi, 1, 991808943) || !result_hash(hi, 3, 151149761) ||
      !result_hash(hi, -1, 459615264) ||
      !result_hash(hc, 0x1f41f * 2 + 1, 920759851) ||
      !result_hash(hb, 1, 0) || !result_hash(hb, 3, 1)) return 0;
  const uint64_t floats[] = {UINT64_C(0), UINT64_C(0x8000000000000000),
    UINT64_C(0x3ff8000000000000), UINT64_C(0x7ff8000000000001),
    UINT64_C(0xfff8000000001234)};
  const long long hashes[] = {991808943, 991808943, 328360074, 773176134, 773176134};
  for (size_t i = 0; i < sizeof(floats) / sizeof(floats[0]); ++i) {
    mdk_vm_word value = mdk_vm_number(MDK_BC_KIND_FLOAT, floats[i]);
    if (!value || !result_hash(hf, value, hashes[i])) return 0;
  }
  const char nul[] = {'a', '\0', 'b'};
  const char *strings[] = {"", nul, "hé🐟", "123456789"};
  const size_t lengths[] = {0, sizeof(nul), 7, 9};
  const long long expected[] = {565798388, 337471032, 152760748, 1003681814};
  const char *digests[] = {"b2fa45d8b5414b42", "0a808f9edf65cd83", "d525e747bc5d1cd3", "ad65c66dcbb49003"};
  for (size_t i = 0; i < sizeof(strings) / sizeof(strings[0]); ++i) {
    mdk_vm_word value = mdk_str_lit(strings[i], (long long)lengths[i]);
    if (!result_hash(hs, value, expected[i]) || !result_string(hex, value, digests[i])) return 0;
  }
  return 1;
}
int vm_debug_hash_tests(void) {
  if (cases()) return 0;
  fputs("VM debug/hash adapter regression failed\n", stderr);
  return 1;
}
