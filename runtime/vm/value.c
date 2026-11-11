#include "value.h"
#include "../medaka_runtime.h"
#include "../medaka_abi.h"
#include <gc.h>
#include <limits.h>
#include <string.h>

extern void *mdk_alloc(long long);

mdk_vm_word *mdk_vm_heap_cell(mdk_vm_word value, size_t minimum_words) {
  if (!value || (value & 1) || minimum_words > SIZE_MAX / sizeof(mdk_vm_word)) return NULL;
  void *pointer = (void *)(uintptr_t)value;
  if (GC_base(pointer) != pointer || GC_size(pointer) < minimum_words * sizeof(mdk_vm_word))
    return NULL;
  return pointer;
}

mdk_vm_word *mdk_vm_cell(mdk_vm_word value, size_t minimum_words) {
  mdk_vm_word *heap = mdk_vm_heap_cell(value, minimum_words);
  if (heap) return heap;
  if (!value || (value & 1) || minimum_words > SIZE_MAX / sizeof(mdk_vm_word)) return NULL;
  void *pointer = (void *)(uintptr_t)value;
  long long bytes = mdk_static_cell_bytes(pointer);
  return bytes > 0 && (uint64_t)bytes >= minimum_words * sizeof(mdk_vm_word) ? pointer : NULL;
}

static size_t cell_bytes(const mdk_vm_word *cell) {
  if (GC_base((void *)cell) == cell) return GC_size((void *)cell);
  return (size_t)mdk_static_cell_bytes(cell);
}

int mdk_vm_string(mdk_vm_word value) {
  mdk_vm_word *cell = mdk_vm_cell(value, 3);
  if (!cell || cell[0] != MDK_STR_TAG || cell[1] < 0 || cell[2] < 0 || cell[2] > cell[1])
    return 0;
  size_t capacity = cell_bytes(cell);
  return capacity > MDK_STRING_BYTES_OFFSET &&
         (uint64_t)cell[1] < capacity - MDK_STRING_BYTES_OFFSET &&
         ((const unsigned char *)cell)[MDK_STRING_BYTES_OFFSET + (size_t)cell[1]] == 0;
}

int mdk_vm_byteblock(mdk_vm_word value, size_t *length) {
  mdk_vm_word *cell = mdk_vm_heap_cell(value, 2);
  if (!cell || cell[0] != MDK_BYTEBLOCK_TAG || cell[1] < 0 ||
      (uint64_t)cell[1] > GC_size(cell) - 2 * sizeof(*cell)) return 0;
  *length = (size_t)cell[1];
  return 1;
}

int mdk_vm_array(mdk_vm_word value, size_t *length) {
  mdk_vm_word *cell = mdk_vm_heap_cell(value, 1);
  if (!cell || cell[0] < 0 || (uint64_t)cell[0] > GC_size(cell) / sizeof(*cell) - 1)
    return 0;
  *length = (size_t)cell[0];
  return 1;
}

int mdk_vm_tuple(mdk_vm_word value, uint32_t fields) {
  mdk_vm_word *cell = mdk_vm_cell(value, (size_t)fields + 1);
  /* Native tuples have no arity word. Typing proves exact arity; this checks
     the header and storage bound, including Boehm's allocation rounding. */
  return cell && cell[0] == MDK_TUPLE_TAG;
}

int mdk_vm_list(mdk_vm_word value) {
  mdk_vm_word checkpoint = value;
  size_t power = 1, distance = 0;
  while (value != MDK_TAG_NIL * 2 + 1) {
    mdk_vm_word *cell = mdk_vm_cell(value, 3);
    if (!cell || cell[0] != MDK_TAG_CONS) return 0;
    value = cell[2];
    if (value == checkpoint) return 0;
    if (++distance == power) {
      checkpoint = value; distance = 0;
      if (power <= SIZE_MAX / 2) power *= 2;
    }
  }
  return 1;
}

int mdk_vm_string_list(mdk_vm_word value) {
  if (!mdk_vm_list(value)) return 0;
  while (value != MDK_TAG_NIL * 2 + 1) {
    const mdk_vm_word *cell = (const mdk_vm_word *)(uintptr_t)value;
    if (!mdk_vm_string(cell[1])) return 0;
    value = cell[2];
  }
  return 1;
}

int mdk_vm_cons(mdk_vm_word value) {
  mdk_vm_word *cell = mdk_vm_cell(value, 3);
  return cell && cell[0] == MDK_TAG_CONS;
}

int mdk_vm_field(mdk_vm_word value, uint32_t index, mdk_vm_word *result) {
  mdk_vm_word *cell = mdk_vm_cell(value, (size_t)index + 2);
  if (!cell || (cell[0] != MDK_TUPLE_TAG && (cell[0] != MDK_TAG_CONS || index >= 2)))
    return 0;
  *result = cell[(size_t)index + 1];
  return 1;
}

mdk_vm_word mdk_vm_make_cell(mdk_vm_word header, size_t count, const mdk_vm_word *fields) {
  if (count >= SIZE_MAX / sizeof(mdk_vm_word) ||
      count >= (size_t)LLONG_MAX / sizeof(mdk_vm_word)) return 0;
  mdk_vm_word *cell = mdk_alloc((long long)((count + 1) * sizeof(*cell)));
  if (!cell) return 0;
  cell[0] = header;
  if (count) memcpy(cell + 1, fields, count * sizeof(*cell));
  return (mdk_vm_word)(uintptr_t)cell;
}

/* Loaded constructor headers are positive. LLONG_MIN is distinct from public
   cell tags, including PAP's -1; the self pointer rejects copied tokens. */
static mdk_vm_word *list_builder(mdk_vm_word value) {
  mdk_vm_word *cell = mdk_vm_heap_cell(value, 4);
  return cell && cell[0] == LLONG_MIN && cell[1] == value ? cell : NULL;
}

static void store_link(mdk_vm_word *slot, mdk_vm_word value) {
  *slot = value;
  GC_END_STUBBORN_CHANGE(slot);
  GC_reachable_here((void *)(uintptr_t)value);
}

mdk_vm_word mdk_vm_list_builder_new(void) {
  mdk_vm_word fields[] = {0, MDK_TAG_NIL * 2 + 1, 0};
  mdk_vm_word value = mdk_vm_make_cell(LLONG_MIN, 3, fields);
  if (value) store_link((mdk_vm_word *)(uintptr_t)value + 1, value);
  return value;
}

int mdk_vm_list_builder_append(mdk_vm_word value, mdk_vm_word item) {
  mdk_vm_word *builder = list_builder(value);
  if (!builder) return 0;
  mdk_vm_word fields[] = {item, MDK_TAG_NIL * 2 + 1};
  mdk_vm_word node = mdk_vm_make_cell(MDK_TAG_CONS, 2, fields);
  if (!node) return 0;
  if (builder[3]) store_link((mdk_vm_word *)(uintptr_t)builder[3] + 2, node);
  else store_link(builder + 2, node);
  store_link(builder + 3, node);
  GC_reachable_here(builder);
  return 1;
}

int mdk_vm_list_builder_finish(mdk_vm_word value, mdk_vm_word tail, mdk_vm_word *result) {
  mdk_vm_word *builder = list_builder(value);
  if (!builder || (tail != MDK_TAG_NIL * 2 + 1 && !mdk_vm_cons(tail))) return 0;
  if (builder[3]) {
    store_link((mdk_vm_word *)(uintptr_t)builder[3] + 2, tail);
    *result = builder[2];
  } else *result = tail;
  builder[1] = builder[2] = builder[3] = 0;
  GC_END_STUBBORN_CHANGE(builder);
  GC_reachable_here((void *)(uintptr_t)*result);
  return 1;
}
