#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#define _POSIX_C_SOURCE 200809L
#include "medaka_abi.h"
#include "medaka_runtime.h"
#include "vm/enter.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include <errno.h>
#include <gc.h>
#include <stdint.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern long long mdk_str_lit(const char *, long long);
extern long long mdk_array_make(long long, long long);
extern _Noreturn void mdk_exit(long long);

static void byte(unsigned char *b, size_t *n, unsigned v) { b[(*n)++] = (unsigned char)v; }
static void word(unsigned char *b, size_t *n, uint32_t v) { for (int i = 0; i < 4; ++i) byte(b, n, v >> (8 * i)); }
static void blob(unsigned char *b, size_t *n, const char *s, size_t len) { word(b, n, (uint32_t)len); memcpy(b + *n, s, len); *n += len; }
static long long fixture(int mode, int initializer) {
  unsigned char b[512] = {'M','D','K','B'}; size_t n = 4;
  word(b, &n, MDK_BCO_FORMAT_VERSION); word(b, &n, MDK_BC_ISA_VERSION); word(b, &n, MDK_ABI_VERSION); blob(b, &n, "m", 1); byte(b, &n, 0); word(b, &n, 0);
  word(b, &n, 2); byte(b, &n, 0); byte(b, &n, 0); word(b, &n, mode == 3 ? 7 : mode == 2 ? 0 : 1); word(b, &n, 0);
  byte(b, &n, 1); const char msg[] = {1,'q','"','\n','\\'}; blob(b, &n, msg, sizeof(msg));
  word(b, &n, mode == 0 ? 0 : 1);
  if (mode) { byte(b, &n, 2); const char *name = mode == 3 ? "exit" : "panicAt"; blob(b, &n, name, strlen(name)); }
  word(b, &n, initializer ? 2 : 1); blob(b, &n, "main", 4); word(b, &n, 0); word(b, &n, 0); word(b, &n, 0);
  size_t length_at = n; word(b, &n, 0); size_t start = n;
  if (mode == 0) { byte(b, &n, MDK_BC_NIL); }
  else {
    byte(b, &n, MDK_BC_CONST); word(b, &n, 0);
    if (mode != 3) { byte(b, &n, MDK_BC_CONST); word(b, &n, 1); }
    byte(b, &n, MDK_BC_EXTERN_CALL); word(b, &n, 0); word(b, &n, mode == 3 ? 1 : 2); word(b, &n, 0);
  }
  byte(b, &n, MDK_BC_RETURN);
  uint32_t length = (uint32_t)(n - start); for (int i = 0; i < 4; ++i) b[length_at + i] = (unsigned char)(length >> (8 * i));
  if (initializer) {
    blob(b, &n, "entry", 5); word(b, &n, initializer == 2 ? 1 : 0);
    word(b, &n, initializer == 2 ? 1 : 0); word(b, &n, initializer == 3 ? 1 : 0);
    word(b, &n, 2); byte(b, &n, MDK_BC_NIL); byte(b, &n, MDK_BC_RETURN);
  }
  word(b, &n, 2); byte(b, &n, 0); byte(b, &n, 1); blob(b, &n, "x.mdk", 5);
  word(b, &n, 2); word(b, &n, 3); word(b, &n, 2); word(b, &n, 4);
  byte(b, &n, initializer ? 1 : 0); if (initializer) word(b, &n, 0);
  long long *block = mdk_alloc((long long)(16 + n)); block[0] = MDK_BYTEBLOCK_TAG; block[1] = (long long)n;
  memcpy(block + 2, b, n); return (long long)(uintptr_t)block;
}
static long long text(const char *s) { return mdk_str_lit(s, (long long)strlen(s)); }
static long long table(void) {
  long long *a = (long long *)(uintptr_t)mdk_array_make(5, 1);
  a[1] = text("{\"site\":0,\"code\":\"\1\",\"msg\":\"\2\"}");
  a[2] = text("{\"site\":1,\"code\":\"\1\",\"msg\":\"\2\"}");
  return (long long)(uintptr_t)a;
}
static long long execute(long long obj, long long args, long long entry, long long reports, long long fallback, long long envelope, long long clean) {
  return mdk_vm_execute_reported(obj, args, entry, reports, fallback, envelope, clean);
}
static int is_error(long long value) {
  long long *cell = mdk_vm_cell(value, 2); return cell && cell[0] == MDK_TAG_ERR;
}
static char *owned(const char *s) { size_t n = strlen(s) + 1; char *p = malloc(n); if (p) memcpy(p, s, n); return p; }
static void child_case(int mode) {
  long long reports = table(), fallback = text("{\"site\":\"fallback\",\"code\":\"\1\",\"msg\":\"\2\"}");
  long long envelope = text("{\"entries\":[\3]}"), clean = text(mode == 5 ? "" : "{\"entries\":[]}");
  long long nil = MDK_TAG_NIL * 2 + 1;
  if (mode == 15 || mode == 16) {
    long long *format = (long long *)(uintptr_t)mdk_array_make(5, 1);
    format[1] = text("\1range-v1");
    format[2] = text("{\"file\":\"\4\",\"start\":[\5,\6],\"end\":[\7,\10]}");
    (void)execute(fixture(mode == 15 ? 1 : 2, 0), nil, 1,
                  (long long)(uintptr_t)format, fallback, envelope, clean);
    _exit(120);
  }
  if (mode >= 9 && mode <= 12) {
    int init = mode == 11 ? 2 : mode == 12 ? 3 : 1;
    long long result = execute(fixture(1, init), nil, mode == 9 ? 199 : mode == 10 ? 1 : 3,
                               reports, fallback, envelope, clean);
    _exit(is_error(result) ? 0 : 124);
  }
  if (mode <= 5) {
    int kind = mode == 3 || mode == 5 ? 3 : mode == 2 ? 2 : 1;
    (void)execute(fixture(kind, mode == 4), nil, mode == 4 ? 3 : 1, reports, fallback, envelope, clean);
    _exit(120);
  }
  struct mdk_source_location *locations = malloc(2 * sizeof(*locations));
  char **entries = malloc(2 * sizeof(*entries));
  struct mdk_abort_scope outer = {0}, inner = {0};
  if (!locations || !entries) _exit(121);
  entries[0] = owned("{\"scope\":\"zero\",\"code\":\"\1\",\"msg\":\"\2\"}");
  entries[1] = owned("{\"scope\":\"outer\",\"code\":\"\1\",\"msg\":\"\2\"}");
  outer.envelope = owned("{\"entries\":[\3]}"); outer.fallback = owned("{\"scope\":\"fallback\",\"code\":\"\1\",\"msg\":\"\2\"}");
  outer.clean = owned(""); outer.entries = (const char *const *)entries;
  outer.source_base = (uintptr_t)locations; outer.source_count = 2;
  inner.envelope = owned("wrong-inner"); inner.fallback = owned("wrong-inner"); inner.clean = owned("");
  if (mode == 17) outer.located = owned("{\"file\":\"\4\",\"start\":[\5,\6],\"end\":[\7,\10]}");
  mdk_abort_scope_enter(&outer); mdk_abort_scope_enter(&inner); mdk_abort_scope_leave(&inner);
  if (mode == 13) { (void)GC_get_oom_fn()(123); _exit(125); }
  if (mode == 14) { raise(SIGSEGV); _exit(126); }
  if (mode == 7) {
    long long badtable = mdk_array_make(1, 1);
    if (!is_error(execute(0, nil, 1, reports, fallback, envelope, clean)) ||
        !is_error(execute(fixture(0, 0), nil, 0, reports, fallback, envelope, clean)) ||
        !is_error(execute(fixture(0, 0), nil, 1, badtable, fallback, envelope, clean)) ||
        !is_error(execute(fixture(0, 0), nil, 1, reports, 0, envelope, clean))) _exit(122);
  }
  if (mode == 17) {
    const char name[] = "f\"é.mdk";
    struct mdk_source_location elsewhere = {name, sizeof(name) - 1, 3, 5, 6, 1};
    mdk_panic_source(text("foreign"), &elsewhere);
  }
  struct mdk_source_location foreign = {0};
  mdk_panic_source(text("quoted\"\n"), mode == 8 ? &foreign : &locations[1]);
}
static int isolated(int mode, int expected_status, const char *expected) {
  int fd[2]; if (pipe(fd) || fflush(NULL)) return 0;
  GC_atfork_prepare(); pid_t child = fork();
  if (!child) { GC_atfork_child(); if (dup2(fd[1], STDERR_FILENO) < 0) _exit(123); close(fd[0]); close(fd[1]); child_case(mode); }
  GC_atfork_parent(); close(fd[1]); if (child < 0) { close(fd[0]); return 0; }
  char data[1024]; size_t used = 0;
  while (used < sizeof(data)) { ssize_t n = read(fd[0], data + used, sizeof(data) - used); if (n < 0) { if (errno == EINTR) continue; close(fd[0]); return 0; } if (!n) break; used += (size_t)n; }
  close(fd[0]); int status; while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return 0;
  if (!WIFEXITED(status) || WEXITSTATUS(status) != expected_status || used != strlen(expected) || memcmp(data, expected, used)) {
    fprintf(stderr, "VM report mode %d mismatch (status %d): %.*s\n", mode, status, (int)used, data); return 0;
  }
  return 1;
}
int vm_json_report_tests(void) {
  const char *located = "{\"entries\":[{\"site\":1,\"code\":\"E-PANIC\",\"msg\":\"\\u0001q\\\"\\n\\\\\"}]}\n";
  const char *fallback = "{\"entries\":[{\"site\":\"fallback\",\"code\":\"E-PANIC\",\"msg\":\"\\u0001q\\\"\\n\\\\\"}]}\n";
  const char *outer = "{\"entries\":[{\"scope\":\"outer\",\"code\":\"E-PANIC\",\"msg\":\"quoted\\\"\\n\"}]}\n";
  const char *foreign = "{\"entries\":[{\"scope\":\"fallback\",\"code\":\"E-PANIC\",\"msg\":\"quoted\\\"\\n\"}]}\n";
  const char *oom = "{\"entries\":[{\"scope\":\"fallback\",\"code\":\"E-OUT-OF-MEMORY\",\"msg\":\"out of memory (could not allocate 123 bytes)\"}]}\n";
  const char *signal = "{\"entries\":[{\"scope\":\"fallback\",\"code\":\"E-FATAL-SIGNAL\",\"msg\":\"fatal memory fault (segmentation fault)\"}]}\n";
  if (isolated(1, 1, located) && isolated(2, 1, fallback) && isolated(3, 7, "{\"entries\":[]}\n") &&
      isolated(4, 1, located) && isolated(5, 7, "") && isolated(6, 1, outer) &&
      isolated(7, 1, outer) && isolated(8, 1, foreign) && isolated(9, 0, "") &&
      isolated(10, 0, "") && isolated(11, 0, "") && isolated(12, 0, "") &&
      isolated(13, 1, oom) && isolated(14, 139, signal) &&
      isolated(15, 1, "{\"entries\":[{\"file\":\"x.mdk\",\"start\":[1,3],\"end\":[1,4]}]}\n") &&
      isolated(16, 1, fallback) &&
      isolated(17, 1, "{\"entries\":[{\"file\":\"f\\\"é.mdk\",\"start\":[2,5],\"end\":[5,1]}]}\n")) return 0;
  fputs("VM JSON report regression failed\n", stderr); return 1;
}
