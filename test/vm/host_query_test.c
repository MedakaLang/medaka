#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#define _POSIX_C_SOURCE 200809L
#include "medaka_abi.h"
#include "vm/externs.h"
#include "vm/number.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include <errno.h>
#include <gc.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern long long mdk_str_lit(const char *, long long);

static const mdk_vm_extern *external(const char *name) {
  const mdk_vm_extern *call = mdk_vm_extern_find((const unsigned char *)name, strlen(name));
  return call && call->arity == 1 ? call : NULL;
}
static int invoke(const mdk_vm_extern *call, mdk_vm_word arg, mdk_vm_word *result) {
  return call && call->invoke(&arg, result, NULL);
}
static int some_string(mdk_vm_word value, const char *expected, size_t size) {
  mdk_vm_word *cell = mdk_vm_cell(value, 2);
  if (!cell || cell[0] != MDK_TAG_SOME || !mdk_vm_string(cell[1])) return 0;
  mdk_vm_word *string = (mdk_vm_word *)(uintptr_t)cell[1];
  return string[1] == (mdk_vm_word)size &&
    !memcmp((const char *)string + MDK_STRING_BYTES_OFFSET, expected, size);
}
static int boxed_double(mdk_vm_word value, double *result) {
  uint64_t bits;
  if (!mdk_vm_number_bits(MDK_BC_KIND_FLOAT, value, &bits)) return 0;
  memcpy(result, &bits, sizeof(bits));
  return isfinite(*result);
}
static int run_cases(void) {
  const mdk_vm_extern *env = external("getEnv"), *path = external("executablePath");
  const mdk_vm_extern *wall = external("wallTimeSec"), *mono = external("monotonicSec");
  const mdk_vm_extern *sleep = external("sleepMs");
  if (!env || !path || !wall || !mono || !sleep) return 0;
  mdk_vm_word result;
  const mdk_vm_word invalid[] = {0, 2, 3};
  for (size_t i = 0; i < sizeof(invalid) / sizeof(invalid[0]); ++i) {
    if (invoke(env, invalid[i], &result) || invoke(path, invalid[i], &result) ||
        invoke(wall, invalid[i], &result) || invoke(mono, invalid[i], &result)) return 0;
  }
  if (invoke(sleep, 0, &result) || invoke(sleep, 2, &result)) return 0;
  const char *name = "MEDAKA_VM_HOST_QUERY_C_TEST";
  mdk_vm_word key = mdk_str_lit(name, (long long)strlen(name));
  if (unsetenv(name) || !invoke(env, key, &result) || result != MDK_TAG_NONE * 2 + 1) return 0;
  if (setenv(name, "", 1) || !invoke(env, key, &result) || !some_string(result, "", 0)) return 0;
  if (setenv(name, "hé🐟", 1) || !invoke(env, key, &result) || !some_string(result, "hé🐟", 7)) return 0;
  const char invalid_utf8[] = {'a', (char)0xff, 'b', 0};
  const char replacement[] = {'a', (char)0xef, (char)0xbf, (char)0xbd, 'b'};
  if (setenv(name, invalid_utf8, 1) || !invoke(env, key, &result) ||
      !some_string(result, replacement, sizeof(replacement))) return 0;
  if (!invoke(path, 1, &result) || !mdk_vm_string(result) ||
      ((mdk_vm_word *)(uintptr_t)result)[1] <= 0) return 0;
  double wall_value, before, after;
  if (!invoke(wall, 1, &result) || !boxed_double(result, &wall_value) ||
      !invoke(mono, 1, &result) || !boxed_double(result, &before)) return 0;
  if (!invoke(sleep, 1, &result) || result != 1 ||
      !invoke(sleep, -1, &result) || result != 1 ||
      !invoke(sleep, 3, &result) || result != 1) return 0;
  return invoke(mono, 1, &result) && boxed_double(result, &after) && after >= before;
}
int vm_host_query_tests(void) {
  if (fflush(NULL)) return 1;
  GC_atfork_prepare();
  pid_t child = fork();
  if (child == 0) { GC_atfork_child(); _exit(run_cases() ? 0 : 1); }
  GC_atfork_parent();
  if (child < 0) return 1;
  int status;
  while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return 1;
  if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
    fputs("VM host query adapter regression failed\n", stderr); return 1;
  }
  return 0;
}
