#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#define _POSIX_C_SOURCE 200809L
#include "medaka_runtime.h"
#include "vm/closure.h"
#include "vm/externs.h"
#include "vm/object.h"
#include "vm/opcodes.h"
#include "vm/value.h"
#include "vm/vm.h"
#include <errno.h>
#include <gc.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern long long mdk_read_file(long long, long long);
extern long long mdk_write_file(long long, long long, long long);

typedef struct { unsigned char bytes[1024]; size_t size; } object;
static void byte(object *o, unsigned value) { o->bytes[o->size++] = (unsigned char)value; }
static void word(object *o, uint32_t value) {
  for (unsigned i = 0; i < 4; ++i) byte(o, value >> (8 * i));
}
static void text(object *o, const char *s) {
  size_t n = strlen(s); word(o, (uint32_t)n); memcpy(o->bytes + o->size, s, n); o->size += n;
}
static unsigned function_number;
static void function(object *o, unsigned arity, unsigned captures, const unsigned char *code, size_t n) {
  char name[] = {(char)('a' + function_number++), 0};
  text(o, name); word(o, arity); word(o, arity); word(o, captures); word(o, (uint32_t)n);
  memcpy(o->bytes + o->size, code, n); o->size += n;
}
static object fixture(void) {
  object o = {{'M','D','K','B'}, 4};
  function_number = 0;
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  text(&o, "m"); byte(&o, 0); word(&o, 0);
  word(&o, 2); /* Int constants 0 and 1 */
  for (unsigned i = 0; i < 2; ++i) { byte(&o, 0); byte(&o, 0); word(&o, i); word(&o, 0); }
  word(&o, 2); /* validated extern and self-function references */
  byte(&o, 2); text(&o, "intToString");
  byte(&o, 0); word(&o, 10);
  word(&o, 11);
  const unsigned char wrapper[] = {
    MDK_BC_LOAD_SLOT, 0,0,0,0, MDK_BC_LOAD_SLOT, 1,0,0,0,
    MDK_BC_WITH_FILE_READ, MDK_BC_RETURN,
  };
  for (unsigned i = 0; i < 4; ++i) {
    unsigned char code[sizeof(wrapper)]; memcpy(code, wrapper, sizeof(code));
    code[10] = (unsigned char)(MDK_BC_WITH_FILE_READ + i);
    function(&o, 2, 0, code, i >= 2 ? sizeof(code) - 1 : sizeof(code));
  }
  const unsigned char observe[] = {
    MDK_BC_LOAD_SLOT, 0,0,0,0, MDK_BC_EXTERN_CALL, 0,0,0,0, 1,0,0,0, 0,0,0,0,
    MDK_BC_RETURN,
  };
  function(&o, 1, 0, observe, sizeof(observe));
  const unsigned char failure[] = {
    MDK_BC_LOAD_SLOT, 0,0,0,0, MDK_BC_FIELD_GET, 0,0,0,0, MDK_BC_RETURN,
  };
  function(&o, 1, 0, failure, sizeof(failure));
  const unsigned char nested[] = {
    MDK_BC_LOAD_CAPTURE, 0,0,0,0, MDK_BC_LOAD_CAPTURE, 1,0,0,0,
    MDK_BC_WITH_FILE_READ, MDK_BC_RETURN,
  };
  for (unsigned i = 0; i < 4; ++i) {
    unsigned char code[sizeof(nested)]; memcpy(code, nested, sizeof(code));
    code[10] = (unsigned char)(MDK_BC_WITH_FILE_READ + i);
    function(&o, 1, 2, code, i >= 2 ? sizeof(code) - 1 : sizeof(code));
  }
  /* Re-enter the same read grant in tail position until a captured Ref hits zero. */
  const unsigned char loop[] = {
    MDK_BC_LOAD_CAPTURE, 1,0,0,0, MDK_BC_CELL_GET,
    MDK_BC_TEST_LITERAL, 0,0,0,0, MDK_BC_BRANCH_FALSE, 35,0,0,0,
    MDK_BC_LOAD_SLOT, 0,0,0,0, MDK_BC_EXTERN_CALL, 0,0,0,0, 1,0,0,0, 0,0,0,0,
    MDK_BC_RETURN,
    MDK_BC_LOAD_CAPTURE, 1,0,0,0, MDK_BC_LOAD_CAPTURE, 1,0,0,0, MDK_BC_CELL_GET,
    MDK_BC_CONST, 1,0,0,0, MDK_BC_SUB_CHECKED, 0,0,0,0, 0,0,0,0, MDK_BC_CELL_SET,
    MDK_BC_LOAD_CAPTURE, 0,0,0,0, MDK_BC_LOAD_CAPTURE, 0,0,0,0,
    MDK_BC_LOAD_CAPTURE, 1,0,0,0, MDK_BC_CLOSURE, 1,0,0,0, 2,0,0,0,
    MDK_BC_TAIL_FILE_READ,
  };
  function(&o, 1, 2, loop, sizeof(loop));
  word(&o, 1); byte(&o, 0); byte(&o, 0);
  return o;
}

static struct {
  int depth, read_denied, write_denied;
  unsigned write_mask;
} expected;
static int outside(long long value) {
  mdk_vm_word *result = mdk_vm_cell(value, 2);
  if (!result || result[0] != MDK_TAG_ERR || !mdk_vm_string(result[1])) return 0;
  return strstr((const char *)(uintptr_t)(result[1] + MDK_STRING_BYTES_OFFSET),
                "outside the granted authority") != NULL;
}
static int byte_file_adapters(mdk_vm_word path, mdk_vm_word output, mdk_vm_word nil,
                              int read_denied, int write_denied) {
  const char *names[] = {"readFileBytes", "statFile", "writeFileBytes", "fileExists"};
  const mdk_vm_extern *calls[4];
  for (unsigned i = 0; i < 4; ++i) {
    calls[i] = mdk_vm_extern_find((const unsigned char *)names[i], strlen(names[i]));
    if (!calls[i] || calls[i]->arity != (i == 2 ? 3 : 2)) return 0;
  }
  mdk_vm_word result, empty = mdk_vm_make_cell(0, 0, NULL);
  mdk_vm_word read_args[] = {path, nil}, write_args[] = {output, empty, nil};
  if (!empty) return 0;
  for (unsigned i = 0; i < 2; ++i) {
    if (!calls[i]->invoke(read_args, &result, NULL) || outside(result) != read_denied) return 0;
    mdk_vm_word *cell = mdk_vm_cell(result, 2);
    if (!cell || (read_denied ? cell[0] != MDK_TAG_ERR :
        i == 1 ? cell[0] != MDK_TAG_OK : cell[0] != MDK_TAG_ERR)) return 0;
  }
  if (!calls[2]->invoke(write_args, &result, NULL) || outside(result) != write_denied) return 0;
  mdk_vm_word *cell = mdk_vm_cell(result, 2);
  if (!cell || cell[0] != (write_denied ? MDK_TAG_ERR : MDK_TAG_OK)) return 0;
  if (!read_denied && (!calls[3]->invoke(read_args, &result, NULL) || result != 3)) return 0;
  read_args[1] = 0;
  if (calls[0]->invoke(read_args, &result, NULL) || calls[1]->invoke(read_args, &result, NULL) ||
      calls[3]->invoke(read_args, &result, NULL)) return 0;
  write_args[2] = 0;
  if (calls[2]->invoke(write_args, &result, NULL)) return 0;
  write_args[2] = nil;
  write_args[1] = mdk_vm_make_cell(1, 1, &path);
  return write_args[1] && !calls[2]->invoke(write_args, &result, NULL);
}
static int observe(const mdk_vm_word *args, mdk_vm_word *result, const struct mdk_source_location *source) {
  (void)source;
  if (args[0] != 1) return 0;
  GC_gcollect();
  struct mdk_file_bound *scope = mdk_file_bound_checkpoint();
  int depth = 0; unsigned mask = 0;
  for (; scope; scope = scope->parent) {
    if (!mdk_vm_string_list(scope->grant) || depth >= 16) return 0;
    if (scope->kind == MDK_BOUND_WRITE) mask |= 1u << depth;
    ++depth;
  }
  long long nil = MDK_TAG_NIL * 2 + 1;
  long long root = mdk_runtime_string("/");
  long long null = mdk_runtime_string("/dev/null");
  long long empty = mdk_runtime_string("");
  long long read_result = mdk_read_file(root, nil);
  long long write_result = mdk_write_file(null, empty, nil);
  int read_denied = outside(read_result), write_denied = outside(write_result);
  if (!byte_file_adapters(root, null, nil, read_denied, write_denied)) return 0;
  mdk_vm_word *read_cell = mdk_vm_cell(read_result, 2);
  mdk_vm_word *write_cell = mdk_vm_cell(write_result, 2);
  if (!read_cell || read_cell[0] != MDK_TAG_ERR || !mdk_vm_string(read_cell[1]) ||
      (!read_denied && !strstr((const char *)(uintptr_t)(read_cell[1] + MDK_STRING_BYTES_OFFSET), "Is a directory")) ||
      !write_cell || (!write_denied && write_cell[0] != MDK_TAG_OK)) return 0;
  if (depth != expected.depth || mask != expected.write_mask ||
      read_denied != expected.read_denied || write_denied != expected.write_denied) return 0;
  *result = 85; return 1;
}
static const mdk_vm_extern observer = {"scope-test-observer", 1, observe, 0};
static mdk_vm_word grant(const char *path) {
  mdk_vm_word items[] = {mdk_runtime_string(path), MDK_TAG_NIL * 2 + 1};
  return mdk_vm_make_cell(MDK_TAG_CONS, 2, items);
}
static int file_exists_denied(void) {
  int channel[2];
  if (fflush(NULL) || pipe(channel)) return 0;
  GC_atfork_prepare();
  pid_t child = fork();
  if (child == 0) {
    GC_atfork_child(); close(channel[0]);
    if (dup2(channel[1], STDERR_FILENO) < 0) _exit(120);
    close(channel[1]);
    struct mdk_file_bound bound;
    const mdk_vm_extern *call = mdk_vm_extern_find((const unsigned char *)"fileExists", 10);
    mdk_vm_word args[] = {mdk_runtime_string("/"), MDK_TAG_NIL * 2 + 1}, result;
    if (!call || !mdk_file_bound_push(&bound, 0, grant("/dev/null"))) _exit(120);
    (void)call->invoke(args, &result, NULL);
    _exit(121);
  }
  GC_atfork_parent(); close(channel[1]);
  if (child < 0) { close(channel[0]); return 0; }
  char diagnostic[512]; size_t size = 0;
  while (size < sizeof(diagnostic) - 1) {
    ssize_t count = read(channel[0], diagnostic + size, sizeof(diagnostic) - 1 - size);
    if (count < 0 && errno == EINTR) continue;
    if (count <= 0) break;
    size += (size_t)count;
  }
  close(channel[0]); diagnostic[size] = 0;
  int status;
  while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return 0;
  return WIFEXITED(status) && WEXITSTATUS(status) == 1 &&
    strstr(diagnostic, "E-PANIC") && strstr(diagnostic, "outside the granted authority");
}
static int run(mdk_vm_program *program, unsigned wrapper, mdk_vm_word paths, mdk_vm_word thunk,
               int depth, unsigned write_mask, int read_denied, int write_denied, size_t max_frames) {
  mdk_vm_word callable = mdk_vm_closure_new(program, wrapper, NULL);
  mdk_vm_word args[] = {paths, thunk};
  mdk_vm_result result = {0}; mdk_vm_fault fault = {0};
  expected.depth = depth; expected.write_mask = write_mask;
  expected.read_denied = read_denied; expected.write_denied = write_denied;
  int ok = callable && mdk_vm_apply(callable, args, 2, (mdk_vm_limits){100000, 32, 1000000}, &result, &fault);
  if (ok) ok = result.value == 85 && result.peak_frames <= max_frames;
  if (!ok) fprintf(stderr, "file bound run failed: %s\n", fault.reason ? fault.reason : "incorrect result");
  mdk_vm_result_destroy(&result);
  return ok;
}
static int refused(mdk_vm_program *program, mdk_vm_word paths, mdk_vm_word thunk, const char *reason) {
  mdk_vm_word callable = mdk_vm_closure_new(program, 0, NULL), args[] = {paths, thunk};
  mdk_vm_result result = {0}; mdk_vm_fault fault;
  int ok = mdk_vm_apply(callable, args, 2, (mdk_vm_limits){100, 16, 1000}, &result, &fault);
  if (ok) mdk_vm_result_destroy(&result);
  return !ok && fault.reason && !strcmp(fault.reason, reason);
}
int vm_file_bound_tests(void) {
  if (!file_exists_denied()) return 1;
  object o = fixture(); mdk_vm_fault fault;
  mdk_vm_program *program = mdk_vm_load(o.bytes, o.size, &fault);
  struct mdk_file_bound *prior = mdk_file_bound_checkpoint(), existing;
  if (!program) { fprintf(stderr, "file-bound fixture: %s\n", fault.reason); return 1; }
  /* Replace one admitted extern only in this already-validated test program. */
  program->references[0].external = &observer;
  mdk_vm_word allow = grant("*"), deny = grant("/dev/null"), deny_write = grant("/"), nil = MDK_TAG_NIL * 2 + 1;
  mdk_vm_word thunk = mdk_vm_closure_new(program, 4, NULL);
  if (!allow || !deny || !deny_write || !thunk || prior) goto fail;
  for (unsigned i = 0; i < 4; ++i)
    if (!run(program, i, allow, thunk, 1, (i & 1) ? 1 : 0, 0, 0, 8) ||
        mdk_file_bound_checkpoint() != prior) goto fail;
  if (!run(program, 0, nil, thunk, 0, 0, 0, 0, 8)) goto fail;
  mdk_vm_word captures[] = {deny, thunk};
  mdk_vm_word inner_read = mdk_vm_closure_new(program, 6, captures);
  mdk_vm_word inner_tail_read = mdk_vm_closure_new(program, 8, captures);
  captures[0] = deny_write;
  mdk_vm_word inner_write = mdk_vm_closure_new(program, 7, captures);
  mdk_vm_word inner_tail_write = mdk_vm_closure_new(program, 9, captures);
  if (!run(program, 0, allow, inner_read, 2, 0, 1, 0, 10) ||
      !run(program, 2, allow, inner_tail_read, 2, 0, 1, 0, 10) ||
      !run(program, 0, allow, inner_write, 2, 1, 0, 1, 10) ||
      !run(program, 2, allow, inner_tail_write, 2, 1, 0, 1, 10)) goto fail;
  mdk_vm_word equivalent = grant("*");
  captures[0] = equivalent;
  mdk_vm_word inner_same = mdk_vm_closure_new(program, 6, captures);
  if (!equivalent || !run(program, 0, allow, inner_same, 1, 0, 0, 0, 8)) goto fail;
  long long count = 20001; /* tagged 10000 */
  mdk_vm_word cell = mdk_vm_make_cell(MDK_REF_TAG, 1, &count);
  mdk_vm_word recursion[] = {equivalent, cell};
  mdk_vm_word loop = mdk_vm_closure_new(program, 10, recursion);
  if (!run(program, 2, allow, loop, 1, 0, 0, 0, 8)) goto fail;
  mdk_vm_word broken_fields[] = {mdk_runtime_string("*"), 3};
  mdk_vm_word broken = mdk_vm_make_cell(MDK_TAG_CONS, 2, broken_fields);
  mdk_vm_word bad_fields[] = {3, nil};
  mdk_vm_word bad_element = mdk_vm_make_cell(MDK_TAG_CONS, 2, bad_fields);
  mdk_vm_word cycle = grant("*"); mdk_vm_word *cycle_cell = mdk_vm_cell(cycle, 3);
  if (!cycle_cell) goto fail;
  cycle_cell[2] = cycle;
  if (!refused(program, broken, thunk, "invalid file bound grant") ||
      !refused(program, bad_element, thunk, "invalid file bound grant") ||
      !refused(program, cycle, thunk, "invalid file bound grant") ||
      !refused(program, 3, thunk, "invalid file bound grant")) goto fail;
  mdk_vm_word fail_thunk = mdk_vm_closure_new(program, 5, NULL);
  if (!refused(program, allow, fail_thunk, "invalid field projection") ||
      mdk_file_bound_checkpoint() != prior) goto fail;
  if (!mdk_file_bound_push(&existing, 0, deny)) goto fail;
  if (!run(program, 1, allow, thunk, 2, 1, 1, 0, 8) ||
      mdk_file_bound_checkpoint() != &existing ||
      !refused(program, allow, fail_thunk, "invalid field projection") ||
      mdk_file_bound_checkpoint() != &existing) goto fail;
  mdk_file_bound_restore(prior);
  mdk_vm_program_destroy(program);
  return 0;
fail:
  mdk_file_bound_restore(prior);
  mdk_vm_program_destroy(program);
  fputs("VM file bound regression failed\n", stderr);
  return 1;
}
