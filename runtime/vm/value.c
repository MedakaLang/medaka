#include "value.h"
#include "../medaka_runtime.h"
#include "../medaka_abi.h"
#include <gc.h>
#include <limits.h>
#include <string.h>

extern void *mdk_alloc(long long);

/* What was measured since the last collection. A block that a value refers
   to is neither freed nor moved, so its size stands until a collection may
   have given its address to another block; the blocks this runtime frees by
   hand (stacks, roots, tables) are never values. A static cell stays outside
   the heap.

   `measured` holds addresses: the size of the collector block that starts
   there, or 0 when none does. The addresses are hidden, so a row keeps no
   block alive.

   `pages` holds 4 KiB pages of small blocks. The collector cuts one of its
   heap blocks, a power-of-two number of such pages, into blocks of one size
   from the start, so on a page that holds a block of `bytes` at offset
   `phase`, modulo `bytes`, every address at that phase whose block ends
   inside the page starts a block of `bytes`: the answer GC_base and GC_size
   give there. A heap block of small blocks returns to the collector only in
   a collection, by hand or not, which is why SMALL stops at half of the
   smallest heap block.

   `inverse` is 2^24 / bytes rounded up. For an offset below 2^12 and at most
   2^11 bytes, the product of the offset and the rounding error stays below
   2^24, so `offset * inverse >> 24` is the exact quotient and the remainder
   costs no division. */
enum { MEASURED = 32, PAGES = 1024, PAGE = 4096, SMALL = 2048, INVERSE_BITS = 24 };
typedef struct { uintptr_t page; uint16_t bytes, phase; uint32_t inverse; } known_page;
static _Thread_local struct { GC_hidden_pointer address; size_t bytes; } measured[MEASURED];
static _Thread_local known_page pages[PAGES];
static _Thread_local GC_word measured_at;

static inline uint32_t page_phase(const known_page *known, uint32_t offset) {
  uint32_t blocks = (uint32_t)(((uint64_t)offset * known->inverse) >> INVERSE_BITS);
  return offset - blocks * known->bytes;
}

/* The collector's answer, for an address the page table does not settle. */
static __attribute__((noinline)) size_t measure(const void *pointer, GC_word now) {
  GC_hidden_pointer address = GC_HIDE_POINTER(pointer);
  unsigned slot = (unsigned)((uintptr_t)pointer >> 4) & (MEASURED - 1);
  if (now != measured_at) {
    memset(measured, 0, sizeof(measured));
    memset(pages, 0, sizeof(pages));
    measured_at = now;
  } else if (measured[slot].address == address) return measured[slot].bytes;
  size_t bytes = GC_base((void *)pointer) == pointer ? GC_size(pointer) : 0;
  if (bytes && bytes <= SMALL) {
    known_page *known = &pages[((uintptr_t)pointer / PAGE) & (PAGES - 1)];
    known->page = (uintptr_t)pointer / PAGE;
    known->bytes = (uint16_t)bytes;
    known->inverse = (uint32_t)((((uint64_t)1 << INVERSE_BITS) + bytes - 1) / bytes);
    known->phase = (uint16_t)page_phase(known, (uint32_t)((uintptr_t)pointer % PAGE));
  }
  measured[slot].address = address;
  measured[slot].bytes = bytes;
  return bytes;
}

static inline size_t heap_bytes(const void *pointer) {
  GC_word now = GC_get_gc_no();
  uintptr_t page = (uintptr_t)pointer / PAGE;
  uint32_t offset = (uint32_t)((uintptr_t)pointer % PAGE);
  const known_page *known = &pages[page & (PAGES - 1)];
  if (now == measured_at && known->bytes && known->page == page &&
      offset + known->bytes <= PAGE && page_phase(known, offset) == known->phase)
    return known->bytes;
  return measure(pointer, now);
}

/* The heap cell `value` names, with its block's size, asked once: a check
   that bounds a field by the block reads `bytes` instead of asking again. */
static inline mdk_vm_word *heap_cell_sized(mdk_vm_word value, size_t minimum_words,
                                           size_t *bytes) {
  if (!value || (value & 1) || minimum_words > SIZE_MAX / sizeof(mdk_vm_word)) return NULL;
  void *pointer = (void *)(uintptr_t)value;
  *bytes = heap_bytes(pointer);
  if (!*bytes || *bytes < minimum_words * sizeof(mdk_vm_word)) return NULL;
  return pointer;
}

mdk_vm_word *mdk_vm_heap_cell(mdk_vm_word value, size_t minimum_words) {
  size_t bytes;
  return heap_cell_sized(value, minimum_words, &bytes);
}

mdk_vm_word *mdk_vm_heap_cell_words(mdk_vm_word value, size_t minimum_words, size_t *words) {
  size_t bytes;
  mdk_vm_word *cell = heap_cell_sized(value, minimum_words, &bytes);
  if (cell) *words = bytes / sizeof(*cell);
  return cell;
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
  size_t bytes = heap_bytes(cell);
  return bytes ? bytes : (size_t)mdk_static_cell_bytes(cell);
}

size_t mdk_vm_storage_words(mdk_vm_word value) {
  if (!value || (value & 1)) return 0;
  const mdk_vm_word *cell = (const void *)(uintptr_t)value;
  return cell_bytes(cell) / sizeof(*cell);
}

int mdk_vm_string(mdk_vm_word value) {
  size_t capacity;
  mdk_vm_word *cell = heap_cell_sized(value, 3, &capacity);
  if (!cell) {
    if (!value || (value & 1)) return 0;
    cell = (mdk_vm_word *)(uintptr_t)value;
    long long bytes = mdk_static_cell_bytes(cell);
    if (bytes <= 0 || (uint64_t)bytes < 3 * sizeof(*cell)) return 0;
    capacity = (size_t)bytes;
  }
  if (cell[0] != MDK_STR_TAG || cell[1] < 0 || cell[2] < 0 || cell[2] > cell[1])
    return 0;
  return capacity > MDK_STRING_BYTES_OFFSET &&
         (uint64_t)cell[1] < capacity - MDK_STRING_BYTES_OFFSET &&
         ((const unsigned char *)cell)[MDK_STRING_BYTES_OFFSET + (size_t)cell[1]] == 0;
}

int mdk_vm_byteblock(mdk_vm_word value, size_t *length) {
  size_t bytes;
  mdk_vm_word *cell = heap_cell_sized(value, 2, &bytes);
  if (!cell || cell[0] != MDK_BYTEBLOCK_TAG || cell[1] < 0 ||
      (uint64_t)cell[1] > bytes - 2 * sizeof(*cell)) return 0;
  *length = (size_t)cell[1];
  return 1;
}

int mdk_vm_array(mdk_vm_word value, size_t *length) {
  size_t bytes;
  mdk_vm_word *cell = heap_cell_sized(value, 1, &bytes);
  if (!cell || cell[0] < 0 || (uint64_t)cell[0] > bytes / sizeof(*cell) - 1)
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

/* Lists proven proper since the last collection, by the address of their
   first cell. A cons cell is not written once a list it belongs to is a value:
   no instruction stores into one, native code fills the cells it allocates
   before it returns them, and a list builder hands out its cells only when it
   is finished. So a list proven once stays proper while its first cell stays
   allocated, which it does until a collection, and the rows are dropped at
   each collection as the measured sizes above are. Only a list of at least
   PROPER_LONG cells is remembered: a shorter walk costs less than a row is
   worth. The addresses are hidden, so a row keeps no list alive. */
enum { PROPER = 64, PROPER_LONG = 16 };
static _Thread_local GC_hidden_pointer proper[PROPER];
static _Thread_local GC_word proper_at;

static inline unsigned proper_slot(mdk_vm_word value) {
  return (unsigned)((uintptr_t)value >> 4) & (PROPER - 1);
}

static inline int proper_known(mdk_vm_word value, GC_word now) {
  return now == proper_at &&
         proper[proper_slot(value)] == GC_HIDE_POINTER((void *)(uintptr_t)value);
}

static void proper_remember(mdk_vm_word value) {
  GC_word now = GC_get_gc_no();
  if (now != proper_at) {
    memset(proper, 0, sizeof(proper));
    proper_at = now;
  }
  proper[proper_slot(value)] = GC_HIDE_POINTER((void *)(uintptr_t)value);
}

int mdk_vm_list(mdk_vm_word value) {
  const mdk_vm_word nil = MDK_TAG_NIL * 2 + 1, head = value;
  GC_word now = GC_get_gc_no();
  mdk_vm_word checkpoint = value;
  size_t power = 1, distance = 0, cells = 0;
  while (value != nil) {
    /* The rest of the list was proven by an earlier walk. */
    if (proper_known(value, now)) break;
    mdk_vm_word *cell = mdk_vm_cell(value, 3);
    if (!cell || cell[0] != MDK_TAG_CONS) return 0;
    value = cell[2];
    ++cells;
    if (value == checkpoint) return 0;
    if (++distance == power) {
      checkpoint = value; distance = 0;
      if (power <= SIZE_MAX / 2) power *= 2;
    }
  }
  if (cells >= PROPER_LONG) proper_remember(head);
  return 1;
}

void mdk_vm_list_appended(mdk_vm_word result, mdk_vm_word right) {
  if (result != MDK_TAG_NIL * 2 + 1 && !(result & 1) && proper_known(right, GC_get_gc_no()))
    proper_remember(result);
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

mdk_vm_word mdk_vm_make_cell(mdk_vm_word header, size_t count, const mdk_vm_word *fields) {
  if (count >= SIZE_MAX / sizeof(mdk_vm_word) ||
      count >= (size_t)LLONG_MAX / sizeof(mdk_vm_word)) return 0;
  mdk_vm_word *cell = mdk_alloc((long long)((count + 1) * sizeof(*cell)));
  if (!cell) return 0;
  cell[0] = header;
  mdk_vm_move_down(cell + 1, fields, count);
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
