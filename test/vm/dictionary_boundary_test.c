#include "medaka_abi.h"
#include "medaka_runtime.h"
#include "vm/closure.h"
#include "vm/dictionary.h"
#include "vm/exports.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include "vm/vm.h"
#include <gc.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;
extern long long __mdk_apply(long long, long long, const long long *);

#define NAT "lib::Nat|Int|"   /* supers 1, slots 1, requires 1 */
#define BASE "lib::Base|Int|" /* supers 0, slots 1, requires 0 */
#define VM "test::Vm|U|"      /* the program's own template, same counts as NAT */
/* Keys sharing a djb2 header: EQ_A/EQ_B with equal counts (supers 0, slots 1,
   requires 0); VM2 shares VM's header with different counts (supers 0, slots 1,
   requires 0 against VM's 1, 1, 1). */
#define EQ_A "lib::aB"
#define EQ_B "lib::b!"
#define VM2 "test::WL|U|"

enum { M, SLOT, F0, F1, F2, F3, S0, MK, HELD, MK2, FUNCTIONS };

typedef struct { unsigned char data[1024]; size_t n; } object;
static void byte(object *o, unsigned b) { o->data[o->n++] = (unsigned char)b; }
static void word(object *o, uint32_t x) { for (unsigned i = 0; i < 4; ++i) byte(o, x >> (8 * i)); }
static void text(object *o, const char *s) {
  word(o, (uint32_t)strlen(s)); memcpy(o->data + o->n, s, strlen(s)); o->n += strlen(s);
}
static void function(object *o, const char *name, unsigned args, unsigned slots,
                     const unsigned char *code, size_t n) {
  text(o, name); word(o, args); word(o, slots); word(o, 0); word(o, (uint32_t)n);
  memcpy(o->data + o->n, code, n); o->n += n;
}

#define OP(op, x) op, (x), 0, 0, 0
#define LOAD(x) OP(MDK_BC_LOAD_SLOT, x)

/* References: 0 the template's method, 1 the template, 2-3 core Option's Some, 4 the
   template that shares the first one's header. */
static object program_object(void) {
  object o = {{'M', 'D', 'K', 'B'}, 4};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  text(&o, "test"); byte(&o, 0); word(&o, 0);
  word(&o, 0);
  word(&o, 5);
  byte(&o, 0); word(&o, M);
  byte(&o, 9); text(&o, "test::Vm"); text(&o, VM); word(&o, 1); word(&o, 0); word(&o, 1); word(&o, 1);
  byte(&o, 3); text(&o, "core"); text(&o, "Option");
  byte(&o, 4); word(&o, 2); text(&o, "Some"); word(&o, 0); word(&o, 1);
  byte(&o, 9); text(&o, "test::Vm2"); text(&o, VM2); word(&o, 1); word(&o, 0); word(&o, 0); word(&o, 0);
  word(&o, FUNCTIONS);
  /* m d md v = (super d, requires d, slot 0 of (super d) applied to v, md) */
  const unsigned char m[] = {
    LOAD(0), OP(MDK_BC_FIELD_GET, 0), LOAD(0), OP(MDK_BC_FIELD_GET, 2),
    LOAD(0), OP(MDK_BC_FIELD_GET, 0), OP(MDK_BC_DICT_SLOT, 0),
    LOAD(0), OP(MDK_BC_FIELD_GET, 0), LOAD(2), OP(MDK_BC_CALL_DYNAMIC, 2),
    LOAD(1), OP(MDK_BC_TUPLE, 4), MDK_BC_RETURN};
  const unsigned char slot[] = {
    LOAD(0), OP(MDK_BC_DICT_SLOT, 1), LOAD(0), LOAD(1), OP(MDK_BC_CALL_DYNAMIC, 2), MDK_BC_RETURN};
  const unsigned char f0[] = {LOAD(0), OP(MDK_BC_FIELD_GET, 0), MDK_BC_RETURN};
  const unsigned char f1[] = {LOAD(0), OP(MDK_BC_FIELD_GET, 1), MDK_BC_RETURN};
  const unsigned char f2[] = {LOAD(0), OP(MDK_BC_FIELD_GET, 2), MDK_BC_RETURN};
  const unsigned char f3[] = {LOAD(0), OP(MDK_BC_FIELD_GET, 3), MDK_BC_RETURN};
  const unsigned char s0[] = {LOAD(0), OP(MDK_BC_DICT_SLOT, 0), MDK_BC_RETURN};
  const unsigned char mk[] = {LOAD(0), LOAD(1), OP(MDK_BC_MAKE_DICT, 1), 2, 0, 0, 0, MDK_BC_RETURN};
  const unsigned char mk2[] = {OP(MDK_BC_MAKE_DICT, 4), 0, 0, 0, 0, MDK_BC_RETURN};
  /* held make collect x: the cell from `make x` lives only in slot 3 across `collect x`. */
  const unsigned char held[] = {
    LOAD(0), LOAD(2), OP(MDK_BC_CALL_DYNAMIC, 1), OP(MDK_BC_STORE_SLOT, 3),
    LOAD(1), LOAD(2), OP(MDK_BC_CALL_DYNAMIC, 1), MDK_BC_DROP,
    LOAD(3), OP(MDK_BC_DICT_SLOT, 1), LOAD(3), LOAD(2), OP(MDK_BC_CALL_DYNAMIC, 2),
    LOAD(3), OP(MDK_BC_FIELD_GET, 2), OP(MDK_BC_TUPLE, 2), MDK_BC_RETURN};
  function(&o, "m", 3, 3, m, sizeof(m));
  function(&o, "slot", 2, 2, slot, sizeof(slot));
  function(&o, "f0", 1, 1, f0, sizeof(f0));
  function(&o, "f1", 1, 1, f1, sizeof(f1));
  function(&o, "f2", 1, 1, f2, sizeof(f2));
  function(&o, "f3", 1, 1, f3, sizeof(f3));
  function(&o, "s0", 1, 1, s0, sizeof(s0));
  function(&o, "mk", 2, 2, mk, sizeof(mk));
  function(&o, "held", 3, 4, held, sizeof(held));
  function(&o, "mk2", 0, 0, mk2, sizeof(mk2));
  word(&o, 0); byte(&o, 0);
  return o;
}

static mdk_vm_word tag(long long x) { return x * 2 + 1; }
static long long untag(mdk_vm_word x) { return x >> 1; }
static mdk_vm_word w(const void *p) { return (mdk_vm_word)(uintptr_t)p; }
static mdk_vm_word hash(const char *key) {
  return mdk_vm_dictionary_hash((const unsigned char *)key, strlen(key));
}

static mdk_vm_word seen_nat, seen_base;
static mdk_vm_word nat_vector(mdk_vm_word self, const mdk_vm_word *args) {
  (void)self; seen_nat = args[0]; return tag(untag(args[1]) * 10 + 1);
}
static mdk_vm_word base_vector(mdk_vm_word self, const mdk_vm_word *args) {
  (void)self; seen_base = args[0]; return tag(untag(args[1]) + 1000);
}

static mdk_vm_word nat_slot[3], base_slot[3];
static mdk_vm_word base_const[2], nat_const[4], short_const[2], unknown_const[4], unregistered[4];
static mdk_vm_word eq_a_const[2], eq_b_const[2], ambiguous_const[4];
static mdk_vm_word nat_slots[1], base_slots[1];
/* Heap words the test keeps reachable from static data. */
static mdk_vm_word base_heap, kept[4];
static void **weak;
static int alive_after_collect;

static mdk_vm_word *heap_cell(size_t words) { return mdk_alloc((long long)(words * sizeof(mdk_vm_word))); }
static mdk_vm_word heap_closure(void *vector) {
  mdk_vm_word *cell = heap_cell(3);
  cell[0] = 1; cell[MDK_CLOSURE_CODE_SLOT] = 0; cell[MDK_CLOSURE_VECTOR_SLOT] = w(vector);
  return w(cell);
}
static mdk_vm_word make_vector(mdk_vm_word self, const mdk_vm_word *args) {
  (void)self; (void)args;
  mdk_vm_word *cell = heap_cell(4);
  cell[0] = hash(NAT); cell[1] = w(base_const); cell[2] = w(nat_slot); cell[3] = base_heap;
  weak[0] = cell;
  if (GC_general_register_disappearing_link(&weak[0], cell) != GC_SUCCESS) weak[0] = NULL;
  return w(cell);
}
static mdk_vm_word collect_vector(mdk_vm_word self, const mdk_vm_word *args) {
  (void)self; (void)args;
  GC_gcollect(); GC_gcollect();
  alive_after_collect = weak[0] != NULL;
  return tag(0);
}

static const mdk_vm_limits limits = {4096, 64, 100000};
static const char *last_reason;
static int verbose;

static int call(const mdk_vm_program *p, uint32_t fn, const mdk_vm_word *args, uint32_t n,
                mdk_vm_word *out) {
  mdk_vm_word closure = mdk_vm_closure_new(p, fn, NULL);
  mdk_vm_result result = {0};
  mdk_vm_fault fault = {0};
  GC_gcollect();
  last_reason = NULL;
  if (!closure || !mdk_vm_apply(closure, args, n, limits, &result, &fault)) {
    last_reason = fault.reason;
    return 0;
  }
  *out = result.value;
  mdk_vm_result_destroy(&result);
  return 1;
}

static int refused(const mdk_vm_program *p, uint32_t fn, mdk_vm_word a, mdk_vm_word b,
                   const char *reason, const char *what) {
  mdk_vm_word args[2] = {a, b}, out;
  if (call(p, fn, args, fn == MK || fn == SLOT ? 2 : 1, &out)) {
    fprintf(stderr, "%s: accepted\n", what);
    return 0;
  }
  if (verbose) printf("refused %s: %s\n", what, last_reason ? last_reason : "(none)");
  if (!last_reason || strcmp(last_reason, reason)) {
    fprintf(stderr, "%s: expected \"%s\"\n", what, reason);
    return 0;
  }
  return 1;
}

static int load_refused(const mdk_vm_native_export *rows, size_t count, const char *reason) {
  object o = program_object();
  mdk_vm_fault fault = {0};
  mdk_vm_program *p = mdk_vm_load_with_exports(o.data, o.n, rows, count, &fault);
  if (p) { mdk_vm_program_destroy(p); fprintf(stderr, "load accepted\n"); return 0; }
  if (verbose) printf("load refused: %s\n", fault.reason ? fault.reason : "(none)");
  return fault.reason && !strcmp(fault.reason, reason);
}

#define CHECK(c, name) do { if (!(c)) { fprintf(stderr, "dictionary boundary: %s\n", name); return 1; } } while (0)

int mdk_program_main(int argc, char **argv) {
  verbose = argc > 1 && !strcmp(argv[1], "--verbose");
  CHECK(hash("forge::Forge|Int|") == 3162207554092572226LL, "native hashName agrees");
  weak = GC_malloc_atomic_uncollectable(sizeof(*weak));
  CHECK(weak, "weak slot");
  weak[0] = NULL;
  nat_slot[0] = 2; nat_slot[MDK_CLOSURE_VECTOR_SLOT] = w(nat_vector);
  base_slot[0] = 2; base_slot[MDK_CLOSURE_VECTOR_SLOT] = w(base_vector);
  base_const[0] = hash(BASE); base_const[1] = w(base_slot);
  mdk_vm_word *bh = heap_cell(2);
  bh[0] = hash(BASE); bh[1] = w(base_slot);
  base_heap = w(bh);
  nat_const[0] = hash(NAT); nat_const[1] = w(base_const); nat_const[2] = w(nat_slot);
  nat_const[3] = base_heap;
  memcpy(short_const, nat_const, sizeof(short_const));
  memcpy(unknown_const, nat_const, sizeof(unknown_const)); unknown_const[0] = 77;
  memcpy(unregistered, nat_const, sizeof(unregistered));
  eq_a_const[0] = hash(EQ_A); eq_a_const[1] = w(base_slot);
  eq_b_const[0] = hash(EQ_B); eq_b_const[1] = w(nat_slot);
  memcpy(ambiguous_const, nat_const, sizeof(ambiguous_const)); ambiguous_const[0] = hash(VM);
  nat_slots[0] = w(nat_slot); base_slots[0] = w(base_slot);
  struct mdk_static_cell cells[] = {
    {nat_slot, 3}, {base_slot, 3}, {base_const, 2}, {nat_const, 4}, {short_const, 2},
    {unknown_const, 4},
    {eq_a_const, 2}, {eq_b_const, 2}, {ambiguous_const, 4}};
  mdk_register_static_cells(cells, (long long)(sizeof(cells) / sizeof(cells[0])));

  mdk_vm_native_export rows[] = {
    {"lib", NAT, 0, NULL, 0, NULL, nat_slots, 1, 1, 1},
    {"lib", BASE, 0, NULL, 0, NULL, base_slots, 0, 0, 1},
    {"test", VM, 0, NULL, 0, NULL, nat_slots, 1, 1, 1},
    {"lib", EQ_A, 0, NULL, 0, NULL, base_slots, 0, 0, 1},
    {"lib", EQ_B, 0, NULL, 0, NULL, base_slots, 0, 0, 1},
    {"test", VM2, 0, NULL, 0, NULL, nat_slots, 0, 0, 1},
  };
  object o = program_object();
  mdk_vm_fault fault = {0};
  mdk_vm_program *bare = mdk_vm_load(o.data, o.n, &fault);
  CHECK(bare, fault.reason ? fault.reason : "load without exports");
  mdk_vm_program *p = mdk_vm_load_with_exports(o.data, o.n, rows, 6, &fault);
  CHECK(p, fault.reason ? fault.reason : "load with instance rows");
  mdk_vm_word out, args[3];

  /* (1) A native constant cell read by the VM: slot, super and requires word. */
  args[0] = w(nat_const); args[1] = tag(7);
  CHECK(call(p, SLOT, args, 2, &out) && out == tag(71) && seen_nat == w(nat_const), "const slot");
  CHECK(call(p, F0, args, 1, &out) && out == w(base_const), "const super");
  CHECK(call(p, F2, args, 1, &out) && out == base_heap, "const requires");
  args[0] = w(base_const);
  CHECK(call(p, S0, args, 1, &out) && out == w(base_slot), "slot of a super-free instance");

  /* (2) A native heap cell held only by the VM across a collection. */
  args[0] = heap_closure(make_vector); args[1] = heap_closure(collect_vector); args[2] = tag(4);
  CHECK(call(p, HELD, args, 3, &out), "held heap cell");
  mdk_vm_word *pair = mdk_vm_cell(out, 3);
  CHECK(pair && pair[0] == MDK_TUPLE_TAG && pair[1] == tag(41) && pair[2] == base_heap,
        "held heap cell read after collection");
  CHECK(alive_after_collect, "heap cell kept alive by the VM stack alone");
  GC_unregister_disappearing_link(&weak[0]);

  /* (3) A VM cell built with native witnesses keeps the VM layout path. */
  args[0] = w(base_const); args[1] = base_heap;
  CHECK(call(p, MK, args, 2, &kept[0]) && mdk_vm_dictionary(NULL, kept[0]), "native witnesses");
  GC_gcollect();
  args[0] = kept[0];
  CHECK(call(p, F0, args, 1, &out) && out == w(base_const), "VM cell super");
  CHECK(call(p, F2, args, 1, &out) && out == base_heap, "VM cell requires");

  /* (4) Its slot called from C as compiled code does: [dict, method dict, value]. */
  mdk_vm_word slot = ((mdk_vm_word *)(uintptr_t)kept[0])[2];
  long long call_args[3] = {kept[0], w(nat_const), tag(5)};
  GC_gcollect();
  mdk_vm_word *quad = mdk_vm_cell(__mdk_apply(slot, 3, call_args), 5);
  CHECK(quad && quad[0] == MDK_TUPLE_TAG && quad[1] == w(base_const) && quad[2] == base_heap &&
        quad[3] == tag(1005) && seen_base == w(base_const) && quad[4] == w(nat_const),
        "VM slot reads its super and requires from a native caller");

  /* Shared FIELD_GET still reads tuples, cons cells and constructors first. */
  mdk_vm_word fields[3] = {tag(1), tag(2), tag(3)};
  args[0] = mdk_vm_make_cell(MDK_TUPLE_TAG, 3, fields);
  CHECK(call(p, F1, args, 1, &out) && out == tag(2), "tuple field 1");
  CHECK(call(p, F3, args, 1, &out) == 0, "tuple field past its storage");
  args[0] = mdk_vm_make_cell(MDK_TAG_CONS, 2, fields);
  CHECK(call(p, F1, args, 1, &out) && out == tag(2), "cons tail");
  args[0] = mdk_vm_make_cell(MDK_TAG_SOME, 1, fields);
  CHECK(call(p, F0, args, 1, &out) && out == tag(1), "constructor field");
  CHECK(refused(p, F1, args[0], 0, "invalid field projection", "constructor past its arity"),
        "constructor arity");

  /* (5) Words that are not dictionaries. */
  mdk_vm_word *unknown_heap = heap_cell(4), *short_heap = heap_cell(2);
  memcpy(unknown_heap, unknown_const, sizeof(unknown_const));
  memcpy(short_heap, nat_const, 2 * sizeof(*short_heap));
  kept[1] = w(unknown_heap); kept[2] = w(short_heap);
  struct { mdk_vm_word word; const char *what; } bad[] = {
    {tag(3), "tagged Int"},
    {w(nat_const) + 8, "interior pointer of a static cell"},
    {w(unknown_heap) + 8, "interior pointer of a heap cell"},
    {w(unknown_heap), "heap cell with an unknown header"},
    {w(short_heap), "heap cell shorter than its instance"},
    {w(short_const), "static cell shorter than its instance"},
    {w(unknown_const), "static cell with an unknown header"},
    {w(unregistered), "unregistered static cell"},
  };
  for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); ++i) {
    CHECK(refused(p, SLOT, bad[i].word, tag(1), "invalid dictionary method slot", bad[i].what) &&
          refused(p, F0, bad[i].word, 0, "invalid field projection", bad[i].what) &&
          refused(p, MK, bad[i].word, base_heap, "invalid dictionary witness", bad[i].what),
          bad[i].what);
  }
  CHECK(refused(p, F1, w(nat_const), 0, "invalid field projection", "slot index as projection") &&
        refused(p, F3, w(nat_const), 0, "invalid field projection", "index past the instance") &&
        refused(p, S0, w(nat_const), 0, "invalid dictionary method slot", "projection index as slot"),
        "index ranges");
  CHECK(refused(bare, SLOT, w(nat_const), tag(1), "invalid dictionary method slot", "no exports: slot") &&
        refused(bare, F0, w(nat_const), 0, "invalid field projection", "no exports: field") &&
        refused(bare, MK, w(base_const), base_heap, "invalid dictionary witness", "no exports: witness"),
        "a program without instance rows knows no native instance");

  /* Two keys with one header and equal counts merge: a native cell of either is read. */
  CHECK(hash(EQ_A) == hash(EQ_B), "djb2 collision fixture");
  args[0] = w(eq_a_const);
  CHECK(call(p, S0, args, 1, &out) && out == w(base_slot), "merged header, first key");
  args[0] = w(eq_b_const);
  CHECK(call(p, S0, args, 1, &out) && out == w(nat_slot), "merged header, second key");
  CHECK(refused(p, F0, w(eq_a_const), 0, "invalid field projection", "merged header has no super"),
        "merged header ranges");

  /* One header, differing counts: the load succeeds even when the second key arrives as a
     template and as a row (VM, then VM2's row and template), VM cells of both keys work, and a
     native cell with that header is refused whatever its size. */
  CHECK(hash(VM) == hash(VM2), "djb2 collision fixture for templates");
  CHECK(call(p, MK2, args, 0, &kept[3]) && mdk_vm_dictionary(NULL, kept[3]), "second key's VM cell");
  args[0] = kept[3];
  CHECK(call(p, S0, args, 1, &out), "second key's VM cell slot");
  args[0] = w(base_const); args[1] = base_heap;
  CHECK(call(p, MK, args, 2, &out) && mdk_vm_dictionary(NULL, out), "first key's VM cell");
  CHECK(refused(p, SLOT, w(ambiguous_const), tag(1), "invalid dictionary method slot", "ambiguous header: slot") &&
        refused(p, F0, w(ambiguous_const), 0, "invalid field projection", "ambiguous header: field") &&
        refused(p, MK, w(ambiguous_const), base_heap, "invalid dictionary witness", "ambiguous header: witness"),
        "native cell with an ambiguous header");

  /* One key with two shapes is still a load refusal. */
  mdk_vm_native_export reshaped[] = {{"test", VM, 0, NULL, 0, NULL, nat_slots, 0, 0, 1}};
  CHECK(load_refused(reshaped, 1, "dictionary instance counts disagree"), "count disagreement");
  /* The same key twice stays refused when its second shape equals the first key's: a key is
     compared with its own earlier occurrence, not with the kept entry. */
  mdk_vm_native_export converse[] = {
    {"test", VM, 0, NULL, 0, NULL, nat_slots, 1, 1, 1},
    {"test", VM2, 0, NULL, 0, NULL, nat_slots, 1, 1, 1}};
  CHECK(load_refused(converse, 2, "dictionary instance counts disagree"),
        "count disagreement across a header");

  mdk_vm_program_destroy(p);
  mdk_vm_program_destroy(bare);
  puts("dictionary boundary passed");
  return 0;
}
