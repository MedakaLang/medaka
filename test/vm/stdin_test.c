#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#define _POSIX_C_SOURCE 200809L
#include "medaka_abi.h"
#include "vm/externs.h"
#include "vm/value.h"
#include <errno.h>
#include <gc.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static const mdk_vm_extern *external(const char *name) {
  const mdk_vm_extern *call = mdk_vm_extern_find((const unsigned char *)name, strlen(name));
  return call && call->arity == 1 ? call : NULL;
}
static int string_is(mdk_vm_word value, const char *bytes, size_t length) {
  mdk_vm_word *cell = mdk_vm_cell(value, 3);
  return cell && mdk_vm_string(value) && cell[1] == (mdk_vm_word)length &&
    !memcmp((const unsigned char *)cell + MDK_STRING_BYTES_OFFSET, bytes, length);
}
static int some_string(mdk_vm_word value, const char *bytes, size_t length) {
  mdk_vm_word *cell = mdk_vm_cell(value, 2);
  return cell && cell[0] == MDK_TAG_SOME && string_is(cell[1], bytes, length);
}
static int invoke(const mdk_vm_extern *call, mdk_vm_word arg, mdk_vm_word *result) {
  return call && call->invoke(&arg, result, NULL);
}
static int malformed(const mdk_vm_extern *call, const mdk_vm_word *values, size_t count) {
  mdk_vm_word result;
  if (!call) return 0;
  for (size_t i = 0; i < count; ++i) if (call->invoke(&values[i], &result, NULL)) return 0;
  return 1;
}
static int lines_case(void) {
  const mdk_vm_extern *line = external("readLine"), *optional = external("readLineOpt");
  const mdk_vm_extern *all = external("readAll"), *exact = external("readExactly");
  const mdk_vm_extern *flush = external("flushStdout");
  mdk_vm_word fields[] = {3, 5};
  mdk_vm_word tuple = mdk_vm_make_cell(MDK_TUPLE_TAG, 2, fields);
  mdk_vm_word invalid_unit[] = {0, 2, 3, tuple}, invalid_int[] = {0, 2, tuple};
  if (!malformed(line, invalid_unit, 4) || !malformed(optional, invalid_unit, 4) ||
      !malformed(all, invalid_unit, 4) || !malformed(flush, invalid_unit, 4) ||
      !malformed(exact, invalid_int, 3)) return 0;
  mdk_vm_word out;
  if (!invoke(optional, 1, &out) || !some_string(out, "", 0)) return 0;
  const char middle[] = {'A', (char)0xc3, (char)0xa9, '\0', 'B'};
  if (!invoke(line, 1, &out) || !string_is(out, middle, sizeof(middle))) return 0;
  if (!invoke(optional, 1, &out) || !some_string(out, "tail", 4)) return 0;
  if (!invoke(optional, 1, &out) || out != MDK_TAG_NONE * 2 + 1) return 0;
  if (!invoke(line, 1, &out) || !string_is(out, "", 0)) return 0;
  if (!invoke(all, 1, &out) || !string_is(out, "", 0)) return 0;
  if (!invoke(exact, 1, &out) || !some_string(out, "", 0) ||
      !invoke(exact, -1, &out) || !some_string(out, "", 0)) return 0;
  return 1;
}
static int exact_case(void) {
  const mdk_vm_extern *exact = external("readExactly"), *all = external("readAll");
  mdk_vm_word out;
  if (!invoke(exact, 1, &out) || !some_string(out, "", 0) ||
      !invoke(exact, -1, &out) || !some_string(out, "", 0)) return 0;
  const char sushi[] = {(char)0xf0, (char)0x9f, (char)0x8d, (char)0xa3};
  const char znul[] = {'Z', '\0'};
  if (!invoke(exact, 9, &out) || !some_string(out, sushi, sizeof(sushi)) ||
      !invoke(exact, 5, &out) || !some_string(out, znul, sizeof(znul)) ||
      !invoke(exact, 5, &out) || out != MDK_TAG_NONE * 2 + 1 ||
      !invoke(all, 1, &out) || !string_is(out, "", 0)) return 0;
  return 1;
}
static int all_case(void) {
  const mdk_vm_extern *all = external("readAll");
  const char input[] = {'x', '\0', (char)0xc3, (char)0xa9, '\n'};
  mdk_vm_word out;
  return invoke(all, 1, &out) && string_is(out, input, sizeof(input)) &&
    invoke(all, 1, &out) && string_is(out, "", 0);
}
static int flush_case(void) {
  const mdk_vm_extern *flush = external("flushStdout");
  mdk_vm_word out;
  if (setvbuf(stdout, NULL, _IOFBF, 1024) != 0 || fputs("flush-marker", stdout) < 0) return 0;
  return invoke(flush, 1, &out) && out == 1;
}
static int write_all(int fd, const unsigned char *bytes, size_t length) {
  while (length) {
    ssize_t n = write(fd, bytes, length);
    if (n < 0) { if (errno == EINTR) continue; return 0; }
    if (n == 0) return 0;
    bytes += n; length -= (size_t)n;
  }
  return 1;
}
static int isolated(const unsigned char *input, size_t length, int (*test)(void),
                    const char *expected, size_t expected_length) {
  int in[2], out[2];
  if (pipe(in)) return 0;
  if (pipe(out)) { close(in[0]); close(in[1]); return 0; }
  if (!write_all(in[1], input, length) || fflush(NULL)) {
    close(in[0]); close(in[1]); close(out[0]); close(out[1]); return 0;
  }
  close(in[1]);
  GC_atfork_prepare();
  pid_t child = fork();
  if (child == 0) {
    GC_atfork_child();
    if (dup2(in[0], STDIN_FILENO) < 0 || dup2(out[1], STDOUT_FILENO) < 0) _exit(2);
    close(in[0]); close(out[0]); close(out[1]); clearerr(stdin);
    _exit(test() ? 0 : 1);
  }
  GC_atfork_parent();
  close(in[0]); close(out[1]);
  if (child < 0) { close(out[0]); return 0; }
  unsigned char observed[64]; size_t used = 0; int read_ok = 1;
  while (used < sizeof(observed)) {
    ssize_t n = read(out[0], observed + used, sizeof(observed) - used);
    if (n < 0) { if (errno == EINTR) continue; read_ok = 0; break; }
    if (n == 0) break;
    used += (size_t)n;
  }
  close(out[0]);
  int status;
  while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return 0;
  return read_ok && WIFEXITED(status) && WEXITSTATUS(status) == 0 && used == expected_length &&
    !memcmp(observed, expected, expected_length);
}
int vm_stdin_tests(void) {
  const unsigned char lines[] = {'\n', 'A', 0xc3, 0xa9, 0, 'B', '\n', 't', 'a', 'i', 'l'};
  const unsigned char exact[] = {0xf0, 0x9f, 0x8d, 0xa3, 'Z', 0, 'Q'};
  const unsigned char all[] = {'x', 0, 0xc3, 0xa9, '\n'};
  if (!isolated(lines, sizeof(lines), lines_case, "", 0) ||
      !isolated(exact, sizeof(exact), exact_case, "", 0) ||
      !isolated(all, sizeof(all), all_case, "", 0) ||
      !isolated(NULL, 0, flush_case, "flush-marker", 12)) {
    fputs("VM stdin adapter regression failed\n", stderr);
    return 1;
  }
  return 0;
}
