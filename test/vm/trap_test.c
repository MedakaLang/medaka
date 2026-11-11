#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#define _POSIX_C_SOURCE 200809L
#include "vm/externs.h"
#include "vm/value.h"
#include <errno.h>
#include <gc.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern long long mdk_str_lit(const char *, long long);

typedef struct {
  const char *name;
  unsigned arity;
  int message_arg;
  int site_arg;
  int exit_code;
  const char *diagnostic;
} trap_case;

static const trap_case cases[] = {
  {"panic", 1, 0, -1, 1, "runtime error [E-PANIC]: hé\n"},
  {"panicAt", 2, 1, 0, 1, "runtime error [E-PANIC]: hé\n"},
  {"indexError", 1, 0, -1, 1, "runtime error [E-INDEX-OOB]: hé\n"},
  {"indexErrorAt", 1, -1, -1, 1, "runtime error [E-INDEX-OOB]: index -3 out of bounds\n"},
  {"indexErrorAtSite", 2, -1, 0, 1, "runtime error [E-INDEX-OOB]: index -3 out of bounds\n"},
  {"sliceError", 2, -1, -1, 1, "runtime error [E-SLICE-OOB]: slice [-3..7] out of bounds\n"},
  {"exit", 1, -1, -1, 7, ""},
};

static const mdk_vm_extern *external(const trap_case *test) {
  const mdk_vm_extern *call = mdk_vm_extern_find((const unsigned char *)test->name, strlen(test->name));
  return call && call->arity == test->arity ? call : NULL;
}
static void arguments(const trap_case *test, mdk_vm_word args[2]) {
  args[0] = -5; /* Int -3 */
  args[1] = 15; /* Int 7 */
  if (test->site_arg >= 0) {
    args[test->site_arg] = 199; /* ignored Int site */
    if (test->message_arg < 0) args[1] = -5;
  }
  if (test->message_arg >= 0) args[test->message_arg] = mdk_str_lit("hé", 3);
  if (!strcmp(test->name, "exit")) args[0] = 15;
}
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
static int run_case(const trap_case *test, int invalid_arg) {
  int out[2], err[2];
  if (pipe(out)) return 0;
  if (pipe(err)) { close(out[0]); close(out[1]); return 0; }
  if (fflush(NULL)) { close(out[0]); close(out[1]); close(err[0]); close(err[1]); return 0; }
  GC_atfork_prepare();
  pid_t child = fork();
  if (child == 0) {
    GC_atfork_child();
    if (dup2(out[1], STDOUT_FILENO) < 0 || dup2(err[1], STDERR_FILENO) < 0) _exit(120);
    close(out[0]); close(out[1]); close(err[0]); close(err[1]);
    const mdk_vm_extern *call = external(test);
    mdk_vm_word args[2], result;
    if (!call) _exit(121);
    arguments(test, args);
    if (invalid_arg >= 0) {
      args[invalid_arg] = test->message_arg == invalid_arg ? 3 : 0;
      _exit(call->invoke(args, &result, NULL) ? 122 : 0);
    }
    if (setvbuf(stdout, NULL, _IOFBF, 1024) || fputs("prefix", stdout) < 0) _exit(123);
    (void)call->invoke(args, &result, NULL);
    _exit(124);
  }
  GC_atfork_parent();
  close(out[1]); close(err[1]);
  if (child < 0) { close(out[0]); close(err[0]); return 0; }
  char stdout_buf[128], stderr_buf[256]; size_t stdout_len, stderr_len;
  int ok = collect(out[0], stdout_buf, sizeof(stdout_buf), &stdout_len);
  ok = collect(err[0], stderr_buf, sizeof(stderr_buf), &stderr_len) && ok;
  close(out[0]); close(err[0]);
  int status;
  while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return 0;
  const char *expected_out = invalid_arg < 0 ? "prefix" : "";
  const char *expected_err = invalid_arg < 0 ? test->diagnostic : "";
  int expected_code = invalid_arg < 0 ? test->exit_code : 0;
  return ok && WIFEXITED(status) && WEXITSTATUS(status) == expected_code &&
    stdout_len == strlen(expected_out) && !memcmp(stdout_buf, expected_out, stdout_len) &&
    stderr_len == strlen(expected_err) && !memcmp(stderr_buf, expected_err, stderr_len);
}
int vm_trap_tests(void) {
  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
    if (!run_case(&cases[i], -1)) {
      fprintf(stderr, "VM trap adapter %s behavior failed\n", cases[i].name); return 1;
    }
    for (unsigned j = 0; j < cases[i].arity; ++j) {
      if (!run_case(&cases[i], (int)j)) {
        fprintf(stderr, "VM trap adapter %s accepted malformed argument %u\n", cases[i].name, j); return 1;
      }
    }
  }
  return 0;
}
