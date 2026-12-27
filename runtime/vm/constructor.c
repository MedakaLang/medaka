#include "constructor.h"
#include "value.h"
#include <string.h>
#include <stdlib.h>
#include <gc.h>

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

/* `Some` and `None` have no cell and no header word: their constructor rows
   keep MDK_TAG_SOME and MDK_TAG_NONE as identities, and the words are those of
   mdk_some and mdk_none.  A word does not say whether it is an `Option`, so the
   two tests below answer for a value the program's types say is one. */
mdk_vm_word mdk_vm_construct(const mdk_vm_constructor *constructor, const mdk_vm_word *fields) {
  if (!constructor->arity)
    return constructor->header == MDK_TAG_NONE ? mdk_none() : constructor->header * 2 + 1;
  if (constructor->header == MDK_TAG_SOME) return mdk_some(fields[0]);
  return mdk_vm_make_cell(constructor->header, constructor->arity, fields);
}

int mdk_vm_constructor_test(mdk_vm_word value, const mdk_vm_constructor *constructor) {
  if (!constructor->arity)
    return value == (constructor->header == MDK_TAG_NONE ? MDK_NONE_WORD
                                                         : constructor->header * 2 + 1);
  if (constructor->header == MDK_TAG_SOME) return value != MDK_NONE_WORD;
  mdk_vm_word *cell = mdk_vm_cell(value, (size_t)constructor->arity + 1);
  return cell && cell[0] == constructor->header;
}

int mdk_vm_some_payload(mdk_vm_word value, mdk_vm_word *result) {
  if (value == MDK_NONE_WORD) return 0;
  *result = MDK_IS_OPTION_WORD(value) ? value - 8 : value;
  return 1;
}

static int compare_name(const unsigned char *a, size_t an, const unsigned char *b, size_t bn) {
  int c = memcmp(a, b, an < bn ? an : bn);
  return c ? c : (an > bn) - (an < bn);
}

static int type_name_order(const void *a, const void *b) {
  const mdk_vm_reference *x = *(const mdk_vm_reference *const *)a;
  const mdk_vm_reference *y = *(const mdk_vm_reference *const *)b;
  return compare_name(x->type_name, x->type_name_size, y->type_name, y->type_name_size);
}

static int type_id_order(const void *a, const void *b) {
  uint32_t x = (*(const mdk_vm_reference *const *)a)->type_id;
  uint32_t y = (*(const mdk_vm_reference *const *)b)->type_id;
  return (x > y) - (x < y);
}

static int constructor_header_order(const void *a, const void *b) {
  mdk_vm_word x = (*(const mdk_vm_constructor *const *)a)->header;
  mdk_vm_word y = (*(const mdk_vm_constructor *const *)b)->header;
  return (x > y) - (x < y);
}

static int constructor_name_order(const void *a, const void *b) {
  const mdk_vm_constructor *x = *(const mdk_vm_constructor *const *)a;
  const mdk_vm_constructor *y = *(const mdk_vm_constructor *const *)b;
  mdk_vm_word xt = x->header >> 32, yt = y->header >> 32;
  if (xt != yt) return (xt > yt) - (xt < yt);
  return compare_name(x->name, x->name_size, y->name, y->name_size);
}

static inline size_t first_arity(mdk_vm_word header, size_t mask) {
  return (size_t)(((uint64_t)header * UINT64_C(0x9E3779B97F4A7C15)) >> 32) & mask;
}

const char *mdk_vm_constructor_registry(mdk_vm_program *program) {
  size_t types = 0, constructors = 0;
  for (uint32_t i = 0; i < program->reference_count; ++i) {
    types += program->references[i].kind == 10;
    constructors += program->references[i].kind == 4;
  }
  if (types > SIZE_MAX / sizeof(void *) || constructors > SIZE_MAX / sizeof(void *))
    return "constructor registry size overflow";
  mdk_vm_reference **definitions = types ? GC_malloc(types * sizeof(*definitions)) : NULL;
  mdk_vm_constructor **rows = constructors ? GC_malloc(constructors * sizeof(*rows)) : NULL;
  if ((types && !definitions) || (constructors && !rows)) return "constructor registry allocation failed";
  types = 0; constructors = 0;
  for (uint32_t i = 0; i < program->reference_count; ++i) {
    mdk_vm_reference *ref = program->references + i;
    if (ref->kind == 10) definitions[types++] = ref;
    if (ref->kind == 4) rows[constructors++] = ref->constructor;
  }
  if (types) {
    qsort(definitions, types, sizeof(*definitions), type_name_order);
    for (size_t i = 1; i < types; ++i)
      if (!type_name_order(definitions + i - 1, definitions + i) &&
          definitions[i - 1]->type_id != definitions[i]->type_id)
        return "type has conflicting planned identities";
    qsort(definitions, types, sizeof(*definitions), type_id_order);
    for (size_t i = 1; i < types; ++i)
      if (definitions[i - 1]->type_id == definitions[i]->type_id &&
          type_name_order(definitions + i - 1, definitions + i))
        return "planned type identity names distinct types";
  }
  if (constructors) {
    qsort(rows, constructors, sizeof(*rows), constructor_name_order);
    for (size_t i = 1; i < constructors; ++i)
      if (!constructor_name_order(rows + i - 1, rows + i) &&
          (rows[i - 1]->header != rows[i]->header || rows[i - 1]->arity != rows[i]->arity))
        return "constructor name has conflicting metadata";
    qsort(rows, constructors, sizeof(*rows), constructor_header_order);
    for (size_t i = 1; i < constructors; ++i)
      if (rows[i - 1]->header == rows[i]->header &&
          (rows[i - 1]->arity != rows[i]->arity || constructor_name_order(rows + i - 1, rows + i)))
        return "constructor ordinal has conflicting metadata";
  }
  size_t places = 8;
  while (places < 2 * constructors) places *= 2;
  mdk_vm_arity *arities = GC_malloc_atomic(places * sizeof(*arities));
  if (!arities) return "constructor registry allocation failed";
  memset(arities, 0, places * sizeof(*arities));
  for (size_t i = 0; i < constructors; ++i) {
    size_t at = first_arity(rows[i]->header, places - 1);
    while (arities[at].words && arities[at].header != rows[i]->header) at = (at + 1) & (places - 1);
    arities[at] = (mdk_vm_arity){rows[i]->header, (uint64_t)rows[i]->arity + 1};
  }
  program->arities = arities;
  program->arity_mask = places - 1;
  return NULL;
}

int mdk_vm_project_field(const mdk_vm_program *program, mdk_vm_word value,
                         uint32_t index, mdk_vm_word *result) {
  size_t words = mdk_vm_storage_words(value);
  if ((uint64_t)index + 1 >= words) return 0;
  const mdk_vm_word *cell = (const void *)(uintptr_t)value;
  if (cell[0] == MDK_TUPLE_TAG || (cell[0] == MDK_TAG_CONS && index < 2)) {
    *result = cell[(size_t)index + 1];
    return 1;
  }
  const mdk_vm_arity *known = program->arities + first_arity(cell[0], program->arity_mask);
  while (known->header != cell[0] && known->words)
    known = program->arities + ((size_t)(known + 1 - program->arities) & program->arity_mask);
  if ((uint64_t)index + 1 >= known->words || known->words > words) return 0;
  *result = cell[(size_t)index + 1];
  return 1;
}

uint32_t mdk_vm_switch_target(const mdk_vm_switch *table, mdk_vm_word value) {
  mdk_vm_word header;
  if (table->option) header = value == MDK_NONE_WORD ? MDK_TAG_NONE : MDK_TAG_SOME;
  else if (value & 1) header = (value - 1) / 2;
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
