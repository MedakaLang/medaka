#include "fail.h"
#include "medaka_abi.h"
#include "medaka_runtime.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include "vm/vm.h"
#include <gc.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { unsigned char b[512]; size_t n, type_name, ctor_name, type_ref, ordinal, arity, ctor_constant, code, count; } object;
static void byte(object *o, unsigned x) { o->b[o->n++] = (unsigned char)x; }
static void word(object *o, unsigned x) { for (unsigned i = 0; i < 4; ++i) byte(o, x >> (8 * i)); }
static void name(object *o, const char *s) { size_t n = strlen(s); word(o, (unsigned)n); memcpy(o->b + o->n, s, n); o->n += n; }
static void numeric(object *o, unsigned x) { byte(o, 0); byte(o, 0); word(o, x); word(o, 0); }
static void prefix(object *o, const char *type, const char *ctor, unsigned ordinal, unsigned arity) {
  int local = !strcmp(type, "Local");
  word(o, 2); byte(o, local ? 10 : 3); name(o, local ? "m" : "core");
  o->type_name = o->n + 4; name(o, type);
  if (local) word(o, 17);
  byte(o, 4); o->type_ref = o->n; word(o, 0); o->ctor_name = o->n + 4; name(o, ctor);
  o->ordinal = o->n; word(o, ordinal); o->arity = o->n; word(o, arity);
}
static void function(object *o, const unsigned char *code, size_t len) {
  word(o, 1); name(o, "main"); word(o, 0); word(o, 0); word(o, 0); word(o, (unsigned)len);
  o->code = o->n; memcpy(o->b + o->n, code, len); o->n += len;
  word(o, 1); byte(o, 0); byte(o, 0);
}
static object fixture(const char *type, const char *ctor, unsigned ordinal, unsigned arity, unsigned mode) {
  object o = {{'M','D','K','B'}, 4, 0, 0, 0, 0, 0, 0, 0, 0};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION); name(&o, "m"); byte(&o, 0); word(&o, 0);
  word(&o, 2); numeric(&o, 42); byte(&o, 5); o.ctor_constant = o.n; word(&o, 1);
  prefix(&o, type, ctor, ordinal, arity);
  unsigned char code[32]; size_t n = 0;
  if (arity) { code[n++] = MDK_BC_CONST; memset(code + n, 0, 4); n += 4; }
  code[n++] = MDK_BC_CONSTRUCTOR; code[n++] = 1; memset(code + n, 0, 3); n += 3;
  code[n++] = (unsigned char)arity; memset(code + n, 0, 3); n += 3;
  if (mode == 1) { code[n++] = MDK_BC_TEST_TAG; code[n++] = 1; memset(code + n, 0, 3); n += 3; }
  if (mode == 4) { code[n++] = MDK_BC_VARIANT_CHECK; code[n++] = 1; memset(code + n, 0, 7); n += 7; }
  if (mode == 2 && !strcmp(ctor, "Some")) code[n++] = MDK_BC_SOME_PAYLOAD;
  else if (mode == 2) { code[n++] = MDK_BC_FIELD_GET; memset(code + n, 0, 4); n += 4; }
  code[n++] = MDK_BC_RETURN;
  function(&o, code, n); o.count = o.code + (arity ? 10 : 5); return o;
}
/* `Some None`, then what `mode` asks of it: 0 the word, 1 its payload, 2 and 3
   the `Some` and `None` tests, 4 the payload of a bare `None`. */
static object nested_option(unsigned mode) {
  object o = {{'M','D','K','B'}, 4, 0, 0, 0, 0, 0, 0, 0, 0};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION); name(&o, "m"); byte(&o, 0); word(&o, 0);
  word(&o, 2); byte(&o, 5); word(&o, 1); byte(&o, 5); word(&o, 2);
  word(&o, 3); byte(&o, 3); name(&o, "core"); name(&o, "Option");
  byte(&o, 4); word(&o, 0); name(&o, "Some"); word(&o, 0); word(&o, 1);
  byte(&o, 4); word(&o, 0); name(&o, "None"); word(&o, 1); word(&o, 0);
  unsigned char code[40]; size_t n = 0;
  code[n++] = MDK_BC_CONSTRUCTOR; code[n++] = 1; memset(code + n, 0, 7); n += 7;
  if (mode != 4) {
    code[n++] = MDK_BC_CONSTRUCTOR; memset(code + n, 0, 4); n += 4;
    code[n++] = 1; memset(code + n, 0, 3); n += 3;
  }
  if (mode == 1 || mode == 4) code[n++] = MDK_BC_SOME_PAYLOAD;
  if (mode == 2 || mode == 3) {
    code[n++] = MDK_BC_TEST_TAG; code[n++] = mode == 2 ? 0 : 1; memset(code + n, 0, 3); n += 3;
  }
  code[n++] = MDK_BC_RETURN;
  function(&o, code, n); return o;
}
static int nested_option_gives(unsigned mode, mdk_vm_word expected, const char *refusal) {
  object o = nested_option(mode);
  mdk_vm_fault fault = {0}; mdk_vm_program *p = mdk_vm_load(o.b, o.n, &fault); mdk_vm_result result = {0};
  if (!p) { fprintf(stderr, "nested option %u: %s\n", mode, fault.reason ? fault.reason : "no reason"); return 0; }
  int ran = mdk_vm_initialize(p, (mdk_vm_limits){100, 32, 1000}, &fault) &&
      mdk_vm_run(p, 0, (mdk_vm_limits){100, 32, 1000}, &result, &fault);
  int ok = refusal ? !ran && fault.reason && !strcmp(fault.reason, refusal) : ran && result.value == expected;
  if (!ok) fprintf(stderr, "nested option %u: ran %d, value %lld, reason %s\n", mode, ran,
                   (long long)result.value, fault.reason ? fault.reason : "none");
  mdk_vm_result_destroy(&result); mdk_vm_program_destroy(p); return ok;
}
static int refused(object o, const char *reason) {
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(o.b, o.n, &fault);
  if (p) { mdk_vm_program_destroy(p); return 0; }
  if (fault.reason && !strcmp(fault.reason, reason)) return 1;
  fprintf(stderr, "expected refusal %s, got %s\n", reason, fault.reason ? fault.reason : "none"); return 0;
}
static int run(object o, mdk_vm_word expected_header, unsigned arity, unsigned mode) {
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(o.b, o.n, &fault); mdk_vm_result result = {0};
  if (!p) return 0;
  int ok = mdk_vm_initialize(p, (mdk_vm_limits){100, 32, 1000}, &fault) &&
      mdk_vm_run(p, 0, (mdk_vm_limits){100, 32, 1000}, &result, &fault);
  if (ok && mode == 1) ok = result.value == 3;
  else if (ok && mode == 2) ok = result.value == 85;
  else if (ok && mode == 3) ok = result.value == 15;
  else if (ok && expected_header == MDK_TAG_SOME) ok = result.value == 85;
  else if (ok && expected_header == MDK_TAG_NONE) ok = result.value == MDK_NONE_WORD;
  else if (ok && arity) {
    mdk_vm_word *cell = mdk_vm_cell(result.value, 2);
    ok = cell && cell[0] == expected_header && cell[1] == 85;
  } else if (ok) ok = result.value == expected_header * 2 + 1;
  mdk_vm_result_destroy(&result); mdk_vm_program_destroy(p); return ok;
}

static object switch_fixture(unsigned arity, int duplicate) {
  object o = {{'M','D','K','B'}, 4, 0, 0, 0, 0, 0, 0, 0, 0};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION); name(&o, "m"); byte(&o, 0); word(&o, 0);
  word(&o, 5); numeric(&o, 42); byte(&o, 5); word(&o, 1);
  byte(&o, 6); word(&o, duplicate ? 2 : 1); word(&o, 1); word(&o, arity ? 19 : 14);
  if (duplicate) { word(&o, 4); word(&o, arity ? 19 : 14); }
  o.count = o.n; word(&o, arity ? 25 : 20);
  numeric(&o, 7); byte(&o, 5); word(&o, 1);
  prefix(&o, "Option", arity ? "Some" : "None", arity ? 0 : 1, arity);
  unsigned char code[32]; size_t n = 0;
  if (arity) { code[n++] = MDK_BC_CONST; memset(code + n, 0, 4); n += 4; }
  code[n++] = MDK_BC_CONSTRUCTOR; code[n++] = 1; memset(code + n, 0, 3); n += 3;
  code[n++] = (unsigned char)arity; memset(code + n, 0, 3); n += 3;
  code[n++] = MDK_BC_SWITCH_HEADER; code[n++] = 2; memset(code + n, 0, 3); n += 3;
  code[n++] = MDK_BC_CONST; memset(code + n, 0, 4); n += 4; code[n++] = MDK_BC_RETURN;
  code[n++] = MDK_BC_CONST; code[n++] = 3; memset(code + n, 0, 3); n += 3; code[n++] = MDK_BC_RETURN;
  function(&o, code, n); return o;
}

static object definitions(unsigned mode) {
  object o = {{'M','D','K','B'}, 4, 0, 0, 0, 0, 0, 0, 0, 0};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  name(&o, mode == 8 ? "core" : "m"); byte(&o, 0); word(&o, 0);
  word(&o, 1); numeric(&o, 42);
  word(&o, 4);
  byte(&o, 10); name(&o, mode == 7 ? "other" : mode == 8 ? "core" : "m");
  name(&o, mode == 8 ? "Option" : "T");
  word(&o, mode == 9 ? 0 : mode == 10 ? 65536 : mode == 11 ? 1 : mode == 12 ? 1618 : 17);
  byte(&o, 10); name(&o, "m"); name(&o, mode == 1 ? "Other" : "T");
  word(&o, mode == 2 ? 18 : mode == 11 ? 1 : mode == 12 ? 1618 : 17);
  byte(&o, 4); word(&o, 0); name(&o, "C");
  word(&o, mode == 11 ? 2087894918 : mode == 12 ? 1682827507 : 0); word(&o, 1);
  byte(&o, 4); word(&o, 1); name(&o, mode == 3 ? "D" : "C");
  word(&o, mode == 4 ? 1 : 0); word(&o, mode == 5 ? 2 : 1);
  const unsigned char code[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_RETURN};
  function(&o, code, sizeof(code)); return o;
}

static int builder_projection(void) {
  object o = {{'M','D','K','B'}, 4, 0, 0, 0, 0, 0, 0, 0, 0};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION);
  word(&o, MDK_ABI_VERSION); name(&o, "m"); byte(&o, 0); word(&o, 0); word(&o, 0);
  prefix(&o, "Local", "Token", 0, 3);
  const unsigned char code[] = {
    MDK_BC_LIST_BUILDER_NEW, MDK_BC_FIELD_GET, 0, 0, 0, 0, MDK_BC_RETURN,
  };
  function(&o, code, sizeof(code));
  mdk_vm_fault fault; mdk_vm_result result = {0};
  mdk_vm_program *program = mdk_vm_load(o.b, o.n, &fault);
  if (!program) return 0;
  int ran = mdk_vm_run(program, 0, (mdk_vm_limits){100, 32, 1000}, &result, &fault);
  int rejected = !ran && fault.reason && !strcmp(fault.reason, "invalid field projection");
  mdk_vm_result_destroy(&result); mdk_vm_program_destroy(program);
  if (!rejected) return 0;
  /* A constructor header equal to the builder tag would need type ID 2^31. */
  memset(o.b + o.type_name + 5, 0, 4);
  o.b[o.type_name + 8] = 128;
  return refused(o, "invalid planned type identity");
}

/* A measured size is remembered between collections. The remembered answer
   is the collector's own, for every word of every cell: cells of each small
   size, which share pages, and cells too large to share one. */
static int measured_cells(void) {
  enum { CELLS = 600, SIZES = 9 };
  static const size_t fields[SIZES] = {0, 1, 2, 3, 5, 12, 100, 255, 700};
  static mdk_vm_word zeros[700];
  mdk_vm_word local[4] = {MDK_TUPLE_TAG, 3, 5, 7};
  mdk_vm_word *cells = GC_malloc(CELLS * sizeof(*cells));
  if (!cells) return 0;
  for (size_t i = 0; i < CELLS; ++i)
    if (!(cells[i] = mdk_vm_make_cell(MDK_TUPLE_TAG, fields[i % SIZES], zeros))) return 0;
  for (int round = 0; round < 3; ++round) {
    if (round == 2) GC_gcollect();
    for (size_t i = 0; i < CELLS; ++i) {
      size_t words = GC_size((void *)(uintptr_t)cells[i]) / sizeof(mdk_vm_word);
      if (words < fields[i % SIZES] + 1 || mdk_vm_storage_words(cells[i]) != words ||
          !mdk_vm_heap_cell(cells[i], words) || mdk_vm_heap_cell(cells[i], words + 1) ||
          !mdk_vm_tuple(cells[i], (uint32_t)fields[i % SIZES])) return 0;
      for (size_t at = 1; at < words; ++at) {
        mdk_vm_word inside = cells[i] + (mdk_vm_word)(at * sizeof(mdk_vm_word));
        if (mdk_vm_heap_cell(inside, 1) || mdk_vm_cell(inside, 1) ||
            mdk_vm_storage_words(inside)) return 0;
      }
    }
    if (mdk_vm_cell((mdk_vm_word)(uintptr_t)local, 1) ||
        mdk_vm_storage_words((mdk_vm_word)(uintptr_t)local) ||
        mdk_vm_heap_cell((mdk_vm_word)(uintptr_t)zeros, 1)) return 0;
  }
  GC_reachable_here(cells);
  return 1;
}

int vm_constructor_tests(void) {
  if (!builder_projection() || !measured_cells()) FAIL();
  const struct { const char *type, *name; unsigned ord, arity; mdk_vm_word header; } rows[] = {
    {"Option", "Some", 0, 1, MDK_TAG_SOME}, {"Option", "None", 1, 0, MDK_TAG_NONE},
    {"Result", "Ok", 0, 1, MDK_TAG_OK}, {"Result", "Err", 1, 1, MDK_TAG_ERR},
    {"Ordering", "Lt", 0, 0, MDK_TAG_LT}, {"Ordering", "Eq", 1, 0, MDK_TAG_EQ},
    {"Ordering", "Gt", 2, 0, MDK_TAG_GT},
  };
  for (size_t i = 0; i < sizeof(rows) / sizeof(rows[0]); ++i) {
    if (!run(fixture(rows[i].type, rows[i].name, rows[i].ord, rows[i].arity, 0), rows[i].header, rows[i].arity, 0) ||
        !run(fixture(rows[i].type, rows[i].name, rows[i].ord, rows[i].arity, 1), rows[i].header, rows[i].arity, 1) ||
        (rows[i].arity && !run(fixture(rows[i].type, rows[i].name, rows[i].ord, 1, 2), rows[i].header, 1, 2))) FAIL();
  }
  for (unsigned mode = 0; mode < 3; ++mode) {
    if (!run(fixture("Local", "Value", 0, 1, mode), INT64_C(17) * MDK_TAG_SHIFT, 1, mode)) FAIL();
    if (mode != 2 && !run(fixture("Local", "Empty", 7, 0, mode), INT64_C(17) * MDK_TAG_SHIFT + 7, 0, mode)) FAIL();
  }
  if (!run(definitions(0), 0, 0, 2)) FAIL();
  const struct { unsigned mode; const char *reason; } bad[] = {
    {1, "planned type identity names distinct types"},
    {2, "type has conflicting planned identities"},
    {3, "constructor ordinal has conflicting metadata"},
    {4, "constructor name has conflicting metadata"},
    {5, "constructor name has conflicting metadata"},
    {7, "type definition has a foreign owner"},
    {8, "runtime type cannot be redefined"},
    {9, "invalid planned type identity"}, {10, "invalid planned type identity"},
    {11, "constructor header collides with reserved layout"},
    {12, "constructor header collides with reserved layout"},
  };
  for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); ++i)
    if (!refused(definitions(bad[i].mode), bad[i].reason)) FAIL();
  object checked = fixture("Local", "Value", 0, 1, 4);
  if (!run(checked, INT64_C(17) * MDK_TAG_SHIFT, 1, 4)) FAIL();
  checked.b[checked.code + 19] = 1;
  if (!refused(checked, "source site out of bounds")) FAIL();
  checked.b[checked.code + 14] = MDK_BC_RETURN;
  checked.b[checked.code + 15] = MDK_BC_VARIANT_CHECK;
  checked.b[checked.code + 16] = 1;
  checked.b[checked.code + 19] = 0;
  checked.b[checked.code + 20] = 1;
  checked.b[checked.code + 23] = 0;
  if (!refused(checked, "source site out of bounds")) FAIL();
  object o = fixture("Option", "Some", 0, 1, 0); o.b[o.type_name] = 'X';
  if (!refused(o, "unsupported type identity")) FAIL();
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.ctor_name] = 'X';
  if (!refused(o, "constructor metadata disagrees with runtime ABI")) FAIL();
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.ordinal] = 1;
  if (!refused(o, "constructor metadata disagrees with runtime ABI")) FAIL();
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.arity] = 0;
  if (!refused(o, "constructor metadata disagrees with runtime ABI")) FAIL();
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.type_ref] = 1;
  if (!refused(o, "constructor type reference is invalid")) FAIL();
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.ctor_constant] = 0;
  if (!refused(o, "constructor constant names a non-constructor")) FAIL();
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.count] = 0;
  if (!refused(o, "constructor field count disagrees with metadata")) FAIL();
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.code + 1] = 1;
  if (!refused(o, "constant is not a literal")) FAIL();
  if (!run(switch_fixture(1, 0), 0, 0, 2) || !run(switch_fixture(0, 0), 0, 0, 2)) FAIL();
  /* An `Option` has no cell: `Some None` is one step above the `None` word, it
     is a `Some`, and its payload is the `None` word again. */
  if (!nested_option_gives(0, MDK_NONE_WORD + MDK_OPTION_WORD_STEP, NULL) ||
      !nested_option_gives(1, MDK_NONE_WORD, NULL) ||
      !nested_option_gives(2, 3, NULL) || !nested_option_gives(3, 1, NULL) ||
      !nested_option_gives(4, 0, "payload of a None")) FAIL();
  if (mdk_some(mdk_some(mdk_none())) != MDK_NONE_WORD + 2 * MDK_OPTION_WORD_STEP ||
      mdk_some(85) != 85 || mdk_some(mdk_nil()) != mdk_nil()) FAIL();
  o = switch_fixture(0, 0);
  const unsigned char fallback[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_DUP, MDK_BC_DROP, MDK_BC_DUP, MDK_BC_DROP};
  memcpy(o.b + o.code, fallback, sizeof(fallback));
  if (!run(o, 0, 0, 3)) FAIL();
  o = switch_fixture(1, 1);
  if (!refused(o, "duplicate switch constructor")) FAIL();
  o = switch_fixture(1, 0); o.b[o.count] = 1;
  if (!refused(o, "target is not an instruction start")) FAIL();
  o = switch_fixture(0, 0); o.b[o.count] = 9;
  if (!refused(o, "inconsistent stack height at join")) FAIL();
  return 0;
fail:
  fprintf(stderr, "VM constructor regression failed\n"); return 1;
}
