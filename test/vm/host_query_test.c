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
static int random_cases(void) {
  const mdk_vm_extern *seed = external("setSeed"), *state = external("randomState");
  const mdk_vm_extern *restore = external("restoreRandomState"), *boolean = external("randomBool");
  const mdk_vm_extern *floating = external("randomFloat"), *character = external("randomChar");
  const mdk_vm_extern *integer = mdk_vm_extern_find((const unsigned char *)"randomInt", 9);
  mdk_vm_word result, saved, repeated;
  if (!seed || !state || !restore || !boolean || !floating || !character ||
      !integer || integer->arity != 2) return 0;
  const mdk_vm_word invalid[] = {0, 1, 2, 3, -1,
    mdk_vm_number(MDK_BC_KIND_FLOAT, 0), mdk_vm_number(MDK_BC_KIND_I64, UINT64_MAX)};
  for (size_t i = 0; i < sizeof(invalid) / sizeof(invalid[0]); ++i)
    if (invoke(restore, invalid[i], &result)) return 0;
  if (invoke(boolean, 3, &result) || invoke(floating, 3, &result) ||
      invoke(character, 3, &result) || invoke(state, 3, &result) ||
      invoke(seed, 2, &result)) return 0;
  mdk_vm_word all_bits = mdk_vm_number(MDK_BC_KIND_U64, UINT64_MAX);
  uint64_t bits;
  if (!invoke(restore, all_bits, &result) || result != 1 ||
      !invoke(state, 1, &result) ||
      !mdk_vm_number_bits(MDK_BC_KIND_U64, result, &bits) || bits != UINT64_MAX) return 0;
  if (!invoke(seed, 85, &result) || result != 1 || !invoke(state, 1, &saved)) return 0;
  GC_gcollect();
  mdk_vm_word bounds[] = {INT64_MIN + 1, INT64_MAX};
  if (!integer->invoke(bounds, &result, NULL) || result != -311201045053776597LL ||
      !invoke(restore, saved, &repeated) ||
      !integer->invoke(bounds, &repeated, NULL) || repeated != result) return 0;
  bounds[0] = 2;
  if (integer->invoke(bounds, &result, NULL)) return 0;
  if (!invoke(boolean, 1, &result) || (result != 1 && result != 3)) return 0;
  double value;
  if (!invoke(floating, 1, &result) || !boxed_double(result, &value) || value < -1 || value >= 1)
    return 0;
  return invoke(character, 1, &result) && (result & 1) && result >= 65 && result <= 253;
}
static int run_cases(void) {
  if (!random_cases()) return 0;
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
