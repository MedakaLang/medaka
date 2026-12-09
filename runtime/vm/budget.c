#include "budget.h"
#include <string.h>
#include <gc.h>
#include <gc/gc_inline.h>
#include <gc/gc_mark.h>

static _Thread_local mdk_vm_budget *active;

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
  if (scope->site_count == scope->site_capacity) {
    size_t capacity = scope->site_capacity ? scope->site_capacity * 2 : 8;
    if (capacity < scope->site_capacity || capacity > SIZE_MAX / sizeof(*scope->sites)) return 0;
    mdk_vm_call_site *sites = GC_realloc(scope->sites, capacity * sizeof(*sites));
    if (!sites) return 0;
    scope->sites = sites;
    scope->site_capacity = capacity;
  }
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
  site->owner = NULL;
  site->source.file = NULL;
  --scope->site_count;
  return 1;
}

static size_t ceiling(size_t base, size_t local, size_t parent) {
  return local > parent - base ? parent : base + local;
}

int mdk_vm_budget_enter(mdk_vm_budget *scope, mdk_vm_stack *stack,
                         const mdk_vm_program *program, uint64_t steps) {
  memset(scope, 0, sizeof(*scope));
  scope->parent = active;
  scope->root = active ? active->root : scope;
  scope->stack = stack;
  scope->program = scope->current_program = program;
  scope->start = scope->root->steps;
  scope->deadline = steps && steps < UINT64_MAX - scope->start
    ? scope->start + steps : UINT64_MAX;
  scope->word_ceiling = stack->word_limit;
  scope->frame_ceiling = stack->frame_limit;
  if (active) {
    /* Ancestor stacks remain suspended until this execution returns. */
    scope->word_base = active->word_base + active->stack->word_count;
    scope->frame_base = active->frame_base + active->stack->frame_count;
    if (scope->word_base >= active->word_ceiling ||
        scope->frame_base >= active->frame_ceiling) return 0;
    scope->word_ceiling = ceiling(scope->word_base, stack->word_limit, active->word_ceiling);
    scope->frame_ceiling = ceiling(scope->frame_base, stack->frame_limit, active->frame_ceiling);
    if (active->deadline < scope->deadline) scope->deadline = active->deadline;
  }
  stack->word_limit = scope->word_ceiling - scope->word_base;
  stack->frame_limit = scope->frame_ceiling - scope->frame_base;
  scope->source_scope.lookup = call_source;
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

void mdk_vm_budget_abandon(mdk_vm_budget *checkpoint) {
  while (active && active != checkpoint) {
    mdk_vm_budget *scope = active;
    active = scope->parent;
    mdk_vm_stack_destroy(scope->stack);
  }
}

void mdk_vm_budget_leave(mdk_vm_budget *scope, mdk_vm_result *result) {
  size_t words = scope->word_base + scope->stack->peak_words;
  size_t frames = scope->frame_base + scope->stack->peak_frames;
  if (words > scope->peak_words) scope->peak_words = words;
  if (frames > scope->peak_frames) scope->peak_frames = frames;
  if (scope->parent) {
    if (scope->peak_words > scope->parent->peak_words) scope->parent->peak_words = scope->peak_words;
    if (scope->peak_frames > scope->parent->peak_frames) scope->parent->peak_frames = scope->peak_frames;
  }
  if (result) {
    result->steps = scope->root->steps - scope->start;
    result->peak_words = scope->peak_words - scope->word_base;
    result->peak_frames = scope->peak_frames - scope->frame_base;
  }
  mdk_leave_call_scope(&scope->source_scope);
  active = scope->parent;
}
