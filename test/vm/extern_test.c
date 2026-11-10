#include "vm/vm.h"
#include "vm/value.h"
#include "vm/number.h"
#include "vm/externs.h"
#include "vm/opcodes.h"
#include "medaka_abi.h"
#include <gc.h>
#include <stdio.h>
#include <string.h>

typedef struct { unsigned char b[512]; size_t n, code; } object;
static void byte(object *o, unsigned x) { o->b[o->n++] = (unsigned char)x; }
static void word(object *o, unsigned x) { for (unsigned i = 0; i < 4; ++i) byte(o, x >> (8 * i)); }
static void text(object *o, const char *s) { size_t n = strlen(s); word(o, (unsigned)n); memcpy(o->b + o->n, s, n); o->n += n; }
static void number(object *o, unsigned kind, uint64_t bits) {
  byte(o, 0); byte(o, kind); word(o, (uint32_t)bits); word(o, (uint32_t)(bits >> 32));
}
static object fixture(const char *key, unsigned kind, uint64_t value) {
  object o = {{'M','D','K','B'}, 4, 0};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION); text(&o, "sample");
  word(&o, 1); number(&o, kind, value);
  word(&o, 1); byte(&o, 2); text(&o, key);
  word(&o, 1); text(&o, "main"); word(&o, 0); word(&o, 0); word(&o, 0); word(&o, 19);
  o.code = o.n;
  byte(&o, MDK_BC_CONST); word(&o, 0);
  byte(&o, MDK_BC_EXTERN_CALL); word(&o, 0); word(&o, 1); word(&o, 0);
  byte(&o, MDK_BC_RETURN); word(&o, 1); byte(&o, 0); byte(&o, 0); return o;
}
static int refuse(object o, const char *reason) {
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(o.b, o.n, &fault);
  if (p) { mdk_vm_program_destroy(p); return 0; }
  if (fault.reason && !strcmp(fault.reason, reason)) return 1;
  fprintf(stderr, "expected extern refusal %s, got %s\n", reason, fault.reason ? fault.reason : "none"); return 0;
}
static int string_result(object o, const char *expected) {
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(o.b, o.n, &fault);
  if (!p) return 0;
  mdk_vm_result result = {0};
  int ok = mdk_vm_run(p, 0, (mdk_vm_limits){100, 20, 100}, &result, &fault);
  mdk_vm_program_destroy(p); GC_gcollect();
  if (ok) {
    mdk_vm_word *cell = mdk_vm_cell(result.value, 3);
    ok = mdk_vm_string(result.value) && cell[1] == (mdk_vm_word)strlen(expected) &&
      !memcmp((unsigned char *)cell + MDK_STRING_BYTES_OFFSET, expected, strlen(expected));
  }
  mdk_vm_result_destroy(&result); return ok;
}
static int boundary_tests(void) {
  extern long long mdk_array_make(long long, long long);
  const mdk_vm_extern *blit = mdk_vm_extern_find((const unsigned char *)"arrayBlit", 9);
  const mdk_vm_extern *from_list = mdk_vm_extern_find((const unsigned char *)"arrayFromList", 13);
  if (!blit || !from_list) return 0;
  mdk_vm_word source = mdk_array_make(5, 85), destination = mdk_array_make(5, 1), result;
  const mdk_vm_word invalid[][3] = {{-1,1,3}, {1,-1,3}, {1,1,-1}, {3,1,5}, {1,3,5}, {INT64_MAX,1,3}};
  for (size_t i = 0; i < sizeof(invalid) / sizeof(invalid[0]); ++i) {
    mdk_vm_word args[] = {source, invalid[i][0], destination, invalid[i][1], invalid[i][2]};
    if (blit->invoke(args, &result)) return 0;
  }
  mdk_vm_word *untouched = mdk_vm_cell(destination, 3);
  if (!untouched || untouched[1] != 1 || untouched[2] != 1) return 0;
  mdk_vm_word args[] = {source, 1, destination, 1, 5};
  if (!blit->invoke(args, &result) || result != 1) return 0;
  mdk_vm_word *copy = mdk_vm_cell(destination, 3);
  if (!copy || copy[1] != 85 || copy[2] != 85) return 0;
  args[1] = 5; args[3] = 5; args[4] = 1;
  if (!blit->invoke(args, &result)) return 0;
  mdk_vm_word fields[] = {85, MDK_TAG_NIL * 2 + 1};
  mdk_vm_word first = mdk_vm_make_cell(MDK_TAG_CONS, 2, fields);
  if (!from_list->invoke(&first, &result)) return 0;
  mdk_vm_word *cell = mdk_vm_cell(first, 3);
  cell[2] = first;
  if (from_list->invoke(&first, &result)) return 0;
  mdk_vm_word second = mdk_vm_make_cell(MDK_TAG_CONS, 2, fields);
  cell[2] = second;
  mdk_vm_cell(second, 3)[2] = first;
  if (from_list->invoke(&first, &result)) return 0;
  return 1;
}

static const mdk_vm_extern *lookup(const char *name) {
  return mdk_vm_extern_find((const unsigned char *)name, strlen(name));
}
static int equals_string(mdk_vm_word value, const char *bytes, size_t length) {
  if (!mdk_vm_string(value)) return 0;
  mdk_vm_word *cell = mdk_vm_cell(value, 3);
  return cell[1] == (mdk_vm_word)length &&
    !memcmp((unsigned char *)cell + MDK_STRING_BYTES_OFFSET, bytes, length);
}
static int float_string_boundary(void) {
  const mdk_vm_extern *parse = lookup("stringToFloat");
  if (!parse) return 0;
  mdk_vm_word *cell = GC_malloc_atomic(32);
  if (!cell) return 0;
  /* Fill the entire collector allocation, including size-class padding. */
  memset(cell, '9', GC_size(cell));
  cell[0] = MDK_STR_TAG; cell[1] = 1; cell[2] = 1;
  unsigned char *bytes = (unsigned char *)cell + MDK_STRING_BYTES_OFFSET;
  bytes[0] = '1';
  mdk_vm_word input = (mdk_vm_word)(uintptr_t)cell, out;
  if (parse->invoke(&input, &out)) return 0;
  bytes[1] = 0;
  if (!parse->invoke(&input, &out)) return 0;
  mdk_vm_word *some = mdk_vm_cell(out, 2);
  uint64_t bits;
  return some && some[0] == MDK_TAG_SOME &&
    mdk_vm_number_bits(MDK_BC_KIND_FLOAT, some[1], &bits) &&
    bits == UINT64_C(0x3ff0000000000000);
}
static int slice_boundaries(mdk_vm_word input) {
  const mdk_vm_extern *slice = lookup("stringSliceBytes");
  if (!slice || slice->arity != 3) return 0;
  mdk_vm_word out;
  mdk_vm_word all[] = {1, 15, input}; /* byte offsets 0..7 */
  if (!slice->invoke(all, &out) || !equals_string(out, "A\xc3\xa9\xf0\x9f\x90\x9f", 7)) return 0;
  mdk_vm_word suffix[] = {3, 15, input}; /* byte offsets 1..7 */
  if (!slice->invoke(suffix, &out) || !equals_string(out, "\xc3\xa9\xf0\x9f\x90\x9f", 6)) return 0;
  mdk_vm_word fish[] = {7, 15, input}; /* byte offsets 3..7 */
  if (!slice->invoke(fish, &out) || !equals_string(out, "\xf0\x9f\x90\x9f", 4)) return 0;
  mdk_vm_word empty[] = {15, 15, input};
  if (!slice->invoke(empty, &out) || !equals_string(out, "", 0)) return 0;
  const mdk_vm_word invalid[][2] = {
    {3, 1},       /* reversed */
    {-1, 1},      /* negative start */
    {1, -1},      /* negative end */
    {1, 17},      /* end beyond byte length */
    {17, 17},     /* start beyond byte length */
    {5, 7},       /* start inside U+00E9 */
    {1, 9},       /* end inside U+1F41F */
    {INT64_MAX, INT64_MAX}, /* huge valid tagged Ints */
    {0, 1},       /* start is not a tagged Int */
    {1, 0},       /* end is not a tagged Int */
  };
  for (size_t i = 0; i < sizeof(invalid) / sizeof(invalid[0]); ++i) {
    mdk_vm_word args[] = {invalid[i][0], invalid[i][1], input};
    if (slice->invoke(args, &out)) return 0;
  }
  return 1;
}
static int text_boundaries(void) {
  extern long long mdk_array_make(long long, long long);
  extern long long mdk_str_lit(const char *, long long);
  const mdk_vm_extern *to_chars = lookup("stringToChars");
  const mdk_vm_extern *from_chars = lookup("stringFromChars");
  const mdk_vm_extern *to_bytes = lookup("stringToUtf8Bytes");
  const mdk_vm_extern *from_bytes = lookup("stringFromUtf8Bytes");
  const mdk_vm_extern *char_to_str = lookup("charToStr");
  const mdk_vm_extern *char_from_code = lookup("charFromCode");
  const mdk_vm_extern *alpha = lookup("charIsAlpha");
  const mdk_vm_extern *upper = lookup("charToUpper");
  if (!to_chars || !from_chars || !to_bytes || !from_bytes || !char_to_str ||
      !char_from_code || !alpha || !upper) return 0;

  const char utf8[] = "A\xc3\xa9\xf0\x9f\x90\x9f";
  const mdk_vm_word chars[] = {131, 467, 256063}; /* A, U+00E9, U+1F41F */
  mdk_vm_word input = mdk_str_lit(utf8, 7), result, out;
  if (!slice_boundaries(input)) return 0;
  size_t length;
  if (!to_chars->invoke(&input, &result) || !mdk_vm_array(result, &length) || length != 3) return 0;
  mdk_vm_word *array = mdk_vm_cell(result, 4);
  for (size_t i = 0; i < 3; ++i) if (array[i + 1] != chars[i]) return 0;
  if (!from_chars->invoke(&result, &out) || !equals_string(out, utf8, 7)) return 0;
  if (!to_bytes->invoke(&input, &result) || !mdk_vm_array(result, &length) || length != 7) return 0;
  array = mdk_vm_cell(result, 8);
  for (size_t i = 0; i < 7; ++i)
    if (array[i + 1] != (mdk_vm_word)(2 * (unsigned char)utf8[i] + 1)) return 0;
  if (!from_bytes->invoke(&result, &out) || !equals_string(out, utf8, 7)) return 0;

  /* Byte conversion takes the low eight bits of each Int, even above 255. */
  mdk_vm_word byte_array = mdk_array_make(3, 643); /* [321] -> 'A' */
  if (!from_bytes->invoke(&byte_array, &out) || !equals_string(out, "A", 1)) return 0;
  array = mdk_vm_cell(byte_array, 2);
  array[1] = 2; /* A non-immediate array element is not an Int. */
  if (from_bytes->invoke(&byte_array, &out)) return 0;
  array[0] = -1;
  if (from_bytes->invoke(&byte_array, &out)) return 0;

  mdk_vm_word char_array = mdk_array_make(3, chars[1]);
  if (!from_chars->invoke(&char_array, &out) || !equals_string(out, "\xc3\xa9", 2)) return 0;
  array = mdk_vm_cell(char_array, 2);
  const mdk_vm_word invalid[] = {-1, 0, (0xd800 * 2 + 1), (0x110000 * 2 + 1)};
  for (size_t i = 0; i < sizeof(invalid) / sizeof(invalid[0]); ++i) {
    array[1] = invalid[i];
    if (from_chars->invoke(&char_array, &out) || char_to_str->invoke(&invalid[i], &out) ||
        alpha->invoke(&invalid[i], &out)) return 0;
  }
  array[0] = -1;
  if (from_chars->invoke(&char_array, &out)) return 0;

  mdk_vm_word letter = 195; /* 'a' */
  if (!alpha->invoke(&letter, &out) || out != 3 || !upper->invoke(&letter, &out) || out != 131) return 0;
  mdk_vm_word fish = chars[2];
  if (!char_to_str->invoke(&fish, &out) || !equals_string(out, "\xf0\x9f\x90\x9f", 4)) return 0;
  mdk_vm_word code = 0x1f41f * 2 + 1;
  if (!char_from_code->invoke(&code, &out)) return 0;
  mdk_vm_word *some = mdk_vm_cell(out, 2);
  if (!some || some[0] != MDK_TAG_SOME || some[1] != fish) return 0;
  code = 0xd800 * 2 + 1;
  if (!char_from_code->invoke(&code, &out) || out != (MDK_TAG_NONE * 2 + 1)) return 0;
  code = 2;
  if (char_from_code->invoke(&code, &out)) return 0;
  return 1;
}
int vm_extern_tests(void) {
  if (!boundary_tests() || !text_boundaries() || !float_string_boundary()) goto fail;
  object valid = fixture("intToString", MDK_BC_KIND_INT, (uint64_t)-42);
  if (!string_result(valid, "-42") || !string_result(fixture("floatToString", MDK_BC_KIND_FLOAT, UINT64_C(0x4045000000000000)), "42.0")) goto fail;
  if (!refuse(fixture("unknown", MDK_BC_KIND_INT, 42), "unsupported runtime extern") ||
      !refuse(fixture("putStr", MDK_BC_KIND_INT, 42), "unsupported runtime extern")) goto fail;
  object bad = valid; bad.b[bad.code + 6] = 1;
  if (!refuse(bad, "reference is not a runtime extern")) goto fail;
  bad = valid; bad.b[bad.code + 10] = 0;
  if (!refuse(bad, "runtime extern arity mismatch")) goto fail;
  bad = valid; bad.b[bad.code + 14] = 1;
  if (!refuse(bad, "source site out of bounds")) goto fail;
  bad = fixture("floatToString", MDK_BC_KIND_INT, 42);
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(bad.b, bad.n, &fault);
  if (!p) goto fail;
  mdk_vm_result result = {0};
  int ok = mdk_vm_run(p, 0, (mdk_vm_limits){100, 20, 100}, &result, &fault);
  mdk_vm_program_destroy(p); mdk_vm_result_destroy(&result);
  if (ok || !fault.reason || strcmp(fault.reason, "invalid runtime extern value")) goto fail;
  return 0;
fail:
  fprintf(stderr, "VM runtime extern regression failed\n"); return 1;
}
