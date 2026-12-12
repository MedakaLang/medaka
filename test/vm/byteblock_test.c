#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#define _POSIX_C_SOURCE 200809L
#include "medaka_abi.h"
#include "vm/externs.h"
#include "vm/value.h"
#include <gc.h>
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern long long mdk_str_lit(const char *, long long);
extern long long mdk_array_make(long long, long long);

static int invoke(const char *name, unsigned arity, const mdk_vm_word *args, mdk_vm_word *out) {
  const mdk_vm_extern *call = mdk_vm_extern_find((const unsigned char *)name, strlen(name));
  return call && call->arity == arity && call->invoke(args, out, NULL);
}
static int is_block(mdk_vm_word word, const unsigned char *bytes, size_t length) {
  mdk_vm_word *cell = mdk_vm_cell(word, 2);
  return cell && cell[0] == MDK_BYTEBLOCK_TAG && cell[1] == (mdk_vm_word)length &&
    GC_size(cell) >= 2 * sizeof(*cell) + length &&
    !memcmp((const unsigned char *)cell + 2 * sizeof(*cell), bytes, length);
}
static int is_string(mdk_vm_word word, const char *bytes, size_t length) {
  mdk_vm_word *cell = mdk_vm_cell(word, 3);
  return cell && mdk_vm_string(word) && cell[1] == (mdk_vm_word)length &&
    !memcmp((const unsigned char *)cell + MDK_STRING_BYTES_OFFSET, bytes, length);
}
static int cases(void) {
  mdk_vm_word out, arg[5] = {1, 1, 1, 1, 1};
  if (!invoke("byteBlockMake", 1, arg, &out) || !is_block(out, (const unsigned char *)"", 0)) return 0;
  arg[0] = 9;
  if (!invoke("byteBlockMake", 1, arg, &out)) return 0;
  mdk_vm_word block = out;
  const unsigned char zeros[] = {0, 0, 0, 0};
  if (!is_block(block, zeros, sizeof(zeros))) return 0;
  arg[0] = block;
  if (!invoke("byteBlockLength", 1, arg, &out) || out != 9) return 0;
  for (int i = 0; i < 4; ++i) {
    arg[0] = 2 * i + 1; arg[1] = 2 * (257 + i) + 1; arg[2] = block;
    if (!invoke("byteBlockSetUnsafe", 3, arg, &out) || out != 1) return 0;
  }
  const unsigned char initial[] = {1, 2, 3, 4};
  if (!is_block(block, initial, sizeof(initial))) return 0;
  arg[0] = 5; arg[1] = block;
  if (!invoke("byteBlockGetUnsafe", 2, arg, &out) || out != 7) return 0;
  arg[0] = -1;
  if (invoke("byteBlockGetUnsafe", 2, arg, &out)) return 0;
  arg[0] = 9;
  if (invoke("byteBlockGetUnsafe", 2, arg, &out)) return 0;
  arg[0] = 9; arg[1] = 3; arg[2] = block;
  if (invoke("byteBlockSetUnsafe", 3, arg, &out) || !is_block(block, initial, 4)) return 0;
  arg[0] = 7; arg[1] = block;
  if (!invoke("byteBlockCopyUnsafe", 2, arg, &out)) return 0;
  mdk_vm_word copy = out;
  if (!is_block(copy, initial, 3) || copy == block) return 0;
  arg[0] = 11;
  if (invoke("byteBlockCopyUnsafe", 2, arg, &out)) return 0;
  arg[0] = -1;
  if (invoke("byteBlockCopyUnsafe", 2, arg, &out)) return 0;
  arg[0] = block; arg[1] = 1; arg[2] = block; arg[3] = 3; arg[4] = 7;
  if (!invoke("byteBlockBlit", 5, arg, &out) || out != 1) return 0;
  const unsigned char right[] = {1, 1, 2, 3};
  if (!is_block(block, right, 4) || !is_block(copy, initial, 3)) return 0;
  arg[1] = 3; arg[3] = 1;
  if (!invoke("byteBlockBlit", 5, arg, &out)) return 0;
  const unsigned char left[] = {1, 2, 3, 3};
  if (!is_block(block, left, 4)) return 0;
  arg[1] = -1;
  if (invoke("byteBlockBlit", 5, arg, &out) || !is_block(block, left, 4)) return 0;
  arg[1] = 1; arg[3] = 7; arg[4] = 5;
  if (invoke("byteBlockBlit", 5, arg, &out) || !is_block(block, left, 4)) return 0;
  arg[1] = 9; arg[3] = 9; arg[4] = 1;
  if (!invoke("byteBlockBlit", 5, arg, &out) || out != 1 || !is_block(block, left, 4)) return 0;
  arg[0] = 1; arg[1] = block;
  if (!invoke("byteBlockCopyUnsafe", 2, arg, &out) || !is_block(out, (const unsigned char *)"", 0)) return 0;
  const mdk_vm_word extremes[] = {LLONG_MAX, LLONG_MIN + 1};
  for (size_t i = 0; i < 2; ++i) {
    arg[0] = extremes[i]; arg[1] = block;
    if (invoke("byteBlockGetUnsafe", 2, arg, &out) || invoke("byteBlockCopyUnsafe", 2, arg, &out)) return 0;
    arg[1] = 1; arg[2] = block;
    if (invoke("byteBlockSetUnsafe", 3, arg, &out)) return 0;
    arg[0] = block; arg[1] = extremes[i]; arg[2] = block; arg[3] = 1; arg[4] = 1;
    if (invoke("byteBlockBlit", 5, arg, &out)) return 0;
    arg[1] = 1; arg[3] = extremes[i];
    if (invoke("byteBlockBlit", 5, arg, &out)) return 0;
    arg[3] = 1; arg[4] = extremes[i];
    if (invoke("byteBlockBlit", 5, arg, &out) || !is_block(block, left, 4)) return 0;
  }
  arg[0] = block;
  if (!invoke("byteBlockToIntArray", 1, arg, &out)) return 0;
  mdk_vm_word *array = mdk_vm_cell(out, 5);
  if (!array || array[0] != 4 || array[1] != 3 || array[2] != 5 || array[3] != 7 || array[4] != 7) return 0;
  arg[0] = out;
  if (!invoke("byteBlockFromIntArray", 1, arg, &out) || !is_block(out, left, 4)) return 0;
  array[1] = 0;
  if (invoke("byteBlockFromIntArray", 1, arg, &out)) return 0;
  const char utf8[] = {'h', (char)0xc3, (char)0xa9, 0, 'x'};
  arg[0] = mdk_str_lit(utf8, sizeof(utf8));
  if (!invoke("byteBlockFromString", 1, arg, &out) || !is_block(out, (const unsigned char *)utf8, sizeof(utf8))) return 0;
  arg[0] = out;
  if (!invoke("byteBlockToString", 1, arg, &out) || !is_string(out, utf8, sizeof(utf8))) return 0;
  const char lossy[] = {'a', (char)0xef, (char)0xbf, (char)0xbd, 'b'};
  arg[0] = 7;
  if (!invoke("byteBlockMake", 1, arg, &out)) return 0;
  mdk_vm_word invalid_utf8 = out;
  const unsigned char raw[] = {'a', 0xff, 'b'};
  for (int i = 0; i < 3; ++i) {
    arg[0] = 2 * i + 1; arg[1] = 2 * raw[i] + 1; arg[2] = invalid_utf8;
    if (!invoke("byteBlockSetUnsafe", 3, arg, &out)) return 0;
  }
  arg[0] = invalid_utf8;
  if (!invoke("byteBlockToString", 1, arg, &out) || !is_string(out, lossy, sizeof(lossy))) return 0;
  arg[0] = mdk_str_lit("abc", 3);
  if (!invoke("byteBlockFromString", 1, arg, &out)) return 0;
  arg[0] = out;
  static const unsigned char sha[] = {0xba,0x78,0x16,0xbf,0x8f,0x01,0xcf,0xea,0x41,0x41,0x40,0xde,0x5d,0xae,0x22,0x23,0xb0,0x03,0x61,0xa3,0x96,0x17,0x7a,0x9c,0xb4,0x10,0xff,0x61,0xf2,0x00,0x15,0xad};
  if (!invoke("sha256Native", 1, arg, &out) || !is_block(out, sha, sizeof(sha))) return 0;
  mdk_vm_word *forged = GC_malloc_atomic(32);
  if (!forged) return 0;
  forged[0] = MDK_BYTEBLOCK_TAG; forged[1] = -1; arg[0] = (mdk_vm_word)(uintptr_t)forged;
  if (invoke("byteBlockLength", 1, arg, &out) || invoke("sha256Native", 1, arg, &out)) return 0;
  forged[1] = 1000;
  if (invoke("byteBlockLength", 1, arg, &out) || invoke("sha256Native", 1, arg, &out)) return 0;
  forged[0] = 0; forged[1] = 0;
  if (invoke("byteBlockLength", 1, arg, &out)) return 0;
  arg[0] = mdk_array_make(3, 1);
  if (invoke("byteBlockLength", 1, arg, &out)) return 0;
  arg[0] = 0;
  return !invoke("byteBlockLength", 1, arg, &out);
}
static int negative_make(void) {
  int fd[2];
  if (pipe(fd) || fflush(NULL)) return 0;
  GC_atfork_prepare();
  pid_t child = fork();
  if (child == 0) {
    GC_atfork_child();
    if (dup2(fd[1], STDERR_FILENO) < 0) _exit(2);
    close(fd[0]); close(fd[1]);
    mdk_vm_word input = -1, out;
    _exit(invoke("byteBlockMake", 1, &input, &out) ? 3 : 4);
  }
  GC_atfork_parent(); close(fd[1]);
  if (child < 0) { close(fd[0]); return 0; }
  char data[128]; size_t used = 0;
  while (used < sizeof(data)) {
    ssize_t n = read(fd[0], data + used, sizeof(data) - used);
    if (n < 0) { if (errno == EINTR) continue; close(fd[0]); return 0; }
    if (!n) break;
    used += (size_t)n;
  }
  close(fd[0]);
  int status;
  while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return 0;
  const char *expected = "runtime error [E-PANIC]: byteBlockMake: invalid buffer length\n";
  return WIFEXITED(status) && WEXITSTATUS(status) == 1 && used == strlen(expected) &&
    !memcmp(data, expected, used);
}
static int binary_stdout(void) {
  int fd[2];
  if (pipe(fd) || fflush(NULL)) return 0;
  GC_atfork_prepare();
  pid_t child = fork();
  if (child == 0) {
    GC_atfork_child();
    if (dup2(fd[1], STDOUT_FILENO) < 0) _exit(2);
    close(fd[0]); close(fd[1]);
    mdk_vm_word arg[3] = {1, 1, 1}, empty, out, block;
    if (!invoke("byteBlockMake", 1, arg, &empty)) _exit(3);
    arg[0] = 7;
    if (!invoke("byteBlockMake", 1, arg, &block)) _exit(3);
    const unsigned char bytes[] = {'A', 0, 0xff};
    for (int i = 0; i < 3; ++i) {
      arg[0] = 2 * i + 1; arg[1] = 2 * bytes[i] + 1; arg[2] = block;
      if (!invoke("byteBlockSetUnsafe", 3, arg, &out)) _exit(3);
    }
    arg[0] = empty;
    if (!invoke("byteBlockWriteStdout", 1, arg, &out) || out != 1) _exit(3);
    arg[0] = block;
    if (!invoke("byteBlockWriteStdout", 1, arg, &out) || out != 1 || fflush(stdout)) _exit(3);
    _exit(0);
  }
  GC_atfork_parent(); close(fd[1]);
  if (child < 0) { close(fd[0]); return 0; }
  unsigned char data[16]; size_t used = 0;
  while (used < sizeof(data)) {
    ssize_t n = read(fd[0], data + used, sizeof(data) - used);
    if (n < 0) { if (errno == EINTR) continue; close(fd[0]); return 0; }
    if (!n) break;
    used += (size_t)n;
  }
  close(fd[0]);
  int status;
  while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return 0;
  const unsigned char expected[] = {'A', 0, 0xff};
  return WIFEXITED(status) && WEXITSTATUS(status) == 0 && used == sizeof(expected) &&
    !memcmp(data, expected, sizeof(expected));
}
/* Text printed before the call reaches the shared pipe first; the bytes then
   arrive unchanged, and an empty block adds none. */
static int binary_stderr(void) {
  int fd[2];
  if (pipe(fd) || fflush(NULL)) return 0;
  GC_atfork_prepare();
  pid_t child = fork();
  if (child == 0) {
    GC_atfork_child();
    if (dup2(fd[1], STDOUT_FILENO) < 0 || dup2(fd[1], STDERR_FILENO) < 0) _exit(2);
    close(fd[0]); close(fd[1]);
    mdk_vm_word arg[3] = {1, 1, 1}, empty, out, block;
    if (!invoke("byteBlockMake", 1, arg, &empty)) _exit(3);
    arg[0] = 7;
    if (!invoke("byteBlockMake", 1, arg, &block)) _exit(3);
    const unsigned char bytes[] = {'A', 0, 0xff};
    for (int i = 0; i < 3; ++i) {
      arg[0] = 2 * i + 1; arg[1] = 2 * bytes[i] + 1; arg[2] = block;
      if (!invoke("byteBlockSetUnsafe", 3, arg, &out)) _exit(3);
    }
    arg[0] = mdk_str_lit("x", 1);
    if (!invoke("putStr", 1, arg, &out)) _exit(3);
    arg[0] = empty;
    if (!invoke("byteBlockWriteStderr", 1, arg, &out) || out != 1) _exit(3);
    arg[0] = block;
    if (!invoke("byteBlockWriteStderr", 1, arg, &out) || out != 1) _exit(3);
    _exit(0);
  }
  GC_atfork_parent(); close(fd[1]);
  if (child < 0) { close(fd[0]); return 0; }
  unsigned char data[16]; size_t used = 0;
  while (used < sizeof(data)) {
    ssize_t n = read(fd[0], data + used, sizeof(data) - used);
    if (n < 0) { if (errno == EINTR) continue; close(fd[0]); return 0; }
    if (!n) break;
    used += (size_t)n;
  }
  close(fd[0]);
  int status;
  while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return 0;
  const unsigned char expected[] = {'x', 'A', 0, 0xff};
  return WIFEXITED(status) && WEXITSTATUS(status) == 0 && used == sizeof(expected) &&
    !memcmp(data, expected, sizeof(expected));
}
int vm_byteblock_tests(void) {
  if (cases() && negative_make() && binary_stdout() && binary_stderr()) return 0;
  fputs("VM byte-block adapter regression failed\n", stderr);
  return 1;
}
