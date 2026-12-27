#include "medaka_abi.h"
#include "medaka_runtime.h"
#include "vm/value.h"
#include "vm/constructor.h"
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;

static const mdk_vm_word tuple[] = {MDK_TUPLE_TAG, 41, 45};
static const mdk_vm_word short_tuple[] = {MDK_TUPLE_TAG, 41};
static const mdk_vm_word pair[] = {101, 41, 45};
static const mdk_vm_word short_pair[] = {101, 41};
static const mdk_vm_word list[] = {MDK_TAG_CONS, 85, MDK_TAG_NIL * 2 + 1};
static const mdk_vm_word short_list[] = {MDK_TAG_CONS, 85};
static const struct {
  mdk_vm_word tag, bytes, characters;
  char data[8];
} text = {MDK_STR_TAG, 3, 3, "cat"};
static const struct {
  mdk_vm_word tag, bytes, characters;
  char data[8];
} bad_text = {MDK_STR_TAG, 8, 3, "cat"};
static const mdk_vm_word static_array[] = {2, 41, 45};
static const mdk_vm_word static_block[] = {MDK_BYTEBLOCK_TAG, 0};
static const mdk_vm_word unregistered[] = {MDK_TUPLE_TAG, 41, 45};
static const mdk_vm_word many_cells[521][3];

static mdk_vm_word word(const void *p) { return (mdk_vm_word)(uintptr_t)p; }

#define CHECK(condition, message) do { \
  if (!(condition)) { fprintf(stderr, "static cell registry: %s\n", message); return 1; } \
} while (0)

static void *register_many(void *rows) {
  mdk_register_static_cells(rows, 522);
  return NULL;
}

int mdk_program_main(int argc, char **argv) {
  (void)argc; (void)argv;
  static const struct mdk_static_cell rows[] = {
    {tuple, 3}, {short_tuple, 2}, {pair, 3}, {short_pair, 2}, {list, 3}, {short_list, 2},
    {&text, 4}, {&bad_text, 4}, {static_array, 3}, {static_block, 2},
    {tuple, 3},
  };
  mdk_register_static_cells(rows, (long long)(sizeof(rows) / sizeof(rows[0])));
  static const struct mdk_static_cell again[] = {{tuple, 3}};
  mdk_register_static_cells(again, 1);
  CHECK(mdk_static_cell_bytes(tuple) == 24, "duplicate tuple descriptor");
  CHECK(mdk_static_cell_bytes((const char *)tuple + 8) == 0, "interior descriptor");
  CHECK(mdk_static_cell_bytes(unregistered) == 0, "unregistered descriptor");
  static struct mdk_static_cell many[522];
  for (size_t i = 0; i < 521; ++i) {
    size_t index = (i * 197) % 521;
    many[i] = (struct mdk_static_cell){many_cells[index], (long long)(1 + index % 3)};
  }
  many[521] = many[0];
  CHECK(mdk_static_cell_bytes(many_cells[0]) == 0, "future descriptor");
  pthread_t registrar;
  CHECK(pthread_create(&registrar, NULL, register_many, many) == 0, "start registration");
  CHECK(pthread_join(registrar, NULL) == 0, "finish registration");
  CHECK(mdk_static_cell_bytes(many_cells[0]) == 8, "descriptor published after a miss");
  for (size_t i = 0; i < 521; ++i) {
    CHECK(mdk_static_cell_bytes(many_cells[i]) == (long long)(8 * (1 + i % 3)),
          "large shuffled segment size");
    CHECK(mdk_static_cell_bytes(many_cells[i] + 1) == 0, "large segment interior");
  }
  CHECK(mdk_static_cell_bytes(tuple) == 24 && mdk_static_cell_bytes(short_tuple) == 16,
        "cells of the earlier segments");
  CHECK(mdk_vm_tuple(word(tuple), 2), "registered tuple");
  CHECK(!mdk_vm_tuple(word(short_tuple), 2), "short tuple");
  CHECK(!mdk_vm_tuple(word(unregistered), 2), "unregistered tuple");
  CHECK(!mdk_vm_cell(word(tuple + 1), 1), "interior pointer");
  CHECK(!mdk_vm_cell(2, 1) && !mdk_vm_cell(0, 1) && !mdk_vm_cell(3, 1), "forged pointers");
  /* Beside a constructor of another arity, whose header is the next one. */
  mdk_vm_constructor pair_ctor = {.name = (const unsigned char *)"Pair", .name_size = 4, .arity = 2, .header = pair[0]};
  mdk_vm_constructor other_ctor = {.name = (const unsigned char *)"Other", .name_size = 5, .arity = 1, .header = pair[0] + 1};
  mdk_vm_reference references[] = {{.kind = 4, .constructor = &pair_ctor}, {.kind = 4, .constructor = &other_ctor}};
  mdk_vm_program program = {.references = references, .reference_count = 2};
  CHECK(!mdk_vm_constructor_registry(&program), "constructor registry");
  mdk_vm_word field = 0;
  CHECK(mdk_vm_project_field(&program, word(pair), 0, &field) && field == 41, "constructor first field");
  CHECK(mdk_vm_project_field(&program, word(pair), 1, &field) && field == 45, "constructor last field");
  CHECK(!mdk_vm_project_field(&program, word(short_pair), 0, &field), "constructor requires its full extent");
  CHECK(!mdk_vm_project_field(&program, word(pair), UINT32_MAX, &field), "field index bound");
  CHECK(mdk_vm_project_field(&program, word(tuple), 1, &field) && field == 45, "tuple field");
  CHECK(!mdk_vm_project_field(&program, word(tuple), 2, &field), "tuple field bound");
  CHECK(mdk_vm_list(word(list)) && mdk_vm_cons(word(list)), "registered list");
  CHECK(!mdk_vm_list(word(short_list)), "short list");
  CHECK(mdk_vm_string(word(&text)), "registered string");
  CHECK(!mdk_vm_string(word(&bad_text)), "string length bound");
  size_t length = 99;
  CHECK(!mdk_vm_array(word(static_array), &length), "static array must be refused");
  CHECK(!mdk_vm_byteblock(word(static_block), &length), "static byte block must be refused");
  CHECK(!mdk_vm_heap_cell(word(tuple), 1), "static cell must not be mutable heap");
  mdk_vm_word *heap_array = mdk_alloc(3 * sizeof(*heap_array));
  CHECK(heap_array, "heap allocation");
  heap_array[0] = 2; heap_array[1] = 41; heap_array[2] = 45;
  CHECK(mdk_vm_array(word(heap_array), &length) && length == 2, "heap array");
  CHECK(mdk_vm_heap_cell(word(heap_array), 3) == heap_array, "heap provenance");
  mdk_vm_word *heap_block = mdk_alloc(2 * sizeof(*heap_block));
  CHECK(heap_block, "heap byte block allocation");
  heap_block[0] = MDK_BYTEBLOCK_TAG; heap_block[1] = 0;
  CHECK(mdk_vm_byteblock(word(heap_block), &length) && length == 0, "heap byte block");
  puts("static cell registry passed");
  return 0;
}
