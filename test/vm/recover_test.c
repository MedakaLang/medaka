#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#define _POSIX_C_SOURCE 200809L
#include "medaka_runtime.h"
#include <errno.h>
#include <gc.h>
#include <setjmp.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern long long mdk_str_lit(const char *, long long);

/* Each scenario runs in a forked child with its stderr captured, because the
   behavior under test is where a coded runtime error is written and whether
   the process lives on. A scenario returns 0 when its own checks held. */
typedef struct {
  const char *name;
  int (*run)(void);
  int exit_code;
  const char *diagnostic;
} recover_case;

static const char *const div_zero = "runtime error [E-DIV-ZERO]: division by zero";
static const char *const mod_zero = "runtime error [E-MOD-ZERO]: modulo by zero";

static int report_of_a_coded_abort(void) {
  struct mdk_recover_scope scope;
  mdk_recover_enter(&scope);
  if (!setjmp(scope.resume)) mdk_div_zero_source(NULL);
  mdk_recover_leave(&scope);
  /* The report is the text the process would have printed, without its
     closing newline. */
  return strcmp(scope.text, div_zero) || scope.size != strlen(div_zero);
}

static int report_of_a_verbatim_panic(void) {
  struct mdk_recover_scope scope;
  mdk_recover_enter(&scope);
  if (!setjmp(scope.resume)) mdk_panic_source(mdk_str_lit("\001already formatted", 18), NULL);
  mdk_recover_leave(&scope);
  return strcmp(scope.text, "already formatted");
}

static int a_second_scope_after_a_resume(void) {
  struct mdk_recover_scope first, second;
  mdk_recover_enter(&first);
  if (!setjmp(first.resume)) mdk_div_zero_source(NULL);
  mdk_recover_leave(&first);
  mdk_recover_enter(&second);
  if (!setjmp(second.resume)) mdk_mod_zero_source(NULL);
  mdk_recover_leave(&second);
  return strcmp(first.text, div_zero) || strcmp(second.text, mod_zero);
}

static int nested_scope_restores_the_outer_one(void) {
  struct mdk_recover_scope outer, inner;
  volatile int stage = 0;
  mdk_recover_enter(&outer);
  if (setjmp(outer.resume)) {
    mdk_recover_leave(&outer);
    return stage != 1 || strcmp(outer.text, mod_zero);
  }
  mdk_recover_enter(&inner);
  if (setjmp(inner.resume)) {
    mdk_recover_leave(&inner);
    if (strcmp(inner.text, div_zero)) return 1;
    stage = 1;
    /* The inner scope is gone, so the outer one takes this error. */
    mdk_mod_zero_source(NULL);
    return 1;
  }
  mdk_div_zero_source(NULL);
  return 1;
}

static int no_scope_ever(void) {
  mdk_div_zero_source(NULL);
  return 1;
}

static int abort_after_the_scope_was_left(void) {
  struct mdk_recover_scope scope;
  mdk_recover_enter(&scope);
  mdk_recover_leave(&scope);
  mdk_div_zero_source(NULL);
  return 1;
}

static const recover_case cases[] = {
  {"coded abort report", report_of_a_coded_abort, 0, ""},
  {"verbatim panic report", report_of_a_verbatim_panic, 0, ""},
  {"second scope after a resume", a_second_scope_after_a_resume, 0, ""},
  {"nested scopes", nested_scope_restores_the_outer_one, 0, ""},
  {"no scope", no_scope_ever, 1, "runtime error [E-DIV-ZERO]: division by zero\n"},
  {"scope already left", abort_after_the_scope_was_left, 1, "runtime error [E-DIV-ZERO]: division by zero\n"},
};

static int collect(int fd, char *buf, size_t size, size_t *used) {
  *used = 0;
  for (;;) {
    char extra;
    void *dest = *used < size ? buf + *used : &extra;
    size_t cap = *used < size ? size - *used : 1;
    ssize_t n = read(fd, dest, cap);
    if (n < 0) { if (errno == EINTR) continue; return 0; }
    if (!n) return 1;
    if (*used == size) return 0;
    *used += (size_t)n;
  }
}

static int run_case(const recover_case *test) {
  int err[2];
  if (pipe(err)) return 0;
  if (fflush(NULL)) { close(err[0]); close(err[1]); return 0; }
  GC_atfork_prepare();
  pid_t child = fork();
  if (child == 0) {
    GC_atfork_child();
    if (dup2(err[1], STDERR_FILENO) < 0) _exit(120);
    close(err[0]); close(err[1]);
    _exit(test->run());
  }
  GC_atfork_parent();
  close(err[1]);
  if (child < 0) { close(err[0]); return 0; }
  char stderr_buf[256]; size_t stderr_len;
  int ok = collect(err[0], stderr_buf, sizeof(stderr_buf), &stderr_len);
  close(err[0]);
  int status;
  while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return 0;
  return ok && WIFEXITED(status) && WEXITSTATUS(status) == test->exit_code &&
    stderr_len == strlen(test->diagnostic) && !memcmp(stderr_buf, test->diagnostic, stderr_len);
}

int vm_recover_tests(void) {
  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
    if (!run_case(&cases[i])) {
      fprintf(stderr, "VM recover scope case '%s' failed\n", cases[i].name);
      return 1;
    }
  }
  return 0;
}
