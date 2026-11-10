#include "constructor.h"
#include "value.h"
#include <string.h>

static int named(const unsigned char *name, size_t length, const char *expected) {
  return length == strlen(expected) && !memcmp(name, expected, length);
}

unsigned mdk_vm_builtin_type(const unsigned char *module, size_t module_size,
                              const unsigned char *name, size_t size) {
  if (!named(module, module_size, "core")) return 0;
  return named(name, size, "Option") ? 1 : named(name, size, "Result") ? 2 :
         named(name, size, "Ordering") ? 3 : 0;
}

int mdk_vm_link_constructor(unsigned type, mdk_vm_constructor *constructor) {
  static const struct { unsigned type, ordinal, arity; const char *name; mdk_vm_word header; } rows[] = {
    {1, 0, 1, "Some", MDK_TAG_SOME}, {1, 1, 0, "None", MDK_TAG_NONE},
    {2, 0, 1, "Ok", MDK_TAG_OK}, {2, 1, 1, "Err", MDK_TAG_ERR},
    {3, 0, 0, "Lt", MDK_TAG_LT}, {3, 1, 0, "Eq", MDK_TAG_EQ}, {3, 2, 0, "Gt", MDK_TAG_GT},
  };
  for (size_t i = 0; i < sizeof(rows) / sizeof(rows[0]); ++i)
    if (type == rows[i].type && constructor->ordinal == rows[i].ordinal &&
        constructor->arity == rows[i].arity && named(constructor->name, constructor->name_size, rows[i].name)) {
      constructor->header = rows[i].header;
      return 1;
    }
  return 0;
}

mdk_vm_word mdk_vm_construct(const mdk_vm_constructor *constructor, const mdk_vm_word *fields) {
  return constructor->arity ? mdk_vm_make_cell(constructor->header, constructor->arity, fields) :
         constructor->header * 2 + 1;
}

int mdk_vm_constructor_test(mdk_vm_word value, const mdk_vm_constructor *constructor) {
  if (!constructor->arity) return value == constructor->header * 2 + 1;
  mdk_vm_word *cell = mdk_vm_cell(value, (size_t)constructor->arity + 1);
  return cell && cell[0] == constructor->header;
}

int mdk_vm_constructor_field(mdk_vm_word value, uint32_t index, mdk_vm_word *result) {
  if (index) return 0;
  mdk_vm_word *cell = mdk_vm_cell(value, 2);
  if (!cell || (cell[0] != MDK_TAG_SOME && cell[0] != MDK_TAG_OK && cell[0] != MDK_TAG_ERR)) return 0;
  *result = cell[1];
  return 1;
}

uint32_t mdk_vm_switch_target(const mdk_vm_switch *table, mdk_vm_word value) {
  mdk_vm_word header;
  if (value & 1) header = (value - 1) / 2;
  else {
    mdk_vm_word *cell = mdk_vm_cell(value, 1);
    if (!cell) return table->fallback;
    header = cell[0];
  }
  size_t lo = 0, hi = table->count;
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    if (table->arms[mid].header == header) return table->arms[mid].target;
    if (table->arms[mid].header < header) lo = mid + 1;
    else hi = mid;
  }
  return table->fallback;
}
