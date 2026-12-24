#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#define _POSIX_C_SOURCE 200809L
#include "vm/vm.h"
#include "vm/value.h"
#include "vm/number.h"
#include "vm/externs.h"
#include "vm/opcodes.h"
#include "medaka_abi.h"
#include "medaka_runtime.h"
#include <gc.h>
#include <errno.h>
#include <sys/wait.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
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
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION); text(&o, "sample"); byte(&o, 0); word(&o, 0);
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
    if (blit->invoke(args, &result, NULL)) return 0;
  }
  mdk_vm_word *untouched = mdk_vm_cell(destination, 3);
  if (!untouched || untouched[1] != 1 || untouched[2] != 1) return 0;
  mdk_vm_word args[] = {source, 1, destination, 1, 5};
  if (!blit->invoke(args, &result, NULL) || result != 1) return 0;
  mdk_vm_word *copy = mdk_vm_cell(destination, 3);
  if (!copy || copy[1] != 85 || copy[2] != 85) return 0;
  args[1] = 5; args[3] = 5; args[4] = 1;
  if (!blit->invoke(args, &result, NULL)) return 0;
  mdk_vm_word fields[] = {85, MDK_TAG_NIL * 2 + 1};
  mdk_vm_word first = mdk_vm_make_cell(MDK_TAG_CONS, 2, fields);
  if (!from_list->invoke(&first, &result, NULL)) return 0;
  mdk_vm_word *cell = mdk_vm_cell(first, 3);
  cell[2] = first;
  if (from_list->invoke(&first, &result, NULL)) return 0;
  mdk_vm_word second = mdk_vm_make_cell(MDK_TAG_CONS, 2, fields);
  cell[2] = second;
  mdk_vm_cell(second, 3)[2] = first;
  if (from_list->invoke(&first, &result, NULL)) return 0;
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
  /* The requested storage has no terminator; allocator padding is not writable. */
  memset(cell, '9', 32);
  cell[0] = MDK_STR_TAG; cell[1] = 1; cell[2] = 1;
  unsigned char *bytes = (unsigned char *)cell + MDK_STRING_BYTES_OFFSET;
  bytes[0] = '1';
  mdk_vm_word input = (mdk_vm_word)(uintptr_t)cell, out;
  if (parse->invoke(&input, &out, NULL)) return 0;
  bytes[1] = 0;
  if (!parse->invoke(&input, &out, NULL)) return 0;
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
  if (!slice->invoke(all, &out, NULL) || !equals_string(out, "A\xc3\xa9\xf0\x9f\x90\x9f", 7)) return 0;
  mdk_vm_word suffix[] = {3, 15, input}; /* byte offsets 1..7 */
  if (!slice->invoke(suffix, &out, NULL) || !equals_string(out, "\xc3\xa9\xf0\x9f\x90\x9f", 6)) return 0;
  mdk_vm_word fish[] = {7, 15, input}; /* byte offsets 3..7 */
  if (!slice->invoke(fish, &out, NULL) || !equals_string(out, "\xf0\x9f\x90\x9f", 4)) return 0;
  mdk_vm_word empty[] = {15, 15, input};
  if (!slice->invoke(empty, &out, NULL) || !equals_string(out, "", 0)) return 0;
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
    if (slice->invoke(args, &out, NULL)) return 0;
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
  if (!to_chars->invoke(&input, &result, NULL) || !mdk_vm_array(result, &length) || length != 3) return 0;
  mdk_vm_word *array = mdk_vm_cell(result, 4);
  for (size_t i = 0; i < 3; ++i) if (array[i + 1] != chars[i]) return 0;
  if (!from_chars->invoke(&result, &out, NULL) || !equals_string(out, utf8, 7)) return 0;
  if (!to_bytes->invoke(&input, &result, NULL) || !mdk_vm_array(result, &length) || length != 7) return 0;
  array = mdk_vm_cell(result, 8);
  for (size_t i = 0; i < 7; ++i)
    if (array[i + 1] != (mdk_vm_word)(2 * (unsigned char)utf8[i] + 1)) return 0;
  if (!from_bytes->invoke(&result, &out, NULL) || !equals_string(out, utf8, 7)) return 0;

  /* Byte conversion takes the low eight bits of each Int, even above 255. */
  mdk_vm_word byte_array = mdk_array_make(3, 643); /* [321] -> 'A' */
  if (!from_bytes->invoke(&byte_array, &out, NULL) || !equals_string(out, "A", 1)) return 0;
  array = mdk_vm_cell(byte_array, 2);
  array[1] = 2; /* A non-immediate array element is not an Int. */
  if (from_bytes->invoke(&byte_array, &out, NULL)) return 0;
  array[0] = -1;
  if (from_bytes->invoke(&byte_array, &out, NULL)) return 0;

  mdk_vm_word char_array = mdk_array_make(3, chars[1]);
  if (!from_chars->invoke(&char_array, &out, NULL) || !equals_string(out, "\xc3\xa9", 2)) return 0;
  array = mdk_vm_cell(char_array, 2);
  const mdk_vm_word invalid[] = {-1, 0, (0xd800 * 2 + 1), (0x110000 * 2 + 1)};
  for (size_t i = 0; i < sizeof(invalid) / sizeof(invalid[0]); ++i) {
    array[1] = invalid[i];
    if (from_chars->invoke(&char_array, &out, NULL) || char_to_str->invoke(&invalid[i], &out, NULL) ||
        alpha->invoke(&invalid[i], &out, NULL)) return 0;
  }
  array[0] = -1;
  if (from_chars->invoke(&char_array, &out, NULL)) return 0;

  mdk_vm_word letter = 195; /* 'a' */
  if (!alpha->invoke(&letter, &out, NULL) || out != 3 || !upper->invoke(&letter, &out, NULL) || out != 131) return 0;
  mdk_vm_word fish = chars[2];
  if (!char_to_str->invoke(&fish, &out, NULL) || !equals_string(out, "\xf0\x9f\x90\x9f", 4)) return 0;
  mdk_vm_word code = 0x1f41f * 2 + 1;
  if (!char_from_code->invoke(&code, &out, NULL)) return 0;
  mdk_vm_word *some = mdk_vm_cell(out, 2);
  if (!some || some[0] != MDK_TAG_SOME || some[1] != fish) return 0;
  code = 0xd800 * 2 + 1;
  if (!char_from_code->invoke(&code, &out, NULL) || out != (MDK_TAG_NONE * 2 + 1)) return 0;
  code = 2;
  if (char_from_code->invoke(&code, &out, NULL)) return 0;
  return 1;
}

static mdk_vm_word io_grant(const char *path) {
  mdk_vm_word items[] = {mdk_runtime_string(path), MDK_TAG_NIL * 2 + 1};
  return mdk_vm_make_cell(MDK_TAG_CONS, 2, items);
}
static int io_result(const mdk_vm_extern *call, const mdk_vm_word *args, int allow, mdk_vm_word *value) {
  if (!call->invoke(args, value, NULL)) return 0;
  mdk_vm_word *cell = mdk_vm_cell(*value, 2);
  if (!cell) return 0;
  if (allow) return cell[0] == MDK_TAG_OK;
  return cell[0] == MDK_TAG_ERR && mdk_vm_string(cell[1]) &&
    strstr((const char *)(uintptr_t)(cell[1] + MDK_STRING_BYTES_OFFSET), "outside the granted authority") != NULL;
}
static int io_contents(const mdk_vm_extern *read_file, mdk_vm_word path, mdk_vm_word grant,
                       const char *contents) {
  mdk_vm_word args[] = {path, grant}, result;
  if (!io_result(read_file, args, 1, &result)) return 0;
  mdk_vm_word *cell = mdk_vm_cell(result, 2);
  return cell && equals_string(cell[1], contents, strlen(contents));
}
static int list_contains(mdk_vm_word list, const char *name) {
  size_t length = strlen(name);
  while (list != MDK_TAG_NIL * 2 + 1) {
    mdk_vm_word *cell = mdk_vm_cell(list, 3);
    if (!cell || cell[0] != MDK_TAG_CONS) return 0;
    if (equals_string(cell[1], name, length)) return 1;
    list = cell[2];
  }
  return 0;
}
static int file_boundaries(void) {
  const mdk_vm_extern *read_file = lookup("readFile"), *write_file = lookup("writeFile");
  const mdk_vm_extern *append = lookup("appendFile"), *rename_file = lookup("rename");
  const mdk_vm_extern *remove_file = lookup("removeFile"), *make_dir = lookup("makeDir");
  const mdk_vm_extern *remove_dir = lookup("removeDir"), *list_dir = lookup("listDir");
  if (!read_file || read_file->arity != 2 || !write_file || write_file->arity != 3 ||
      !append || append->arity != 3 || !rename_file || rename_file->arity != 4 ||
      !remove_file || remove_file->arity != 2 || !make_dir || make_dir->arity != 2 ||
      !remove_dir || remove_dir->arity != 2 || !list_dir || list_dir->arity != 2) return 0;
  char base[] = "/tmp/medaka-vm-file-XXXXXX";
  if (!mkdtemp(base)) return 0;
  char directory[160], first[180], second[180];
  snprintf(directory, sizeof(directory), "%s/child", base);
  snprintf(first, sizeof(first), "%s/first.txt", directory);
  snprintf(second, sizeof(second), "%s/second.txt", directory);
  int ok = 0;
  struct mdk_file_bound *checkpoint = mdk_file_bound_checkpoint(), bound;
  mdk_vm_word nil = MDK_TAG_NIL * 2 + 1;
  mdk_vm_word dir = mdk_runtime_string(directory), src = mdk_runtime_string(first);
  mdk_vm_word dst = mdk_runtime_string(second), content = mdk_runtime_string("first");
  mdk_vm_word more = mdk_runtime_string("+more"), changed = mdk_runtime_string("changed");
  mdk_vm_word allow_dir = io_grant(directory), allow_src = io_grant(first), allow_dst = io_grant(second);
  mdk_vm_word deny = io_grant(base), result;
  mdk_vm_word mkdir_args[] = {dir, allow_dir};
  if (!io_result(make_dir, mkdir_args, 1, &result)) goto done;
  mdk_vm_word write_args[] = {src, content, allow_src};
  if (!io_result(write_file, write_args, 1, &result) || !io_contents(read_file, src, allow_src, "first")) goto done;
  mdk_vm_word append_args[] = {src, more, allow_src};
  if (!io_result(append, append_args, 1, &result) || !io_contents(read_file, src, allow_src, "first+more")) goto done;
  mdk_vm_word list_args[] = {dir, allow_dir};
  if (!io_result(list_dir, list_args, 1, &result) || !list_contains(mdk_vm_cell(result, 2)[1], "first.txt")) goto done;

  /* Every hidden grant is checked before its native operation can touch the file. */
  mdk_vm_word bad_fields[] = {3, nil};
  mdk_vm_word non_string = mdk_vm_make_cell(MDK_TAG_CONS, 2, bad_fields);
  mdk_vm_word improper_fields[] = {mdk_runtime_string(first), 3};
  mdk_vm_word improper = mdk_vm_make_cell(MDK_TAG_CONS, 2, improper_fields);
  mdk_vm_word cycle = io_grant(first), *cycle_cell = mdk_vm_cell(cycle, 3);
  if (!cycle_cell) goto done;
  cycle_cell[2] = cycle;
  const mdk_vm_word bad_grants[] = {3, 0, non_string, improper, cycle};
  for (size_t i = 0; i < sizeof(bad_grants) / sizeof(bad_grants[0]); ++i) {
    mdk_vm_word bad_write[] = {src, changed, bad_grants[i]};
    mdk_vm_word bad_read[] = {src, bad_grants[i]};
    mdk_vm_word bad_dir[] = {dir, bad_grants[i]};
    mdk_vm_word bad_rename_src[] = {src, dst, bad_grants[i], allow_dst};
    mdk_vm_word bad_rename_dst[] = {src, dst, allow_src, bad_grants[i]};
    if (write_file->invoke(bad_write, &result, NULL) || append->invoke(bad_write, &result, NULL) ||
        read_file->invoke(bad_read, &result, NULL) || remove_file->invoke(bad_read, &result, NULL) ||
        list_dir->invoke(bad_dir, &result, NULL) || make_dir->invoke(bad_dir, &result, NULL) ||
        remove_dir->invoke(bad_dir, &result, NULL) || rename_file->invoke(bad_rename_src, &result, NULL) ||
        rename_file->invoke(bad_rename_dst, &result, NULL) ||
        !io_contents(read_file, src, allow_src, "first+more") || access(second, F_OK) == 0) goto done;
  }
  mdk_vm_word bad_path[] = {3, changed, allow_src};
  if (write_file->invoke(bad_path, &result, NULL) || append->invoke(bad_path, &result, NULL) ||
      !io_contents(read_file, src, allow_src, "first+more")) goto done;
  mdk_vm_word tuple_fields[] = {3, 5};
  mdk_vm_word tuple = mdk_vm_make_cell(MDK_TUPLE_TAG, 2, tuple_fields);
  bad_path[0] = tuple;
  mdk_vm_word bad_read_path[] = {tuple, allow_src};
  mdk_vm_word bad_rename_path[] = {tuple, dst, allow_src, allow_dst};
  if (write_file->invoke(bad_path, &result, NULL) || read_file->invoke(bad_read_path, &result, NULL) ||
      remove_file->invoke(bad_read_path, &result, NULL) || list_dir->invoke(bad_read_path, &result, NULL) ||
      make_dir->invoke(bad_read_path, &result, NULL) || remove_dir->invoke(bad_read_path, &result, NULL) ||
      rename_file->invoke(bad_rename_path, &result, NULL)) goto done;
  bad_rename_path[0] = src; bad_rename_path[1] = tuple;
  if (rename_file->invoke(bad_rename_path, &result, NULL) ||
      !io_contents(read_file, src, allow_src, "first+more") || access(second, F_OK) == 0) goto done;
  bad_path[0] = src; bad_path[1] = tuple;
  if (write_file->invoke(bad_path, &result, NULL) || append->invoke(bad_path, &result, NULL) ||
      !io_contents(read_file, src, allow_src, "first+more")) goto done;

  /* A native scope restricts only its own read/write direction. */
  mdk_vm_word read_args[] = {src, nil};
  mdk_vm_word same_args[] = {src, changed, nil};
  if (!mdk_file_bound_push(&bound, 0, deny)) goto done;
  if (!io_result(read_file, read_args, 0, &result) || !io_result(write_file, same_args, 1, &result)) goto done;
  mdk_file_bound_restore(checkpoint);
  if (!mdk_file_bound_push(&bound, 1, deny)) goto done;
  if (!io_result(write_file, same_args, 0, &result) || !io_contents(read_file, src, nil, "changed")) goto done;
  mdk_file_bound_restore(checkpoint);

  /* Both source and destination grants must independently authorize rename. */
  mdk_vm_word rename_args[] = {src, dst, deny, allow_dst};
  if (!io_result(rename_file, rename_args, 0, &result) || access(first, F_OK) != 0 || access(second, F_OK) == 0) goto done;
  rename_args[2] = allow_src; rename_args[3] = deny;
  if (!io_result(rename_file, rename_args, 0, &result) || access(first, F_OK) != 0 || access(second, F_OK) == 0) goto done;
  rename_args[3] = allow_dst;
  if (!io_result(rename_file, rename_args, 1, &result) || access(first, F_OK) == 0 ||
      !io_contents(read_file, dst, allow_dst, "changed")) goto done;
  mdk_vm_word remove_args[] = {dst, allow_dst};
  if (!io_result(remove_file, remove_args, 1, &result) || !io_result(remove_dir, mkdir_args, 1, &result)) goto done;
  ok = 1;
done:
  mdk_file_bound_restore(checkpoint);
  (void)unlink(first); (void)unlink(second); (void)rmdir(directory); (void)rmdir(base);
  return ok;
}


/* The adapters of the file, build-stamp, allocation and run-plumbing rows
 * against the native symbols they stand for. */
static int ok_payload(mdk_vm_word value, mdk_vm_word *payload) {
  mdk_vm_word *cell = mdk_vm_cell(value, 2);
  if (!cell || cell[0] != MDK_TAG_OK) return 0;
  *payload = cell[1];
  return 1;
}
static int denied_text(mdk_vm_word message) {
  return mdk_vm_string(message) &&
    strstr((const char *)(uintptr_t)(message + MDK_STRING_BYTES_OFFSET), "outside the granted authority") != NULL;
}
static int denied_plain(mdk_vm_word value) {
  mdk_vm_word *cell = mdk_vm_cell(value, 2);
  return cell && cell[0] == MDK_TAG_ERR && denied_text(cell[1]);
}
static int denied_stream(mdk_vm_word value) {
  mdk_vm_word *cell = mdk_vm_cell(value, 2), *pair;
  return cell && cell[0] == MDK_TAG_ERR && (pair = mdk_vm_cell(cell[1], 3)) &&
    pair[1] == 9 * 2 + 1 && denied_text(pair[2]);
}
static int same_text(mdk_vm_word a, mdk_vm_word b) {
  mdk_vm_word *x = mdk_vm_cell(a, 3), *y = mdk_vm_cell(b, 3);
  return mdk_vm_string(a) && mdk_vm_string(b) && x[1] == y[1] &&
    !memcmp((unsigned char *)x + MDK_STRING_BYTES_OFFSET, (unsigned char *)y + MDK_STRING_BYTES_OFFSET, (size_t)x[1]);
}
static int adapter_rows(void) {
  extern long long mdk_array_make(long long, long long);
  extern long long mdk_hash_file(long long, long long);
  extern long long mdk_canonicalize_path(long long, long long);
  extern long long mdk_build_fingerprint(long long);
  extern long long mdk_build_commit(long long);
  extern long long mdk_build_date(long long);
  const struct { const char *name; size_t arity; } rows[] = {
    {"fileOpenReadRaw", 2}, {"fileOpenWriteRaw", 2}, {"fileReadRaw", 4}, {"fileWriteRaw", 4}, {"fileWriteBlockRaw", 4},
    {"fileSeekReadRaw", 4}, {"fileSeekWriteRaw", 4}, {"fileCloseReadRaw", 3}, {"fileCloseWriteRaw", 3},
    {"writeFileMode", 4}, {"appendFileExceptStdout", 3}, {"fileMode", 2}, {"canonicalizePath", 2},
    {"fsync", 2}, {"hashFile", 2}, {"buildFingerprint", 1}, {"buildCommit", 1}, {"buildDate", 1},
    {"allocBytes", 1}, {"stashRunStdout", 1}, {"enableRunStdoutFlush", 1}, {"setAbortReport", 2},
  };
  for (size_t i = 0; i < sizeof(rows) / sizeof(rows[0]); ++i) {
    const mdk_vm_extern *call = lookup(rows[i].name);
    if (!call || call->arity != rows[i].arity) return 0;
  }
  const mdk_vm_extern *open_read = lookup("fileOpenReadRaw"), *open_write = lookup("fileOpenWriteRaw");
  const mdk_vm_extern *read_raw = lookup("fileReadRaw"), *write_raw = lookup("fileWriteRaw");
  const mdk_vm_extern *seek_read = lookup("fileSeekReadRaw"), *close_read = lookup("fileCloseReadRaw");
  const mdk_vm_extern *close_write = lookup("fileCloseWriteRaw");
  const mdk_vm_extern *write_mode = lookup("writeFileMode"), *append = lookup("appendFileExceptStdout");
  const mdk_vm_extern *file_mode = lookup("fileMode"), *canonical = lookup("canonicalizePath");
  const mdk_vm_extern *sync = lookup("fsync"), *hash = lookup("hashFile");
  char base[] = "/tmp/medaka-vm-rows-XXXXXX";
  if (!mkdtemp(base)) return 0;
  char file[180], other[180], stream[180];
  snprintf(file, sizeof(file), "%s/data.txt", base);
  snprintf(other, sizeof(other), "%s/other.txt", base);
  snprintf(stream, sizeof(stream), "%s/stream.bin", base);
  int ok = 0;
  mdk_vm_word path = mdk_runtime_string(file), spath = mdk_runtime_string(stream);
  mdk_vm_word allow = io_grant(file), deny = io_grant(other), sallow = io_grant(stream), result, payload;
  mdk_vm_word mode = 384 * 2 + 1, hello = mdk_runtime_string("hello"), bang = mdk_runtime_string("!");

  mdk_vm_word denied_write[] = {path, mode, hello, deny};
  if (!write_mode->invoke(denied_write, &result, NULL) || !denied_plain(result) || access(file, F_OK) == 0) goto done;
  mdk_vm_word write_args[] = {path, mode, hello, allow};
  if (!write_mode->invoke(write_args, &result, NULL) || !ok_payload(result, &payload) ||
      !io_contents(lookup("readFile"), path, allow, "hello")) goto done;
  mdk_vm_word mode_args[] = {path, allow}, mode_denied[] = {path, deny};
  if (!file_mode->invoke(mode_args, &result, NULL) || !ok_payload(result, &payload) || payload != mode ||
      !file_mode->invoke(mode_denied, &result, NULL) || !denied_plain(result)) goto done;
  mdk_vm_word append_args[] = {path, bang, allow}, append_denied[] = {path, bang, deny};
  if (!append->invoke(append_denied, &result, NULL) || !denied_plain(result) ||
      !append->invoke(append_args, &result, NULL) || !ok_payload(result, &payload) ||
      !io_contents(lookup("readFile"), path, allow, "hello!")) goto done;
  if (!sync->invoke(mode_denied, &result, NULL) || !denied_plain(result) ||
      !sync->invoke(mode_args, &result, NULL) || !ok_payload(result, &payload)) goto done;
  if (!hash->invoke(mode_denied, &result, NULL) || !denied_plain(result) ||
      !hash->invoke(mode_args, &result, NULL) || !ok_payload(result, &payload)) goto done;
  mdk_vm_word native_hash = mdk_hash_file(path, allow), native_payload;
  if (!ok_payload(native_hash, &native_payload) || !same_text(payload, native_payload)) goto done;
  mdk_vm_word native_canonical;
  if (!canonical->invoke(mode_args, &result, NULL) || !ok_payload(result, &payload) ||
      !ok_payload(mdk_canonicalize_path(path, allow), &native_canonical) || !same_text(payload, native_canonical)) goto done;

  /* A stream is opened, written, closed, reopened, repositioned and read back. */
  mdk_vm_word open_denied[] = {spath, deny}, open_args[] = {spath, sallow}, token;
  if (!open_write->invoke(open_denied, &result, NULL) || !denied_stream(result) || access(stream, F_OK) == 0 ||
      !open_write->invoke(open_args, &result, NULL) || !ok_payload(result, &token)) goto done;
  mdk_vm_word block = mdk_array_make(2 * 2 + 1, 104 * 2 + 1);
  mdk_vm_word write_stream[] = {spath, token, block, sallow}, close_args[] = {spath, token, sallow};
  if (!write_raw->invoke(write_stream, &result, NULL) || !ok_payload(result, &payload) ||
      !close_write->invoke(close_args, &result, NULL) || !ok_payload(result, &payload)) goto done;
  if (!open_read->invoke(open_args, &result, NULL) || !ok_payload(result, &token)) goto done;
  mdk_vm_word seek_args[] = {spath, token, 1 * 2 + 1, sallow}, read_args[] = {spath, token, 5, sallow};
  mdk_vm_word read_close[] = {spath, token, sallow};
  if (!seek_read->invoke(seek_args, &result, NULL) || !ok_payload(result, &payload) ||
      !read_raw->invoke(read_args, &result, NULL) || !ok_payload(result, &payload)) goto done;
  size_t length;
  if (!mdk_vm_array(payload, &length) || length != 1 || mdk_vm_cell(payload, 2)[1] != 104 * 2 + 1) goto done;
  if (!close_read->invoke(read_close, &result, NULL) || !ok_payload(result, &payload)) goto done;

  /* Provenance stamps and the run's plumbing take a Unit or Strings only. */
  mdk_vm_word unit = 1, stamp;
  if (!lookup("buildFingerprint")->invoke(&unit, &stamp, NULL) || !same_text(stamp, mdk_build_fingerprint(1)) ||
      !lookup("buildCommit")->invoke(&unit, &stamp, NULL) || !same_text(stamp, mdk_build_commit(1)) ||
      !lookup("buildDate")->invoke(&unit, &stamp, NULL) || !same_text(stamp, mdk_build_date(1))) goto done;
  mdk_vm_word bits_word;
  uint64_t bits;
  double bytes;
  if (!lookup("allocBytes")->invoke(&unit, &bits_word, NULL) || !mdk_vm_number_bits(MDK_BC_KIND_FLOAT, bits_word, &bits)) goto done;
  memcpy(&bytes, &bits, sizeof(bytes));
  if (!(bytes > 0)) goto done;
  mdk_vm_word empty = mdk_runtime_string(""),
    abort_args[] = {mdk_runtime_string("guest note"), mdk_runtime_string("{\"x\":1}")};
  if (!lookup("stashRunStdout")->invoke(&empty, &result, NULL) || result != 1 ||
      !lookup("enableRunStdoutFlush")->invoke(&unit, &result, NULL) || result != 1 ||
      !lookup("setAbortReport")->invoke(abort_args, &result, NULL) || result != 1) goto done;
  mdk_vm_word wrong[] = {3, empty}, wrong_stash = 3;
  if (lookup("setAbortReport")->invoke(wrong, &result, NULL) || lookup("stashRunStdout")->invoke(&wrong_stash, &result, NULL) ||
      lookup("fileMode")->invoke((mdk_vm_word[]){3, allow}, &result, NULL)) goto done;
  ok = 1;
done:
  (void)unlink(file); (void)unlink(stream); (void)rmdir(base);
  return ok;
}

static ssize_t capture_read(int fd, unsigned char *buffer, size_t capacity) {
  size_t used = 0;
  while (used < capacity) {
    ssize_t n = read(fd, buffer + used, capacity - used);
    if (n == 0) return (ssize_t)used;
    if (n < 0) { if (errno == EINTR) continue; return -1; }
    used += (size_t)n;
  }
  return (ssize_t)used;
}
static int output_boundary(const char *name, int to_stderr, int newline) {
  extern long long mdk_str_lit(const char *, long long);
  const mdk_vm_extern *call = lookup(name);
  if (!call || call->arity != 1) return 0;
  const char payload[] = {'A', '\0', 'B', (char)0xc3, (char)0xa9};
  mdk_vm_word input = mdk_str_lit(payload, sizeof(payload));
  mdk_vm_word empty = mdk_str_lit("", 0), fields[] = {3, 5};
  mdk_vm_word tuple = mdk_vm_make_cell(MDK_TUPLE_TAG, 2, fields);
  mdk_vm_word invalid[] = {0, 2, 3, tuple};
  int out[2], err[2];
  if (pipe(out)) return 0;
  if (pipe(err)) { close(out[0]); close(out[1]); return 0; }
  if (fflush(NULL)) { close(out[0]); close(out[1]); close(err[0]); close(err[1]); return 0; }
  GC_atfork_prepare();
  pid_t child = fork();
  if (child == 0) {
    GC_atfork_child();
    if (dup2(out[1], STDOUT_FILENO) < 0 || dup2(err[1], STDERR_FILENO) < 0) _exit(2);
    close(out[0]); close(out[1]); close(err[0]); close(err[1]);
    mdk_vm_word result;
    for (size_t i = 0; i < sizeof(invalid) / sizeof(invalid[0]); ++i)
      if (call->invoke(&invalid[i], &result, NULL)) _exit(3);
    if (!call->invoke(&input, &result, NULL) || result != 1 ||
        !call->invoke(&empty, &result, NULL) || result != 1) _exit(4);
    if (fflush(stdout) || fflush(stderr)) _exit(5);
    _exit(0);
  }
  GC_atfork_parent();
  close(out[1]); close(err[1]);
  if (child < 0) { close(out[0]); close(err[0]); return 0; }
  unsigned char stdout_bytes[64], stderr_bytes[64];
  ssize_t out_len = capture_read(out[0], stdout_bytes, sizeof(stdout_bytes));
  ssize_t err_len = capture_read(err[0], stderr_bytes, sizeof(stderr_bytes));
  close(out[0]); close(err[0]);
  int status;
  while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return 0;
  if (!WIFEXITED(status) || WEXITSTATUS(status) != 0 || out_len < 0 || err_len < 0) return 0;
  unsigned char expected[sizeof(payload) + 2];
  memcpy(expected, payload, sizeof(payload));
  size_t length = sizeof(payload);
  if (newline) { expected[length++] = '\n'; expected[length++] = '\n'; }
  return to_stderr ? out_len == 0 && err_len == (ssize_t)length && !memcmp(stderr_bytes, expected, length) :
    err_len == 0 && out_len == (ssize_t)length && !memcmp(stdout_bytes, expected, length);
}
/* The abort report slots and the stdout stash are private to the runtime, so
   inertness is read off an abort: a real `setAbortReport` would put the note
   after the panic line (or the template in its place), and a real
   `stashRunStdout` armed by `enableRunStdoutFlush` would write its chunk to
   stdout, which is the same pipe here; the adapters leave the plain panic line
   alone. */
static int run_hooks_inert(void) {
  const mdk_vm_extern *call = lookup("setAbortReport"), *stash = lookup("stashRunStdout"),
    *enable = lookup("enableRunStdoutFlush");
  if (!call || !stash || !enable) return 0;
  int err[2];
  if (pipe(err)) return 0;
  if (fflush(NULL)) { close(err[0]); close(err[1]); return 0; }
  GC_atfork_prepare();
  pid_t child = fork();
  if (child == 0) {
    GC_atfork_child();
    if (dup2(err[1], STDERR_FILENO) < 0 || dup2(err[1], STDOUT_FILENO) < 0) _exit(2);
    close(err[0]); close(err[1]);
    mdk_vm_word unit = 1, chunk = mdk_runtime_string("guest chunk"), done;
    if (!enable->invoke(&unit, &done, NULL) || !stash->invoke(&chunk, &done, NULL)) _exit(3);
    mdk_vm_word args[] = {mdk_runtime_string("guest note"), mdk_runtime_string("{\"x\":1}")}, result;
    if (!call->invoke(args, &result, NULL) || result != 1) _exit(3);
    mdk_panic_source(mdk_runtime_string("boom"), NULL);
  }
  GC_atfork_parent();
  close(err[1]);
  if (child < 0) { close(err[0]); return 0; }
  unsigned char bytes[256];
  ssize_t length = capture_read(err[0], bytes, sizeof(bytes) - 1);
  close(err[0]);
  int status;
  while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return 0;
  if (length <= 0 || !WIFEXITED(status) || WEXITSTATUS(status) == 0 || WEXITSTATUS(status) == 3) return 0;
  bytes[length] = 0;
  return strstr((char *)bytes, "[E-PANIC]: boom") && !strstr((char *)bytes, "guest note") &&
    !strstr((char *)bytes, "guest chunk") &&
    !strstr((char *)bytes, "\"x\"");
}
static int output_boundaries(void) {
  return output_boundary("putStr", 0, 0) && output_boundary("putStrLn", 0, 1) &&
    output_boundary("ePutStr", 1, 0) && output_boundary("ePutStrLn", 1, 1);
}
/* An appending stream keeps the bytes a writer left, adds to the end of the
 * file wherever a seek points, and creates a missing file. */
static int append_rows(void) {
  extern long long mdk_array_make(long long, long long);
  const mdk_vm_extern *open_write = lookup("fileOpenWriteRaw"), *open_append = lookup("fileOpenAppendRaw");
  const mdk_vm_extern *write_raw = lookup("fileWriteRaw"), *seek_write = lookup("fileSeekWriteRaw");
  const mdk_vm_extern *close_write = lookup("fileCloseWriteRaw");
  if (!open_write || !open_append || !write_raw || !seek_write || !close_write || open_append->arity != 2) return 0;
  char base[] = "/tmp/medaka-vm-append-XXXXXX";
  if (!mkdtemp(base)) return 0;
  char stream[180], other[180], fresh[180], content[16] = {0};
  snprintf(stream, sizeof(stream), "%s/stream.bin", base);
  snprintf(other, sizeof(other), "%s/other.bin", base);
  snprintf(fresh, sizeof(fresh), "%s/fresh.bin", base);
  int ok = 0;
  mdk_vm_word spath = mdk_runtime_string(stream), fpath = mdk_runtime_string(fresh);
  mdk_vm_word allow = io_grant(stream), deny = io_grant(other), fallow = io_grant(fresh), result, token, payload;
  mdk_vm_word first = mdk_array_make(2 * 2 + 1, 97 * 2 + 1), second = mdk_array_make(1 * 2 + 1, 98 * 2 + 1);
  mdk_vm_word third = mdk_array_make(1 * 2 + 1, 99 * 2 + 1);
  mdk_vm_word open_args[] = {spath, allow}, open_denied[] = {spath, deny};
  if (!open_write->invoke(open_args, &result, NULL) || !ok_payload(result, &token)) goto done;
  mdk_vm_word write_first[] = {spath, token, first, allow}, close_args[] = {spath, token, allow};
  if (!write_raw->invoke(write_first, &result, NULL) || !ok_payload(result, &payload) ||
      !close_write->invoke(close_args, &result, NULL) || !ok_payload(result, &payload)) goto done;
  if (!open_append->invoke(open_denied, &result, NULL) || !denied_stream(result)) goto done;
  if (!open_append->invoke(open_args, &result, NULL) || !ok_payload(result, &token)) goto done;
  mdk_vm_word write_second[] = {spath, token, second, allow}, seek_args[] = {spath, token, 0 * 2 + 1, allow};
  mdk_vm_word write_third[] = {spath, token, third, allow}, close_append[] = {spath, token, allow};
  if (!write_raw->invoke(write_second, &result, NULL) || !ok_payload(result, &payload) ||
      !seek_write->invoke(seek_args, &result, NULL) || !ok_payload(result, &payload) ||
      !write_raw->invoke(write_third, &result, NULL) || !ok_payload(result, &payload) ||
      !close_write->invoke(close_append, &result, NULL) || !ok_payload(result, &payload)) goto done;
  FILE *in = fopen(stream, "rb");
  if (!in) goto done;
  size_t count = fread(content, 1, sizeof(content) - 1, in);
  fclose(in);
  if (count != 4 || memcmp(content, "aabc", 4)) goto done;
  mdk_vm_word fresh_args[] = {fpath, fallow};
  if (access(fresh, F_OK) == 0 || !open_append->invoke(fresh_args, &result, NULL) || !ok_payload(result, &token) ||
      access(fresh, F_OK) != 0) goto done;
  mdk_vm_word fresh_close[] = {fpath, token, fallow};
  if (!close_write->invoke(fresh_close, &result, NULL) || !ok_payload(result, &payload)) goto done;
  ok = 1;
done:
  (void)unlink(stream); (void)unlink(fresh); (void)rmdir(base);
  return ok;
}

int vm_extern_tests(void) {
  if (!boundary_tests() || !text_boundaries() || !float_string_boundary() || !file_boundaries() || !adapter_rows() || !output_boundaries() || !run_hooks_inert()) goto fail;
  if (!append_rows()) goto fail;
  object valid = fixture("intToString", MDK_BC_KIND_INT, (uint64_t)-42);
  if (!string_result(valid, "-42") || !string_result(fixture("floatToString", MDK_BC_KIND_FLOAT, UINT64_C(0x4045000000000000)), "42.0")) goto fail;
  if (!refuse(fixture("unknown", MDK_BC_KIND_INT, 42), "unsupported runtime extern") ||
      !refuse(fixture("netTcpConnect", MDK_BC_KIND_INT, 42), "unsupported runtime extern")) goto fail;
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
