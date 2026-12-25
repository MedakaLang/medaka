/* sigaction and SA_RESTART, which strict C11 leaves undeclared. */
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE 1
#endif
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#include "budget.h"
#include "../medaka_runtime.h"
#include <signal.h>
#include <string.h>
#include <gc.h>
#include <gc/gc_inline.h>
#include <gc/gc_mark.h>

static _Thread_local mdk_vm_budget *active;

const mdk_vm_program *mdk_vm_budget_program(void) {
  return active ? active->current_program : NULL;
}

/* A released block of the first capacity, kept as `stack.c` keeps its blocks. */
static _Thread_local mdk_vm_call_site *spare_sites;

static void forget_site(mdk_vm_call_site *site) {
  site->owner = NULL;
  site->source.file = NULL;
}

static void release_sites(mdk_vm_call_site *sites, size_t count, size_t capacity, int owned) {
  for (size_t i = 0; i < count; ++i) forget_site(sites + i);
  if (!owned) return;
  if (capacity == MDK_VM_FIRST_SITES && !spare_sites) spare_sites = sites;
  else GC_free(sites);
}

static int grow_sites(mdk_vm_budget *scope) {
  size_t capacity = scope->sites_owned ? scope->site_capacity * 2 : MDK_VM_FIRST_SITES;
  while (capacity <= scope->site_count) capacity *= 2;
  if (capacity > SIZE_MAX / sizeof(*scope->sites)) return 0;
  mdk_vm_call_site *sites = capacity == MDK_VM_FIRST_SITES ? spare_sites : NULL;
  if (sites) spare_sites = NULL;
  else sites = GC_malloc_uncollectable(capacity * sizeof(*sites));
  if (!sites) return 0;
  if (scope->site_count) memcpy(sites, scope->sites, scope->site_count * sizeof(*sites));
  release_sites(scope->sites, scope->site_count, scope->site_capacity, scope->sites_owned);
  scope->sites = sites;
  scope->site_capacity = capacity;
  scope->sites_owned = 1;
  return 1;
}

/* An armed execution ticks at most this many steps between two looks at the
   request, a few milliseconds of bytecode. */
enum { INTERRUPT_QUANTUM = 1 << 20 };
static volatile sig_atomic_t interrupt_requested;
/* Per thread: the signal may be delivered on any thread, and only the one
   that armed has a recover scope to stop into. One thread arms at a time. */
static _Thread_local int interrupt_armed;
/* In a block the collector does not scan: sigaction fills the tail of the
   earlier disposition's mask from its caller's stack, and a pointer left
   there would keep a released session alive. */
static struct sigaction *interrupt_previous;

/* A second signal before the first was honoured ends the process: the way
   out of an input that is stuck in native code and reaches no deadline. */
static void request_interrupt(int number) {
  if (interrupt_requested) {
    signal(number, SIG_DFL);
    raise(number);
  }
  interrupt_requested = 1;
}

void mdk_vm_interrupt_arm(void) {
  if (interrupt_armed++) return;
  if (!interrupt_previous) interrupt_previous = GC_malloc_atomic_uncollectable(sizeof(*interrupt_previous));
  if (!interrupt_previous) return;
  interrupt_requested = 0;
  struct sigaction take;
  memset(&take, 0, sizeof(take));
  take.sa_handler = request_interrupt;
  sigemptyset(&take.sa_mask);
  /* A system call the signal lands in is restarted: the runtime's writes and
     reads do not expect to be cut short. */
  take.sa_flags = SA_RESTART;
  sigaction(SIGINT, &take, interrupt_previous);
}

void mdk_vm_interrupt_disarm(void) {
  if (--interrupt_armed || !interrupt_previous) return;
  sigaction(SIGINT, interrupt_previous, NULL);
  interrupt_requested = 0;
}

/* A library loop enters and leaves an execution for each element, and each time
   sets a new deadline. A request that is waiting makes that deadline now: put
   off by a quantum for every element, it would wait for the end of the loop. */
static void next_deadline(mdk_vm_budget *scope) {
  uint64_t now = scope->root->steps;
  uint64_t quantum = interrupt_requested ? 0 : INTERRUPT_QUANTUM;
  scope->deadline = interrupt_armed && scope->limit > now && scope->limit - now > quantum
    ? now + quantum : scope->limit;
}

int mdk_vm_budget_extend(mdk_vm_budget *scope) {
  if (interrupt_armed && interrupt_requested) {
    interrupt_requested = 0;
    mdk_vm_interrupted();
  }
  if (scope->root->steps >= scope->limit) return 0;
  next_deadline(scope);
  return 1;
}

/* The sites follow live applications across native callbacks. Tail transfers
   at one depth replace its entry; returning exposes the enclosing call. */
static const struct mdk_source_location *call_source(const struct mdk_call_scope *source,
                                                     struct mdk_source_location *scratch) {
  (void)scratch;
  const mdk_vm_budget *scope = (const mdk_vm_budget *)source;
  const mdk_vm_call_site *located = scope->site_count ? &scope->sites[scope->site_count - 1] : NULL;
  const mdk_vm_program *program = scope->current_program;
  const program_return *boundary = scope->boundary;
  for (size_t depth = scope->stack->frame_count; depth > 1; --depth) {
    if (located && located->depth == depth) return &located->source;
    const mdk_vm_frame *caller = &scope->stack->frames[depth - 2];
    uint32_t owner = caller->function;
    if (owner == MDK_VM_RESUME_FRAME) {
      owner = boundary->function;
      program = boundary->caller;
      boundary = boundary->outer;
    }
    /* The saved PC follows the call. A located direct call occupies one
       opcode and three 32-bit operands. Its first byte must be an instruction
       boundary, since an operand can have the same byte value as a call. */
    if (owner >= program->function_count || caller->pc < 13) continue;
    const mdk_vm_function *f = &program->functions[owner];
    size_t at = caller->pc - 13;
    if (caller->pc > f->code_size || !f->layout[at]) continue;
    unsigned op = f->code[at];
    if (op == MDK_BC_CALL_EXACT_AT || op == MDK_BC_CALL_OVER_AT) {
      const struct mdk_source_location *site = &program->sites[mdk_vm_u32(f->code + at + 9)];
      if (site->file) return site;
    }
  }
  return located ? &located->source : NULL;
}

static mdk_vm_call_site *call_site(mdk_vm_budget *scope, size_t depth) {
  if (scope->site_count && scope->sites[scope->site_count - 1].depth == depth)
    return &scope->sites[scope->site_count - 1];
  if (scope->site_count == scope->site_capacity && !grow_sites(scope)) return 0;
  uint32_t caller = 0;
  if (depth > 1) {
    mdk_vm_frame *parent = &scope->stack->frames[depth - 2];
    caller = parent->function;
    parent->function = MDK_VM_CALL_SITE_FRAME;
  }
  mdk_vm_call_site *site = &scope->sites[scope->site_count++];
  site->depth = depth;
  site->caller = caller;
  return site;
}

static int save_site(mdk_vm_budget *scope, size_t depth, const struct mdk_source_location *source) {
  mdk_vm_call_site *site = call_site(scope, depth);
  if (!site) return 0;
  /* A counted file path may point inside the calling program's byte image. */
  site->owner = scope->current_program;
  site->source = *source;
  return 1;
}

int mdk_vm_budget_locate(mdk_vm_budget *scope, size_t depth,
                         const struct mdk_source_location *table, uint32_t index) {
  scope->last_tail = NULL;
  return !table[index].file || save_site(scope, depth, &table[index]);
}

int mdk_vm_budget_locate_package(mdk_vm_budget *scope, size_t depth, uint64_t packed) {
  struct mdk_source_location source;
  scope->last_tail = NULL;
  return !mdk_packed_site_source(packed, &source) || save_site(scope, depth, &source);
}

int mdk_vm_budget_resume(mdk_vm_budget *scope, mdk_vm_frame *frame) {
  if (!scope->site_count) return 0;
  mdk_vm_call_site *site = &scope->sites[scope->site_count - 1];
  if (site->depth != scope->stack->frame_count + 1) return 0;
  scope->last_tail = NULL;
  frame->function = site->caller;
  forget_site(site);
  --scope->site_count;
  return 1;
}

int mdk_vm_budget_enter(mdk_vm_budget *scope, mdk_vm_stack *stack,
                         const mdk_vm_program *program, uint64_t steps) {
  mdk_vm_budget *parent = active;
  *scope = (mdk_vm_budget){
    .source_scope.lookup = call_source, .parent = parent, .root = parent ? parent->root : scope,
    .stack = stack, .program = program, .current_program = program
  };
  uint64_t start = scope->root->steps;
  scope->start = start;
  scope->limit = steps && steps < UINT64_MAX - start ? start + steps : UINT64_MAX;
  if (parent) {
    size_t words = parent->stack->word_limit - parent->stack->word_count;
    size_t frames = parent->stack->frame_limit - parent->stack->frame_count;
    if (!words || !frames) return 0;
    if (words < stack->word_limit) stack->word_limit = words;
    if (frames < stack->frame_limit) stack->frame_limit = frames;
    if (parent->limit < scope->limit) scope->limit = parent->limit;
    mdk_vm_stack_borrow(stack, parent->stack);
    scope->sites = parent->sites + parent->site_count;
    scope->site_capacity = parent->site_capacity - parent->site_count;
  }
  next_deadline(scope);
  mdk_enter_call_scope(&scope->source_scope);
  active = scope;
  return 1;
}

int mdk_vm_budget_initializing(const mdk_vm_program *program) {
  if (program->init_state != MDK_VM_INITIALIZING) return 0;
  for (mdk_vm_budget *scope = active; scope; scope = scope->parent)
    if (scope->program == program) return 1;
  return 0;
}

int mdk_vm_transfer_owns(const mdk_vm_word *arguments, uint64_t words) {
  if (!words) return arguments == NULL;
  if (!arguments || words > SIZE_MAX / sizeof(*arguments) ||
      GC_base((void *)arguments) != arguments) return 0;
  size_t bytes;
  int kind = GC_get_kind_and_size(arguments, &bytes);
  if (bytes < words * sizeof(*arguments)) return 0;
  /* Transfer helpers allocate normal scanned blocks. VM word stacks use
     uncollectable blocks, so a normal vector cannot alias an ancestor. */
  if (kind == GC_I_NORMAL) return 1;
  for (mdk_vm_budget *scope = active; scope; scope = scope->parent)
    if (scope->stack->words == arguments) return 0;
  return 1;
}

mdk_vm_budget *mdk_vm_budget_checkpoint(void) { return active; }

void mdk_vm_budget_abandon(void *checkpoint) {
  while (active && active != checkpoint) {
    mdk_vm_budget *scope = active;
    active = scope->parent;
    release_sites(scope->sites, scope->site_count, scope->site_capacity, scope->sites_owned);
    mdk_vm_stack_destroy(scope->stack);
  }
  if (active) next_deadline(active);
}

void mdk_vm_budget_leave(mdk_vm_budget *scope, mdk_vm_result *result) {
  const mdk_vm_stack *stack = scope->stack;
  mdk_vm_budget *parent = scope->parent;
  if (parent)
    mdk_vm_stack_peak(parent->stack, parent->stack->word_count + stack->peak_words,
                      parent->stack->frame_count + stack->peak_frames);
  if (result) {
    result->steps = scope->root->steps - scope->start;
    result->peak_words = stack->peak_words;
    result->peak_frames = stack->peak_frames;
  }
  release_sites(scope->sites, scope->site_count, scope->site_capacity, scope->sites_owned);
  mdk_leave_call_scope(&scope->source_scope);
  active = parent;
  /* The execution that returns ran past the deadline its parent had set, and
     the interpreter's fast paths subtract the step count from it. */
  if (parent) next_deadline(parent);
}
