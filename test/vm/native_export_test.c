#include "vm/exports.h"
#include "vm/value.h"
#include "vm/closure.h"
#include <gc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;
static unsigned long additions, makers, bounces, nested_calls;
static int initialization_guards;
static mdk_vm_program *other_owner;
extern long long __mdk_apply(long long, long long, const long long *);
static void value(mdk_vm_native_result *out, mdk_vm_word word) {
  *out = (mdk_vm_native_result){.kind = MDK_VM_NATIVE_VALUE, .value = word};
}
static mdk_vm_word ordinary_add(mdk_vm_word self, const mdk_vm_word *args) {
  (void)self;
  return args[0] + 2;
}
static mdk_vm_word ordinary_identity(mdk_vm_word self, const mdk_vm_word *args) {
  (void)self; return args[0];
}
static void add(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)self; ++additions; value(out, args[0] + 2);
}
static void sum(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  mdk_vm_word *cell = mdk_vm_cell(self, MDK_VM_NATIVE_CAPTURE_START + 1);
  value(out, args[0] + cell[MDK_VM_NATIVE_CAPTURE_START] - 1);
}
static void maker(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  ++makers;
  const mdk_vm_program *program; uint32_t arity; mdk_vm_native_fn entry;
  if (!mdk_vm_native_target(self, &program, &arity, &entry)) return;
  value(out, mdk_vm_native_new(program, 1, sum, 1, args));
  GC_gcollect();
}
static void bounce(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)self; ++bounces;
  mdk_vm_native_transfer(out, args[0], 1, args + 1);
}
static mdk_vm_word program_bridge(const mdk_vm_program *program) {
  for (uint32_t i = 0; i < program->reference_count; ++i) {
    const mdk_vm_program *owner;
    uint32_t arity;
    mdk_vm_native_fn entry;
    if (program->references[i].kind == 1 &&
        mdk_vm_native_target(program->references[i].native, &owner, &arity, &entry))
      return program->references[i].native;
  }
  return 0;
}
static void nested(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  ++nested_calls;
  const mdk_vm_program *program; uint32_t arity; mdk_vm_native_fn entry;
  if (!mdk_vm_native_target(self, &program, &arity, &entry) ||
      program->init_state != MDK_VM_INITIALIZING) return;
  mdk_vm_result probe = {0}; mdk_vm_fault fault;
  mdk_vm_limits budget = {4096, 64, 1000};
  mdk_vm_word foreign = program_bridge(other_owner);
  if (!foreign) return;
  other_owner->init_state = MDK_VM_INITIALIZING;
  int entered = mdk_vm_apply(foreign, NULL, 0, budget, &probe, &fault);
  other_owner->init_state = MDK_VM_LOADED;
  mdk_vm_result_destroy(&probe);
  if (entered || !fault.reason || strcmp(fault.reason, "VM program is not initialized")) return;
  mdk_vm_word initializer = mdk_vm_closure_new(program, program->initializer, NULL);
  if (mdk_vm_apply(initializer, NULL, 0, budget, &probe, &fault) ||
      !fault.reason || strcmp(fault.reason, "initializer is not a public entry")) {
    mdk_vm_result_destroy(&probe); return;
  }
  mdk_vm_global *written = NULL;
  for (uint32_t i = 0; i < program->reference_count; ++i)
    if (program->references[i].global && program->references[i].global->written) {
      written = program->references[i].global; break;
    }
  if (!written) { fprintf(stderr, "no initialized global for callback control\n"); return; }
  written->written = 0;
  int ok = mdk_vm_apply(args[0], args + 1, 1, budget, &probe, &fault);
  written->written = 1;
  mdk_vm_result_destroy(&probe);
  if (ok || !fault.reason || strcmp(fault.reason, "global read before initialization")) {
    fprintf(stderr, "uninitialized callback control: %d %s\n", ok, fault.reason ? fault.reason : "no fault"); return;
  }
  initialization_guards = 1;
  value(out, __mdk_apply(args[0], 1, args + 1) + 2);
}
static void wrong_module(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)self; (void)args; value(out, 999);
}
static int rejected(const void *bytes, size_t length, const mdk_vm_native_export *exports,
                     size_t count, const char *expected) {
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load_with_exports(bytes, length, exports, count, &fault);
  if (program) { mdk_vm_program_destroy(program); return 0; }
  return fault.reason && !strcmp(fault.reason, expected);
}

/* The refusal starts with `head` and names the row the object asked for as `module.name`. */
static int rejected_naming(const void *bytes, size_t length, const mdk_vm_native_export *exports,
                           size_t count, const char *head, const char *row) {
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load_with_exports(bytes, length, exports, count, &fault);
  if (program) { mdk_vm_program_destroy(program); return 0; }
  return fault.reason && !strncmp(fault.reason, head, strlen(head)) &&
         !strcmp(fault.reason + strlen(head), row);
}
/* More exact entries than filter bits force collisions. Each closure still
   selects its own adapter, including the slots with no adapter at all. */
static int distinct_slot_adapters(void) {
  enum { count = 514 };
  mdk_vm_word slots[count];
  mdk_vm_native_fn entries[count];
  for (size_t i = 0; i < count; ++i) {
    mdk_vm_word *cell = GC_malloc(MDK_CLOSURE_CAPTURE_START * sizeof(*cell));
    if (!cell) return 0;
    cell[0] = 1;
    cell[MDK_CLOSURE_CODE_SLOT] = (mdk_vm_word)(uintptr_t)ordinary_add;
    cell[MDK_CLOSURE_VECTOR_SLOT] = (mdk_vm_word)(uintptr_t)ordinary_add;
    slots[i] = (mdk_vm_word)(uintptr_t)cell;
    entries[i] = i % 4 ? add : wrong_module;
    if (i % 2) entries[i] = NULL;
  }
  const mdk_vm_native_export row = {
    .module = "instance", .name = "distinct", .slots = slots,
    .slot_entries = entries, .slot_count = count
  };
  mdk_vm_export_index index;
  if (mdk_vm_exports_init(&index, &row, 1)) return 0;
  int ok = 1;
  for (size_t i = 0; i < count; ++i)
    if (mdk_vm_export_adapter(index.adapters, slots[i]) != entries[i]) ok = 0;
  mdk_vm_exports_destroy(&index);
  return ok;
}
#define CHECK(c, name) do { if (!(c)) { fprintf(stderr, "%s\n", name); return 1; } } while (0)
int mdk_program_main(int argc, char **argv) {
  if (argc != 7) return 64;
  CHECK(distinct_slot_adapters(), "distinct slot adapters");
  FILE *file = fopen(argv[1], "rb");
  CHECK(file && !fseek(file, 0, SEEK_END), "open");
  long length = ftell(file);
  CHECK(length >= 0 && !fseek(file, 0, SEEK_SET), "length");
  unsigned char *bytes = malloc((size_t)length + 1);
  CHECK(bytes && fread(bytes, 1, (size_t)length, file) == (size_t)length, "read");
  fclose(file);
  mdk_vm_native_export exports[] = {
    {"sample", argv[5], 2, bounce}, {"sample", argv[4], 1, maker},
    { "sample", argv[6], 2, nested },
    {"unrelated", argv[3], 1, wrong_module}, {"sample", argv[3], 1, add}
  };
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(bytes, (size_t)length, &fault);
  CHECK(!program && !strcmp(fault.reason, "unsupported reference kind"), "default loader remains closed");
  CHECK(rejected_naming(bytes, length, NULL, 0, "unresolved native function: sample.", argv[3]), "missing exports");
  CHECK(rejected(bytes, length, NULL, 1, "invalid native export table"), "invalid table");
  static mdk_vm_native_export bad[7]; memcpy(bad, exports, sizeof(exports));
  bad[5] = bad[0]; bad[5].arity = 3;
  CHECK(rejected(bytes, length, bad, 6, "duplicate native export identity"), "duplicate identity");
  bad[0].arity = 3;
  CHECK(rejected(bytes, length, bad, 5, "native export arity mismatch"), "wrong arity");
  memcpy(bad, exports, sizeof(exports)); bad[0].entry = NULL;
  CHECK(rejected(bytes, length, bad, 5, "invalid native export"), "null entry");
  memcpy(bad, exports, sizeof(exports)); bad[0].module = "foreign";
  CHECK(rejected_naming(bytes, length, bad, 5, "unresolved native function: sample.", argv[5]), "qualified owner");
  CHECK(!additions && !makers && !bounces, "loading must not execute exports");
  mdk_vm_word *ordinary = GC_malloc(MDK_CLOSURE_CAPTURE_START * sizeof(*ordinary));
  CHECK(ordinary, "ordinary closure allocation");
  ordinary[0] = 1;
  ordinary[MDK_CLOSURE_CODE_SLOT] = 0;
  ordinary[MDK_CLOSURE_VECTOR_SLOT] = (mdk_vm_word)(uintptr_t)ordinary_add;
  exports[4].closure = (mdk_vm_word)(uintptr_t)ordinary;
  memcpy(bad, exports, sizeof(exports));
  bad[5] = bad[4];
  bad[5].module = "alias";
  bad[5].entry = wrong_module;
  CHECK(rejected(bytes, length, bad, 6, "conflicting native closure adapters"), "ambiguous adapter");
  bad[5].entry = add;
  const mdk_vm_word slots[] = {exports[4].closure, 1};
  const mdk_vm_native_fn ambiguous_slots[] = {wrong_module, NULL};
  const mdk_vm_native_fn nonclosure_slots[] = {NULL, add};
  const mdk_vm_native_fn same_slots[] = {add, NULL};
  bad[6] = (mdk_vm_native_export){
    .module = "instance", .name = "alias", .slots = slots, .slot_count = 2,
    .slot_entries = ambiguous_slots
  };
  CHECK(rejected(bytes, length, bad, 7, "conflicting native closure adapters"), "ambiguous slot adapter");
  bad[6].slot_entries = nonclosure_slots;
  CHECK(rejected(bytes, length, bad, 7, "native slot adapter requires an ordinary closure"), "invalid slot closure");
  bad[6].slot_entries = same_slots;
  /* The exact closure's adapter wins. Other environments with the same code
     use this image's raw entry; a second export table has no such mapping. */
  const mdk_vm_word code = (mdk_vm_word)(uintptr_t)ordinary_add;
  const mdk_vm_lifted_adapter lifted[] = {{code, ordinary[MDK_CLOSURE_VECTOR_SLOT], 1, wrong_module}};
  ordinary[MDK_CLOSURE_CODE_SLOT] = code;
  mdk_vm_word *sibling = GC_malloc((MDK_CLOSURE_CAPTURE_START + 1) * sizeof(*sibling));
  CHECK(sibling, "sibling closure allocation");
  memcpy(sibling, ordinary, MDK_CLOSURE_CAPTURE_START * sizeof(*sibling));
  sibling[MDK_CLOSURE_CAPTURE_START] = 77;
  mdk_vm_word sibling_word = (mdk_vm_word)(uintptr_t)sibling;
  /* The imported name has no raw entry of its own. Its alias supplies the
     exact adapter, which must win over the lifted code mapping. */
  bad[4].entry = NULL;
  mdk_register_closure_adapters(bad, lifted, 1);
  program = mdk_vm_load_with_exports(bytes, length, bad, 7, &fault);
  CHECK(program && program->adapters, "two names with the same adapter");
  memset(bad, 0, sizeof(bad));
  GC_gcollect();
  CHECK(mdk_vm_export_adapter(program->adapters, exports[4].closure) == add, "retained adapter");
  mdk_vm_native_result ordinary_result = {0};
  mdk_vm_word argument = 39;
  mdk_vm_native_closure_call(exports[4].closure, &argument, &ordinary_result);
  CHECK(ordinary_result.kind == MDK_VM_NATIVE_VALUE && ordinary_result.value == 41 && !additions,
        "public vector returns a language value independently of the VM adapter");
  other_owner = mdk_vm_load_with_exports(bytes, length, exports, 5, &fault);
  free(bytes);
  CHECK(program && other_owner, "load with exports");
  CHECK(mdk_vm_export_adapter(program->adapters, sibling_word) == wrong_module, "shared lifted code");
  CHECK(!mdk_vm_export_adapter(other_owner->adapters, sibling_word), "separate image");
  sibling[0] = 2;
  CHECK(!mdk_vm_export_adapter(program->adapters, sibling_word), "different arity");
  sibling[0] = 1;
  sibling[MDK_CLOSURE_VECTOR_SLOT] = (mdk_vm_word)(uintptr_t)ordinary_identity;
  CHECK(!mdk_vm_export_adapter(program->adapters, sibling_word), "different vector");
  GC_reachable_here(sibling);
  mdk_vm_word pending = program_bridge(program);
  mdk_vm_result premature = {0};
  CHECK(pending && !mdk_vm_apply(pending, NULL, 0, (mdk_vm_limits){4096,64,100}, &premature, &fault)
    && fault.reason && !strcmp(fault.reason, "VM program is not initialized"), "external call before initialization");
  mdk_vm_limits limits = {4096, 64, 40000000};
  mdk_vm_result out = {0};
  if (!mdk_vm_initialize(program, limits, &fault)) {
    fprintf(stderr, "initialize: %s\n", fault.reason); return 1;
  }
  if (!mdk_vm_run(program, (uint32_t)strtoul(argv[2], NULL, 10), limits, &out, &fault)) {
    fprintf(stderr, "execute: %s\n", fault.reason); return 1;
  }
  mdk_vm_program_destroy(program);
  GC_gcollect();
  mdk_vm_word *tuple = mdk_vm_cell(out.value, 8);
  CHECK(tuple && tuple[0] == MDK_TUPLE_TAG && tuple[1] == 43 && tuple[2] == 85 &&
    tuple[3] == 25 && tuple[4] == 1 && tuple[5] == 7 && tuple[6] == 83 && tuple[7] == 23, "native export results");
  CHECK(additions == 4 && makers == 2 && bounces == 1000001 && nested_calls == 1 && initialization_guards, "export call counts");
  CHECK(out.peak_frames < 8 && out.peak_words < 100, "native tail export space");
  mdk_vm_result_destroy(&out);
  mdk_vm_program_destroy(other_owner);
  other_owner = NULL;
  puts("native VM exports passed");
  return 0;
}
