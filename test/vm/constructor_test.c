#include "medaka_abi.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include "vm/vm.h"
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { unsigned char b[256]; size_t n, type_name, ctor_name, type_ref, ordinal, arity, ctor_constant, code, count; } object;
static void byte(object *o, unsigned x) { o->b[o->n++] = (unsigned char)x; }
static void word(object *o, unsigned x) { for (unsigned i = 0; i < 4; ++i) byte(o, x >> (8 * i)); }
static void name(object *o, const char *s) { size_t n = strlen(s); word(o, (unsigned)n); memcpy(o->b + o->n, s, n); o->n += n; }
static void numeric(object *o, unsigned x) { byte(o, 0); byte(o, 0); word(o, x); word(o, 0); }
static void prefix(object *o, const char *type, const char *ctor, unsigned ordinal, unsigned arity) {
  word(o, 2); byte(o, 3); name(o, "core"); o->type_name = o->n + 4; name(o, type);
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
  word(&o, 2); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION); name(&o, "m");
  word(&o, 2); numeric(&o, 42); byte(&o, 5); o.ctor_constant = o.n; word(&o, 1);
  prefix(&o, type, ctor, ordinal, arity);
  unsigned char code[32]; size_t n = 0;
  if (arity) { code[n++] = MDK_BC_CONST; memset(code + n, 0, 4); n += 4; }
  code[n++] = MDK_BC_CONSTRUCTOR; code[n++] = 1; memset(code + n, 0, 3); n += 3;
  code[n++] = (unsigned char)arity; memset(code + n, 0, 3); n += 3;
  if (mode == 1) { code[n++] = MDK_BC_TEST_TAG; code[n++] = 1; memset(code + n, 0, 3); n += 3; }
  if (mode == 2) { code[n++] = MDK_BC_FIELD_GET; memset(code + n, 0, 4); n += 4; }
  code[n++] = MDK_BC_RETURN;
  function(&o, code, n); o.count = o.code + (arity ? 10 : 5); return o;
}
static int refused(object o, const char *reason) {
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(o.b, o.n, &fault);
  if (p) { mdk_vm_program_destroy(p); return 0; }
  return fault.reason && !strcmp(fault.reason, reason);
}
static int run(object o, mdk_vm_word expected_header, unsigned arity, unsigned mode) {
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(o.b, o.n, &fault); mdk_vm_result result = {0};
  if (!p) return 0;
  int ok = mdk_vm_initialize(p, (mdk_vm_limits){100, 32, 1000}, &fault) &&
      mdk_vm_run(p, 0, (mdk_vm_limits){100, 32, 1000}, &result, &fault);
  if (ok && mode == 1) ok = result.value == 3;
  else if (ok && mode == 2) ok = result.value == 85;
  else if (ok && mode == 3) ok = result.value == 15;
  else if (ok && arity) {
    mdk_vm_word *cell = mdk_vm_cell(result.value, 2);
    ok = cell && cell[0] == expected_header && cell[1] == 85;
  } else if (ok) ok = result.value == expected_header * 2 + 1;
  mdk_vm_result_destroy(&result); mdk_vm_program_destroy(p); return ok;
}

static object switch_fixture(unsigned arity, int duplicate) {
  object o = {{'M','D','K','B'}, 4, 0, 0, 0, 0, 0, 0, 0, 0};
  word(&o, 2); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION); name(&o, "m");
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

int vm_constructor_tests(void) {
  const struct { const char *type, *name; unsigned ord, arity; mdk_vm_word header; } rows[] = {
    {"Option", "Some", 0, 1, MDK_TAG_SOME}, {"Option", "None", 1, 0, MDK_TAG_NONE},
    {"Result", "Ok", 0, 1, MDK_TAG_OK}, {"Result", "Err", 1, 1, MDK_TAG_ERR},
    {"Ordering", "Lt", 0, 0, MDK_TAG_LT}, {"Ordering", "Eq", 1, 0, MDK_TAG_EQ},
    {"Ordering", "Gt", 2, 0, MDK_TAG_GT},
  };
  for (size_t i = 0; i < sizeof(rows) / sizeof(rows[0]); ++i) {
    if (!run(fixture(rows[i].type, rows[i].name, rows[i].ord, rows[i].arity, 0), rows[i].header, rows[i].arity, 0) ||
        !run(fixture(rows[i].type, rows[i].name, rows[i].ord, rows[i].arity, 1), rows[i].header, rows[i].arity, 1) ||
        (rows[i].arity && !run(fixture(rows[i].type, rows[i].name, rows[i].ord, 1, 2), rows[i].header, 1, 2))) goto fail;
  }
  object o = fixture("Option", "Some", 0, 1, 0); o.b[o.type_name] = 'X';
  if (!refused(o, "unsupported type identity")) goto fail;
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.ctor_name] = 'X';
  if (!refused(o, "constructor metadata disagrees with runtime ABI")) goto fail;
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.ordinal] = 1;
  if (!refused(o, "constructor metadata disagrees with runtime ABI")) goto fail;
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.arity] = 0;
  if (!refused(o, "constructor metadata disagrees with runtime ABI")) goto fail;
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.type_ref] = 1;
  if (!refused(o, "constructor type reference is invalid")) goto fail;
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.ctor_constant] = 0;
  if (!refused(o, "constructor constant names a non-constructor")) goto fail;
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.count] = 0;
  if (!refused(o, "constructor field count disagrees with metadata")) goto fail;
  o = fixture("Option", "Some", 0, 1, 0); o.b[o.code + 1] = 1;
  if (!refused(o, "constant is not a literal")) goto fail;
  if (!run(switch_fixture(1, 0), 0, 0, 2) || !run(switch_fixture(0, 0), 0, 0, 2)) goto fail;
  o = switch_fixture(0, 0);
  const unsigned char fallback[] = {MDK_BC_CONST, 0, 0, 0, 0, MDK_BC_DUP, MDK_BC_DROP, MDK_BC_DUP, MDK_BC_DROP};
  memcpy(o.b + o.code, fallback, sizeof(fallback));
  if (!run(o, 0, 0, 3)) goto fail;
  o = switch_fixture(1, 1);
  if (!refused(o, "duplicate switch constructor")) goto fail;
  o = switch_fixture(1, 0); o.b[o.count] = 1;
  if (!refused(o, "target is not an instruction start")) goto fail;
  o = switch_fixture(0, 0); o.b[o.count] = 9;
  if (!refused(o, "inconsistent stack height at join")) goto fail;
  return 0;
fail:
  fprintf(stderr, "VM constructor regression failed\n"); return 1;
}
