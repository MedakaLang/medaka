#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#define _POSIX_C_SOURCE 200809L
#include "medaka_abi.h"
#include "vm/vm.h"
#include "vm/object.h"
#include "vm/closure.h"
#include "vm/budget.h"
#include "vm/package.h"
#include "vm/opcodes.h"
#include <errno.h>
#include <gc.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

typedef struct { unsigned char data[512]; size_t n, site, filename, line; } object;
static void byte(object *o, unsigned x) { o->data[o->n++] = (unsigned char)x; }
static void word(object *o, uint32_t x) { for (int i = 0; i < 4; ++i) byte(o, x >> (8 * i)); }
static void patch_word(object *o, size_t at, uint32_t x) {
  for (int i = 0; i < 4; ++i) o->data[at + (size_t)i] = (unsigned char)(x >> (8 * i));
}
static void blob(object *o, const char *s, size_t n) { word(o, (uint32_t)n); memcpy(o->data + o->n, s, n); o->n += n; }
static void number(object *o, int64_t n) { uint64_t b = (uint64_t)n; byte(o, 0); byte(o, 0); word(o, (uint32_t)b); word(o, (uint32_t)(b >> 32)); }
static void cnst(object *o, unsigned n) { byte(o, MDK_BC_CONST); word(o, n); }
static object fixture(unsigned op, const char *external, int64_t site, int even, const char *file) {
  object o = {{'M','D','K','B'}, 4, 0, 0, 0};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION); blob(&o, "m", 1); byte(&o, 0); word(&o, 0);
  word(&o, 2);
  if (even) { byte(&o, 1); blob(&o, "x", 1); }
  else number(&o, external ? site : op == MDK_BC_ADD_CHECKED ? INT64_C(4611686018427387903) : 1);
  if (external && !strcmp(external, "panicAt")) { byte(&o, 1); blob(&o, "oops", 4); }
  else number(&o, external ? -3 : op == MDK_BC_ADD_CHECKED ? 1 : 0);
  word(&o, external ? 1 : 0);
  if (external) { byte(&o, 2); blob(&o, external, strlen(external)); }
  word(&o, 1); blob(&o, "main", 4); word(&o, 0); word(&o, 0); word(&o, 0);
  size_t code_len = o.n; word(&o, 0); size_t start = o.n;
  if (external) {
    cnst(&o, 0); cnst(&o, 1); byte(&o, MDK_BC_EXTERN_CALL); word(&o, 0); word(&o, 2); word(&o, 0); byte(&o, MDK_BC_RETURN);
  } else if (op == MDK_BC_MATCH_FAIL || op == MDK_BC_LET_REFUTED) {
    byte(&o, op); word(&o, 1);
  } else if (op == MDK_BC_RETURN) {
    cnst(&o, 0); byte(&o, op);
  } else if (op == MDK_BC_CALL_DYNAMIC_AT || op == MDK_BC_TAIL_DYNAMIC_AT) {
    cnst(&o, 0); byte(&o, op); word(&o, 0); word(&o, (uint32_t)site);
    if (op == MDK_BC_CALL_DYNAMIC_AT) byte(&o, MDK_BC_RETURN);
  } else {
    cnst(&o, 0); cnst(&o, 1); byte(&o, op); word(&o, MDK_BC_KIND_INT); word(&o, 1); byte(&o, MDK_BC_RETURN);
  }
  uint32_t len = (uint32_t)(o.n - start);
  for (int i = 0; i < 4; ++i) o.data[code_len + i] = (unsigned char)(len >> (8 * i));
  word(&o, 2); byte(&o, 0); o.site = o.n; byte(&o, 1);
  size_t fn = strlen(file); o.filename = o.n + 4; blob(&o, file, fn); o.line = o.n;
  word(&o, UINT32_MAX); word(&o, UINT32_MAX);
  word(&o, UINT32_MAX); word(&o, UINT32_MAX); byte(&o, 0);
  return o;
}
enum target_body { fails_here, returns_value, tail_callback };
static object direct_fixture(unsigned op, uint32_t supplied, uint32_t site, enum target_body body) {
  object o = {{'M','D','K','B'}, 4, 0, 0, 0};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  blob(&o, "m", 1); byte(&o, 0); word(&o, 0);
  word(&o, 1); number(&o, 42);
  word(&o, 1); byte(&o, 0); word(&o, 1);
  word(&o, 2);
  unsigned arity = body == tail_callback;
  blob(&o, "caller", 6); word(&o, arity); word(&o, arity); word(&o, 0);
  size_t len = o.n; word(&o, 0);
  if (body == tail_callback) { byte(&o, MDK_BC_LOAD_SLOT); word(&o, 0); }
  else for (uint32_t i = 0; i < supplied; ++i) cnst(&o, 0);
  byte(&o, op); word(&o, 0); word(&o, supplied); word(&o, site);
  if (op != MDK_BC_TAIL_EXACT_AT) {
    byte(&o, MDK_BC_DROP); byte(&o, MDK_BC_MATCH_FAIL); word(&o, 0);
  }
  patch_word(&o, len, (uint32_t)(o.n - len - 4));
  blob(&o, "target", 6); word(&o, arity); word(&o, arity); word(&o, 0);
  if (body == tail_callback) {
    word(&o, 10); byte(&o, MDK_BC_LOAD_SLOT); word(&o, 0); byte(&o, MDK_BC_TAIL_DYNAMIC); word(&o, 0);
  } else if (body == returns_value) {
    word(&o, 6); cnst(&o, 0); byte(&o, MDK_BC_RETURN);
  } else {
    word(&o, 5); byte(&o, MDK_BC_MATCH_FAIL); word(&o, 0);
  }
  word(&o, 2); byte(&o, 0); byte(&o, 1); blob(&o, "app.mdk", 7);
  word(&o, 4); word(&o, 5); word(&o, 4); word(&o, 10); byte(&o, 0);
  return o;
}
static int rejected(object o, const char *why) {
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(o.data, o.n, &fault);
  if (p) { mdk_vm_program_destroy(p); return 0; }
  return fault.reason && !strcmp(fault.reason, why);
}
static int accepts_range(object o, uint32_t line, uint32_t column, uint32_t end_line, uint32_t end_column) {
  patch_word(&o, o.line, line); patch_word(&o, o.line + 4, column);
  patch_word(&o, o.line + 8, end_line); patch_word(&o, o.line + 12, end_column);
  mdk_vm_fault fault; mdk_vm_program *p = mdk_vm_load(o.data, o.n, &fault);
  if (!p) return 0;
  int ok = p->site_count == 2 && p->sites[1].line == line && p->sites[1].column == column &&
    p->sites[1].end_line == end_line && p->sites[1].end_column == end_column;
  mdk_vm_program_destroy(p); return ok;
}
static int bad_site(const char *name, int64_t value, int even) {
  object o = fixture(0, name, value, even, "魚.mdk"); mdk_vm_fault fault;
  mdk_vm_program *p = mdk_vm_load(o.data, o.n, &fault);
  if (!p) return 0;
  mdk_vm_result result;
  int ok = mdk_vm_run(p, 0, (mdk_vm_limits){100, 20, 100}, &result, &fault);
  int rejected = !ok && fault.reason && !strcmp(fault.reason, "invalid runtime source site");
  if (ok) mdk_vm_result_destroy(&result);
  mdk_vm_program_destroy(p); return rejected;
}
enum call_route { bytecode, native_apply, native_tail_apply, across_objects };

/* The package uses its caller's file numbers. Entering the callback installs
   another program's file table before the fault resolves that number. */
static void package_call(mdk_vm_program *caller, mdk_vm_program *target, enum call_route route) {
  mdk_vm_stack stack;
  mdk_vm_budget scope;
  if (!mdk_vm_stack_init(&stack, 100, 20) || !mdk_vm_budget_enter(&scope, &stack, caller, 100) ||
      !mdk_vm_budget_locate(&scope, 1, caller->sites, 1)) _exit(4);
  struct mdk_site_file row = {4097, (const unsigned char *)"library.mdk", 11};
  struct mdk_site_file_table table = {1, &row};
  const struct mdk_site_file_table *previous = mdk_swap_site_files(&table);
  unsigned long long packed = (4097ULL << MDK_SITE_FILE_SHIFT) | (17ULL << MDK_SITE_LINE_SHIFT) | 3;
  struct mdk_apply_transfer transfer;
  mdk_vm_word closure = mdk_vm_closure_new(target, 0, NULL);
  (void)mdk_apply_at(closure, 0, NULL, route == native_tail_apply ? &transfer : NULL, packed);
  mdk_swap_site_files(previous);
  /* A successful callback has left the surrounding caller's site active. */
  mdk_nonexhaustive_match_source(NULL);
}
/* More call sites than a budget holds in its own rows: each caller's function
   comes back, innermost first, as its callee returns. */
static int site_growth(void) {
  enum { DEPTH = 3 * MDK_VM_FIRST_SITES + 2 };
  static mdk_vm_program program;
  struct mdk_source_location table[1] = {{"sites.mdk", 9, 1, 1, 1, 2}};
  mdk_vm_stack stack;
  mdk_vm_budget scope;
  if (!mdk_vm_stack_init(&stack, 100, 2 * DEPTH) ||
      !mdk_vm_budget_enter(&scope, &stack, &program, 100)) return 0;
  int ok = 1;
  for (uint32_t depth = 1; ok && depth <= DEPTH; ++depth)
    ok = mdk_vm_stack_frame(&stack, (mdk_vm_frame){depth, 0, 0, 0}) &&
         mdk_vm_budget_locate(&scope, depth, table, 0);
  ok = ok && scope.site_count == DEPTH && scope.sites != scope.first_sites;
  for (uint32_t depth = 1; ok && depth < DEPTH; ++depth)
    ok = stack.frames[depth - 1].function == MDK_VM_CALL_SITE_FRAME;
  for (uint32_t depth = DEPTH; ok && depth > 1; --depth) {
    --stack.frame_count;
    mdk_vm_frame *caller = &stack.frames[stack.frame_count - 1];
    ok = mdk_vm_budget_resume(&scope, caller) && caller->function == depth - 1;
  }
  ok = ok && scope.site_count == 1;
  mdk_vm_budget_leave(&scope, NULL);
  mdk_vm_stack_destroy(&stack);
  return ok;
}

static void run_trap(object o, enum call_route route) {
  mdk_vm_fault fault;
  mdk_vm_result result;
  mdk_vm_limits limits = {100, 20, 100};
  if (route == across_objects) {
    object outer = direct_fixture(MDK_BC_CALL_EXACT_AT, 1, 1, tail_callback);
    mdk_vm_session *session = mdk_vm_session_open(NULL, &fault);
    if (!session) _exit(4);
    mdk_vm_program *caller = mdk_vm_session_load(session, outer.data, outer.n, NULL, 0, &fault);
    mdk_vm_program *target = mdk_vm_session_load(session, o.data, o.n, NULL, 0, &fault);
    if (!caller || !target) _exit(4);
    mdk_vm_word argument = mdk_vm_closure_new(target, 0, NULL);
    mdk_vm_word entry = mdk_vm_closure_new(caller, 0, NULL);
    (void)mdk_vm_apply(entry, &argument, 1, limits, &result, &fault);
    return;
  }
  mdk_vm_program *p = mdk_vm_load(o.data, o.n, &fault);
  object second = fixture(MDK_BC_MATCH_FAIL, NULL, 0, 0, "decoy.mdk");
  mdk_vm_program *decoy = mdk_vm_load(second.data, second.n, &fault);
  if (!p || !decoy) _exit(4);
  memset(second.data, 0, second.n);
  memset(o.data, 0, o.n); GC_gcollect();
  if (route == bytecode) (void)mdk_vm_run(p, 0, limits, &result, &fault);
  else package_call(decoy, p, route);
}
static int trap_via(object o, enum call_route route, const char *expected) {
  int fd[2]; if (pipe(fd) || fflush(NULL)) return 0;
  GC_atfork_prepare(); pid_t child = fork();
  if (child == 0) {
    GC_atfork_child(); if (dup2(fd[1], STDERR_FILENO) < 0) _exit(2);
    close(fd[0]); close(fd[1]);
    run_trap(o, route);
    _exit(3);
  }
  GC_atfork_parent(); close(fd[1]);
  if (child < 0) { close(fd[0]); return 0; }
  char data[512]; size_t used = 0;
  while (used < sizeof(data)) {
    ssize_t n = read(fd[0], data + used, sizeof(data) - used);
    if (n < 0) { if (errno == EINTR) continue; close(fd[0]); return 0; }
    if (!n) break; used += (size_t)n;
  }
  close(fd[0]); int status;
  while (waitpid(child, &status, 0) < 0) if (errno != EINTR) { return 0; }
  if (!WIFEXITED(status) || WEXITSTATUS(status) != 1 || used != strlen(expected) || memcmp(data, expected, used)) {
    fprintf(stderr, "source trap mismatch: expected %s, got %.*s\n", expected, (int)used, data); return 0;
  }
  return 1;
}
static int trap(object o, const char *expected) { return trap_via(o, bytecode, expected); }

int vm_source_location_tests(void) {
  object o = fixture(MDK_BC_MATCH_FAIL, NULL, 0, 0, "魚.mdk"), bad;
  bad = o; bad.data[bad.site] = 2; if (!rejected(bad, "unknown source site tag")) goto fail;
  if (!rejected(fixture(MDK_BC_CALL_DYNAMIC_AT, NULL, 2, 0, "a"), "source site out of bounds") ||
      !rejected(fixture(MDK_BC_TAIL_DYNAMIC_AT, NULL, 2, 0, "a"), "source site out of bounds")) goto fail;
  const unsigned direct[] = {MDK_BC_CALL_EXACT_AT, MDK_BC_TAIL_EXACT_AT, MDK_BC_CALL_OVER_AT};
  for (size_t i = 0; i < sizeof(direct) / sizeof(*direct); ++i) {
    int over = direct[i] == MDK_BC_CALL_OVER_AT;
    if (!rejected(direct_fixture(direct[i], over, 2, fails_here), "source site out of bounds") ||
        !rejected(direct_fixture(direct[i], !over, 1, fails_here), over ? "call mode disagrees with target arity" : "call arity disagrees with target") ||
        !trap(direct_fixture(direct[i], over, 1, fails_here),
              "app.mdk:4:5: runtime error [E-NONEXHAUSTIVE-MATCH]: non-exhaustive match\n")) goto fail;
  }
  if (!trap(direct_fixture(MDK_BC_CALL_EXACT_AT, 0, 1, returns_value),
            "runtime error [E-NONEXHAUSTIVE-MATCH]: non-exhaustive match\n")) goto fail;
  if (!trap_via(fixture(0, "indexErrorAtSite", 0, 0, "leaf.mdk"), across_objects,
                "app.mdk:4:5: runtime error [E-INDEX-OOB]: index -3 out of bounds\n") ||
      !trap_via(direct_fixture(MDK_BC_CALL_EXACT_AT, 0, 1, fails_here), native_apply,
                "app.mdk:4:5: runtime error [E-NONEXHAUSTIVE-MATCH]: non-exhaustive match\n")) goto fail;
  if (!site_growth()) goto fail;
  const char *range_error = "source site needs an ordered positive range";
  bad = o; patch_word(&bad, bad.line, 0); if (!rejected(bad, range_error)) goto fail;
  bad = o; patch_word(&bad, bad.line + 8, UINT32_MAX - 1); if (!rejected(bad, range_error)) goto fail;
  bad = o; patch_word(&bad, bad.line + 12, UINT32_MAX - 1); if (!rejected(bad, range_error)) goto fail;
  if (!accepts_range(o, 1, UINT32_MAX, 2, 0) ||
      !accepts_range(o, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX)) goto fail;
  bad = o; bad.data[bad.filename] = 0; if (!rejected(bad, "invalid symbolic identity")) goto fail;
  bad = o; bad.data[bad.filename] = 0xff; if (!rejected(bad, "invalid symbolic identity")) goto fail;
  bad = o; memset(bad.data + bad.site + 1, 0, 4); if (!rejected(bad, "invalid symbolic identity")) goto fail;
  bad = o; bad.n = bad.line + 3; if (!rejected(bad, "truncated object")) goto fail;
  for (size_t n = 8; n < 16; ++n) {
    bad = o; bad.n = bad.line + n; if (!rejected(bad, "truncated object")) goto fail;
  }
  if (!trap(o, "魚.mdk:4294967295:4294967295: runtime error [E-NONEXHAUSTIVE-MATCH]: non-exhaustive match\n") ||
      !trap(fixture(MDK_BC_LET_REFUTED, NULL, 0, 0, "other.mdk"), "other.mdk:4294967295:4294967295: runtime error [E-LET-REFUTE]: let pattern match failed\n") ||
      !trap(fixture(MDK_BC_ADD_CHECKED, NULL, 0, 0, "a"), "a:4294967295:4294967295: runtime error [E-INT-OVERFLOW]: 4611686018427387903 + 1 overflows Int\n") ||
      !trap(fixture(MDK_BC_DIV_CHECKED, NULL, 0, 0, "a"), "a:4294967295:4294967295: runtime error [E-DIV-ZERO]: division by zero\n") ||
      !trap(fixture(MDK_BC_REM_CHECKED, NULL, 0, 0, "a"), "a:4294967295:4294967295: runtime error [E-MOD-ZERO]: modulo by zero\n")) goto fail;
  const char *names[] = {"panicAt", "indexErrorAtSite"};
  for (size_t i = 0; i < 2; ++i)
    if (!bad_site(names[i], -1, 0) || !bad_site(names[i], 2, 0) || !bad_site(names[i], 0, 1)) goto fail;
  if (!trap(fixture(0, "panicAt", 1, 0, "a"), "a:4294967295:4294967295: runtime error [E-PANIC]: oops\n") ||
      !trap(fixture(0, "panicAt", 0, 0, "a"), "runtime error [E-PANIC]: oops\n") ||
      !trap(fixture(0, "indexErrorAtSite", 1, 0, "b"), "b:4294967295:4294967295: runtime error [E-INDEX-OOB]: index -3 out of bounds\n") ||
      !trap(fixture(0, "indexErrorAtSite", 0, 0, "b"), "runtime error [E-INDEX-OOB]: index -3 out of bounds\n")) goto fail;
  for (enum call_route route = native_apply; route <= native_tail_apply; ++route) {
    if (!trap_via(fixture(0, "panicAt", 0, 0, "callback.mdk"), route,
                  "library.mdk:17:3: runtime error [E-PANIC]: oops\n") ||
        !trap_via(fixture(0, "panicAt", 1, 0, "callback.mdk"), route,
                  "callback.mdk:4294967295:4294967295: runtime error [E-PANIC]: oops\n") ||
        !trap_via(fixture(0, "indexErrorAtSite", 0, 0, "callback.mdk"), route,
                  "library.mdk:17:3: runtime error [E-INDEX-OOB]: index -3 out of bounds\n") ||
        !trap_via(fixture(0, "indexErrorAtSite", 1, 0, "callback.mdk"), route,
                  "callback.mdk:4294967295:4294967295: runtime error [E-INDEX-OOB]: index -3 out of bounds\n") ||
        !trap_via(fixture(MDK_BC_RETURN, NULL, 0, 0, "callback.mdk"), route,
                  "decoy.mdk:4294967295:4294967295: runtime error [E-NONEXHAUSTIVE-MATCH]: non-exhaustive match\n")) goto fail;
  }
  return 0;
fail:
  fputs("VM source-location regression failed\n", stderr); return 1;
}
