#ifndef GC_THREADS
#define GC_THREADS
#endif
#include "fail.h"
#include "medaka_abi.h"
#include "vm/budget.h"
#include "vm/closure.h"
#include "vm/leaf.h"
#include "vm/object.h"
#include "vm/opcodes.h"
#include "vm/vm.h"
#include <gc.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern mdk_vm_word __mdk_apply(mdk_vm_word, mdk_vm_word, const mdk_vm_word *);

typedef struct { unsigned char data[1024]; size_t n; } object;
static void byte(object *o, unsigned x) { o->data[o->n++] = (unsigned char)x; }
static void word(object *o, uint32_t v) { for (unsigned i = 0; i < 4; ++i) byte(o, v >> (8 * i)); }
static void op(object *o, unsigned opcode) { byte(o, opcode); }
static void op1(object *o, unsigned opcode, uint32_t a) { byte(o, opcode); word(o, a); }
static void op2(object *o, unsigned opcode, uint32_t a, uint32_t b) { op1(o, opcode, a); word(o, b); }
static size_t open_function(object *o, char name, unsigned arity, unsigned slots) {
  word(o, 1); byte(o, (unsigned char)name); word(o, arity); word(o, slots); word(o, 0); word(o, 0);
  return o->n;
}
static void patch(object *o, size_t at, uint32_t v) {
  for (unsigned i = 0; i < 4; ++i) o->data[at + i] = (unsigned char)(v >> (8 * i));
}
static void close_function(object *o, size_t start) { patch(o, start - 4, (uint32_t)(o->n - start)); }

enum { ENTRY, BRANCHING, DIVIDING, COUNTDOWN, STOPPING, FUNCTIONS };

/* entry loop callback x = loop callback x
   branching x         = if x < 7 then x * 3 else (x, x).0 - 3
   dividing x          = 3 / (x - 5)
   countdown x         = if x < 1 then x else countdown (x - 1)
   stopping x          = 7 + (let y = counted x in if y < 1 then y else countdown (y - 1)) */
static object make_object(void) {
  object o = {{'M', 'D', 'K', 'B'}, 4};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  word(&o, 1); byte(&o, 'm'); byte(&o, 0); word(&o, 0);
  const uint32_t constants[] = {7, 3, 5, 1};
  word(&o, 4);
  for (int i = 0; i < 4; ++i) { byte(&o, 0); byte(&o, 0); word(&o, constants[i]); word(&o, 0); }
  word(&o, 2); byte(&o, 0); word(&o, COUNTDOWN);
  /* `counted` takes the place of this total extern once the program is loaded. */
  static const char total[] = "stringReverse";
  byte(&o, 2); word(&o, sizeof(total) - 1);
  for (size_t i = 0; i + 1 < sizeof(total); ++i) byte(&o, (unsigned char)total[i]);
  word(&o, FUNCTIONS);
  size_t f = open_function(&o, 'e', 3, 3);
  for (uint32_t i = 0; i < 3; ++i) op1(&o, MDK_BC_LOAD_SLOT, i);
  op1(&o, MDK_BC_CALL_DYNAMIC, 2); op(&o, MDK_BC_RETURN);
  close_function(&o, f);

  f = open_function(&o, 'b', 1, 2);
  op1(&o, MDK_BC_LOAD_SLOT, 0); op1(&o, MDK_BC_CONST, 0); op1(&o, MDK_BC_LT, MDK_BC_KIND_INT);
  size_t branch = o.n; op1(&o, MDK_BC_BRANCH_FALSE, 0);
  op1(&o, MDK_BC_LOAD_SLOT, 0); op1(&o, MDK_BC_CONST, 1);
  op2(&o, MDK_BC_MUL_CHECKED, MDK_BC_KIND_INT, 0); op(&o, MDK_BC_RETURN);
  patch(&o, branch + 1, (uint32_t)(o.n - f));
  op1(&o, MDK_BC_LOAD_SLOT, 0); op1(&o, MDK_BC_LOAD_SLOT, 0); op1(&o, MDK_BC_TUPLE, 2);
  op1(&o, MDK_BC_STORE_SLOT, 1); op1(&o, MDK_BC_LOAD_SLOT, 1); op1(&o, MDK_BC_FIELD_GET, 0);
  op1(&o, MDK_BC_CONST, 1); op2(&o, MDK_BC_SUB_CHECKED, MDK_BC_KIND_INT, 0); op(&o, MDK_BC_RETURN);
  close_function(&o, f);

  f = open_function(&o, 'd', 1, 1);
  op1(&o, MDK_BC_CONST, 1); op1(&o, MDK_BC_LOAD_SLOT, 0); op1(&o, MDK_BC_CONST, 2);
  op2(&o, MDK_BC_SUB_CHECKED, MDK_BC_KIND_INT, 0);
  op2(&o, MDK_BC_DIV_CHECKED, MDK_BC_KIND_INT, 0); op(&o, MDK_BC_RETURN);
  close_function(&o, f);

  f = open_function(&o, 'c', 1, 1);
  op1(&o, MDK_BC_LOAD_SLOT, 0); op1(&o, MDK_BC_CONST, 3); op1(&o, MDK_BC_LT, MDK_BC_KIND_INT);
  branch = o.n; op1(&o, MDK_BC_BRANCH_FALSE, 0);
  op1(&o, MDK_BC_LOAD_SLOT, 0); op(&o, MDK_BC_RETURN);
  patch(&o, branch + 1, (uint32_t)(o.n - f));
  op1(&o, MDK_BC_LOAD_SLOT, 0); op1(&o, MDK_BC_CONST, 3);
  op2(&o, MDK_BC_SUB_CHECKED, MDK_BC_KIND_INT, 0);
  op2(&o, MDK_BC_CALL_EXACT, 0, 1); op(&o, MDK_BC_RETURN);
  close_function(&o, f);

  f = open_function(&o, 's', 1, 2);
  op1(&o, MDK_BC_CONST, 0); op1(&o, MDK_BC_LOAD_SLOT, 0);
  op2(&o, MDK_BC_EXTERN_CALL, 1, 1); word(&o, 0); op1(&o, MDK_BC_STORE_SLOT, 1);
  op1(&o, MDK_BC_LOAD_SLOT, 1); op1(&o, MDK_BC_CONST, 3); op1(&o, MDK_BC_LT, MDK_BC_KIND_INT);
  branch = o.n; op1(&o, MDK_BC_BRANCH_FALSE, 0);
  op1(&o, MDK_BC_LOAD_SLOT, 1);
  op2(&o, MDK_BC_ADD_CHECKED, MDK_BC_KIND_INT, 0); op(&o, MDK_BC_RETURN);
  patch(&o, branch + 1, (uint32_t)(o.n - f));
  op1(&o, MDK_BC_LOAD_SLOT, 1); op1(&o, MDK_BC_CONST, 3);
  op2(&o, MDK_BC_SUB_CHECKED, MDK_BC_KIND_INT, 0);
  op2(&o, MDK_BC_CALL_EXACT, 0, 1);
  op2(&o, MDK_BC_ADD_CHECKED, MDK_BC_KIND_INT, 0); op(&o, MDK_BC_RETURN);
  close_function(&o, f);
  word(&o, 1); byte(&o, 0); byte(&o, 0);
  return o;
}

static mdk_vm_word tagged(long long n) { return n * 2 + 1; }

/* A library loop: the sum of the callback over x, x - 1, x - 2. `interrupt`
   asks for a stop after the first element. */
static int interrupt;
static mdk_vm_word loop(mdk_vm_word self, const mdk_vm_word *arguments) {
  (void)self;
  mdk_vm_word callback = arguments[0], sum = 0;
  for (int i = 0; i < 3; ++i) {
    mdk_vm_word x = arguments[1] - 2 * i;
    sum += __mdk_apply(callback, 1, &x) >> 1;
    if (interrupt && !i) raise(SIGINT);
  }
  return tagged(sum);
}

static mdk_vm_word native_loop(void) {
  mdk_vm_word *cell = GC_malloc((MDK_CLOSURE_CAPTURE_START + 1) * sizeof(*cell));
  cell[0] = 2;
  cell[MDK_CLOSURE_VECTOR_SLOT] = (mdk_vm_word)(uintptr_t)loop;
  return (mdk_vm_word)(uintptr_t)cell;
}

typedef struct {
  int ok, aborted, stack_limit;
  mdk_vm_word value;
  size_t words, frames;
  uint64_t steps;
  uint32_t function;
  size_t offset;
  char reason[160];
} outcome;

static outcome run(mdk_vm_program *program, uint32_t callback, long long x, mdk_vm_limits limits) {
  static outcome out;
  static struct mdk_recover_scope recover;
  memset(&out, 0, sizeof(out));
  const mdk_vm_word arguments[] = {native_loop(), mdk_vm_closure_new(program, callback, NULL), tagged(x)};
  mdk_recover_enter(&recover);
  recover.unwind_to = mdk_vm_budget_checkpoint();
  recover.unwind = mdk_vm_budget_abandon;
  if (setjmp(recover.resume)) {
    out.aborted = 1;
    snprintf(out.reason, sizeof(out.reason), "%s", recover.text);
  } else {
    mdk_vm_result result = {0};
    mdk_vm_fault fault = {0};
    out.ok = mdk_vm_apply(mdk_vm_closure_new(program, ENTRY, NULL), arguments, 3, limits, &result, &fault);
    if (out.ok) {
      out.value = result.value; out.steps = result.steps;
      out.words = result.peak_words; out.frames = result.peak_frames;
    } else {
      out.function = fault.function; out.offset = fault.offset; out.stack_limit = fault.stack_limit;
      snprintf(out.reason, sizeof(out.reason), "%s", fault.reason);
    }
    mdk_vm_result_destroy(&result);
  }
  mdk_recover_leave(&recover);
  return out;
}

static int same(outcome a, outcome b) {
  return a.ok == b.ok && a.aborted == b.aborted && a.stack_limit == b.stack_limit && a.value == b.value &&
    a.words == b.words && a.frames == b.frames && a.steps == b.steps && a.function == b.function &&
    a.offset == b.offset && !strcmp(a.reason, b.reason);
}

/* A leaf callback under every limit, and as an ordinary execution under the
   same ones: neither the answer nor the point of a stop tells them apart. */
static int leaf_equals_execution(mdk_vm_program *program, uint32_t callback, long long x) {
  uint16_t words = program->functions[callback].leaf_words;
  if (!words) return 0;
  const mdk_vm_limits enough = {100, 20, 0};
  outcome full = run(program, callback, x, enough);
  size_t most_words = full.ok ? full.words + 2 : 20, most_steps = full.ok ? (size_t)full.steps + 2 : 40;
  int ok = 1;
  for (size_t kind = 0; ok && kind < 3; ++kind)
    for (size_t n = 1; ok && n <= (kind == 0 ? most_words : kind == 1 ? 4 : most_steps); ++n) {
      mdk_vm_limits limits = enough;
      if (kind == 0) limits.words = n;
      if (kind == 1) limits.frames = n;
      if (kind == 2) limits.steps = n;
      outcome leaf = run(program, callback, x, limits);
      program->functions[callback].leaf_misses = 0;
      program->functions[callback].leaf_words = 0;
      outcome ordinary = run(program, callback, x, limits);
      program->functions[callback].leaf_words = words;
      ok = same(leaf, ordinary);
      if (!ok) fprintf(stderr, "callback %u at %lld, limit %zu of kind %zu\n", callback, x, n, kind);
    }
  return ok;
}

static unsigned counted_calls;
static int counted(const mdk_vm_word *arguments, mdk_vm_word *result, const struct mdk_source_location *site) {
  (void)site;
  ++counted_calls;
  *result = arguments[0];
  return 1;
}

/* What a callback did before its leaf run stopped is not done again: the
   extern runs once an element, whether the element stops (1 and up, at the call)
   or finishes (0 and below). */
static int stop_test(mdk_vm_program *program) {
  static const mdk_vm_extern counting = {"counted", 1, counted, 0, 1};
  program->references[1].external = &counting;
  const mdk_vm_limits enough = {1000, 200, 0};
  int ok = program->functions[STOPPING].leaf_words != 0;
  for (long long x = -1; ok && x <= 3; ++x) {
    counted_calls = 0;
    program->functions[STOPPING].leaf_misses = 0;
    long long sum = 0;
    for (long long y = x; y > x - 3; --y) sum += 7 + (y < 1 ? y : 0);
    ok = run(program, STOPPING, x, enough).value == tagged(sum) && counted_calls == 3 &&
      leaf_equals_execution(program, STOPPING, x);
  }
  return ok;
}

/* A function whose runs stop is left to executions; one that finishes them
   is tried however often it is called. The answers never depend on it. */
static int misses_test(mdk_vm_program *program) {
  const mdk_vm_limits enough = {1000, 200, 0};
  mdk_vm_function *countdown = program->functions + COUNTDOWN, *branching = program->functions + BRANCHING;
  countdown->leaf_misses = branching->leaf_misses = 0;
  int ok = 1;
  for (int i = 0; ok && i < 100; ++i)
    ok = run(program, COUNTDOWN, 50, enough).value == tagged(0) &&
      run(program, BRANCHING, 8, enough).value == tagged(27);
  unsigned stopped = countdown->leaf_misses;
  ok = ok && stopped && !branching->leaf_misses;
  /* No element finishes as a leaf now, though each of these could. */
  ok = ok && run(program, COUNTDOWN, 0, enough).value == tagged(-3) && countdown->leaf_misses == stopped;
  countdown->leaf_misses = 0;
  return ok;
}

/* Each element's execution sets a deadline of its own, far past the end of its
   few steps. A stop asked for between two elements is still met at the next. */
static int interrupt_test(mdk_vm_program *program) {
  mdk_vm_interrupt_arm();
  interrupt = 1;
  outcome stopped = run(program, COUNTDOWN, 100, (mdk_vm_limits){1000, 200, 0});
  interrupt = 0;
  outcome after = run(program, COUNTDOWN, 100, (mdk_vm_limits){1000, 200, 0});
  mdk_vm_interrupt_disarm();
  return stopped.aborted && !strcmp(stopped.reason, "interrupted") && after.ok && after.value == tagged(0);
}

/* A nested stack starts at its lender's first free entry, moves to blocks of
   its own when those are full, and leaves the lender's free words zero. */
static int borrow_test(void) {
  mdk_vm_stack lender, nested;
  mdk_vm_frame frame = {7, 11, 13, 17};
  if (!mdk_vm_stack_init(&lender, 1000, 1000) || !mdk_vm_stack_init(&nested, 900, 900)) return 0;
  int ok = mdk_vm_stack_push(&lender, 41) && mdk_vm_stack_frame(&lender, frame);
  mdk_vm_stack_borrow(&nested, &lender);
  size_t room = lender.word_capacity - 1, frames = lender.frame_capacity - 1;
  ok = ok && nested.words == lender.words + 1 && nested.frames == lender.frames + 1;
  for (size_t i = 0; ok && i < room; ++i) ok = mdk_vm_stack_push(&nested, (mdk_vm_word)i + 1);
  for (size_t i = 0; ok && i < frames; ++i) ok = mdk_vm_stack_frame(&nested, frame);
  ok = ok && nested.words_lent && nested.frames_lent && lender.words[room] == (mdk_vm_word)room;
  ok = ok && mdk_vm_stack_push(&nested, 99) && mdk_vm_stack_frame(&nested, frame) &&
    !nested.words_lent && !nested.frames_lent && nested.words[0] == 1 &&
    nested.words[room - 1] == (mdk_vm_word)room && nested.words[room] == 99 &&
    nested.frames[0].operands == 17 && nested.frames[frames - 1].operands == 17;
  for (size_t i = 1; ok && i < lender.word_capacity; ++i) ok = lender.words[i] == 0;
  ok = ok && lender.words[0] == 41;
  mdk_vm_stack_destroy(&nested);
  /* A stack that never left the lender's block clears what it wrote. */
  ok = ok && mdk_vm_stack_init(&nested, 3, 3);
  mdk_vm_stack_borrow(&nested, &lender);
  ok = ok && mdk_vm_stack_push(&nested, 1) && mdk_vm_stack_push(&nested, 2) && mdk_vm_stack_push(&nested, 3) &&
    !mdk_vm_stack_push(&nested, 4) && nested.limit_hit;
  mdk_vm_stack_destroy(&nested);
  for (size_t i = 1; ok && i < lender.word_capacity; ++i) ok = lender.words[i] == 0;
  mdk_vm_stack_destroy(&lender);
  return ok;
}

int vm_callback_tests(void) {
  object o = make_object();
  mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(o.data, o.n, &fault);
  if (!program) { fprintf(stderr, "callback object: %s\n", fault.reason); return 1; }
  if (!mdk_vm_initialize(program, (mdk_vm_limits){100, 20, 100}, &fault)) FAIL();
  if (program->functions[ENTRY].leaf_words || !program->functions[COUNTDOWN].leaf_words) FAIL();
  const mdk_vm_limits enough = {1000, 200, 0};
  /* 8 - 3, 7 - 3, 6 * 3 */
  if (run(program, BRANCHING, 8, enough).value != tagged(27)) FAIL();
  /* 3/3 + 3/2 + 3/1 */
  if (run(program, DIVIDING, 8, enough).value != tagged(5)) FAIL();
  if (strcmp(run(program, DIVIDING, 6, enough).reason, "runtime error [E-DIV-ZERO]: division by zero")) FAIL();
  if (run(program, COUNTDOWN, 100, enough).value != tagged(0)) FAIL();
  if (strcmp(run(program, COUNTDOWN, 300, enough).reason,
             "runtime error [E-STACK-OVERFLOW]: VM stack limit reached (recursion too deep)")) FAIL();
  if (mdk_vm_budget_checkpoint()) FAIL();
  if (!leaf_equals_execution(program, BRANCHING, 8) || !leaf_equals_execution(program, DIVIDING, 8) ||
      !leaf_equals_execution(program, DIVIDING, 6) || !leaf_equals_execution(program, COUNTDOWN, 0) ||
      !leaf_equals_execution(program, COUNTDOWN, 3)) FAIL();
  if (!stop_test(program)) FAIL();
  if (!misses_test(program)) FAIL();
  if (!interrupt_test(program)) FAIL();
  if (!borrow_test()) FAIL();
  mdk_vm_program_destroy(program);
  return 0;
fail:
  mdk_vm_program_destroy(program);
  fprintf(stderr, "VM callback regression failed\n");
  return 1;
}
