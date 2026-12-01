#include "enter.h"
#include "closure.h"
#include "object.h"
#include "value.h"
#include "number.h"
#include "opcodes.h"
#include "package.h"
#include "../medaka_runtime.h"
#include <gc.h>
#include <stdio.h>
#include <stdint.h>
#include <inttypes.h>
#include <string.h>
#include <stdlib.h>

static const char handle_identity;
typedef struct {
  const void *identity;
  mdk_vm_program *program;
  long long arguments;
} program_handle;
static const mdk_vm_limits limits = {64000000, 4000000, 0};

/* The package this binary was linked with: the record `make medaka` links in, or
   the weak default with no digest (`package.c`). */
extern const mdk_vm_package mdk_pkg;

/* The one load path: an object that names a package loads against this binary's
   package, any other loads closed. A binary without a package refuses a
   package-naming object by the loader's own message. */
static mdk_vm_program *load_program(const void *bytes, size_t length, mdk_vm_fault *fault) {
  if (mdk_pkg.digest && mdk_vm_object_names_package(bytes, length))
    return mdk_vm_load_with_package(bytes, length, &mdk_pkg, fault);
  return mdk_vm_load(bytes, length, fault);
}

long long mdk_vm_package_interface(long long unit) {
  (void)unit;
  if (!mdk_pkg.digest || !mdk_pkg.interface) return mdk_none();
  char *text = malloc(mdk_pkg.interface_length + 1);
  if (!text) abort();
  memcpy(text, mdk_pkg.interface, mdk_pkg.interface_length);
  text[mdk_pkg.interface_length] = 0;
  long long value = mdk_runtime_string(text);
  free(text);
  return mdk_some(value);
}

static long long error(const char *reason) {
  return mdk_err(mdk_runtime_string(reason));
}

static long long fault_result(const char *phase, const mdk_vm_fault *fault) {
  if (fault->stack_limit) mdk_vm_stack_overflow();
  char message[512];
  snprintf(message, sizeof(message), "%s: %s at %u:%zu", phase,
           fault->reason ? fault->reason : "VM failure", fault->function, fault->offset);
  return error(message);
}

mdk_vm_word mdk_vm_enter_closure(mdk_vm_word closure, const mdk_vm_word *arguments) {
  const mdk_vm_program *program;
  uint32_t target;
  if (!mdk_vm_closure_target(closure, &program, &target))
    mdk_panic_source(mdk_runtime_string("invalid VM callback closure"), NULL);
  mdk_vm_result result = {0};
  mdk_vm_fault fault;
  struct mdk_args_scope scope;
  if (program->arguments) mdk_args_scope_enter(&scope, program->arguments);
  int ok = mdk_vm_apply(closure, arguments, program->functions[target].arguments,
                        limits, &result, &fault);
  if (program->arguments) mdk_args_scope_leave(&scope);
  if (!ok) {
    if (fault.stack_limit) mdk_vm_stack_overflow();
    char message[512];
    snprintf(message, sizeof(message), "VM callback: %s at %u:%zu",
             fault.reason ? fault.reason : "execution failed", fault.function, fault.offset);
    mdk_panic_source(mdk_runtime_string(message), NULL);
  }
  mdk_vm_word value = result.value;
  mdk_vm_result_destroy(&result);
  GC_reachable_here((void *)(uintptr_t)closure);
  GC_reachable_here((void *)(uintptr_t)value);
  return value;
}

long long mdk_vm_load_object(long long bytes, long long arguments) {
  long long *block = mdk_vm_heap_cell(bytes, 2);
  if (!block || block[0] != MDK_BYTEBLOCK_TAG || block[1] < 0 ||
      (uint64_t)block[1] > GC_size(block) - 2 * sizeof(*block))
    return error("invalid VM bytecode buffer");
  if (!mdk_vm_string_list(arguments)) return error("invalid VM program arguments");
  mdk_vm_fault fault;
  mdk_vm_program *program = load_program(block + 2, (size_t)block[1], &fault);
  if (!program) return fault_result("load", &fault);
  program->arguments = arguments;
  struct mdk_args_scope scope;
  mdk_args_scope_enter(&scope, arguments);
  int initialized = mdk_vm_initialize(program, limits, &fault);
  mdk_args_scope_leave(&scope);
  GC_reachable_here(arguments);
  if (!initialized) {
    mdk_vm_program_destroy(program);
    return fault_result("initialize", &fault);
  }
  program_handle *handle = mdk_alloc(sizeof(*handle));
  handle->identity = &handle_identity;
  handle->program = program;
  handle->arguments = arguments;
  /* The scanned handle now owns reachability; no permanent C root remains. */
  mdk_vm_program_destroy(program);
  long long result = mdk_ok((long long)(uintptr_t)handle);
  GC_reachable_here(handle);
  return result;
}

static long long run_entry(long long word, long long entry, mdk_vm_result *value) {
  program_handle *handle = (program_handle *)mdk_vm_heap_cell(word, 3);
  if (!handle || handle->identity != &handle_identity)
    return error("invalid VM program handle");
  mdk_vm_program *program = handle->program;
  if (!program || GC_base(program) != program || GC_size(program) < sizeof(*program) ||
      program->identity != &mdk_vm_program_identity)
    return error("invalid VM program handle");
  if (!(entry & 1) || entry < 1 || (uint64_t)((entry - 1) / 2) > UINT32_MAX)
    return error("invalid VM entry index");
  mdk_vm_fault fault;
  struct mdk_args_scope scope;
  mdk_args_scope_enter(&scope, handle->arguments);
  int ok = mdk_vm_run(program, (uint32_t)((entry - 1) / 2), limits, value, &fault);
  mdk_args_scope_leave(&scope);
  GC_reachable_here(handle);
  if (!ok) return fault_result("run", &fault);
  return 0;
}

long long mdk_vm_run_int(long long word, long long entry) {
  mdk_vm_result value = {0};
  long long failure = run_entry(word, entry, &value);
  if (failure) return failure;
  /* The compiler must prove main : Int; tagging alone cannot distinguish Bool. */
  long long result = (value.value & 1) ? mdk_ok(value.value) : error("VM entry did not return an Int");
  mdk_vm_result_destroy(&value);
  return result;
}


static long long scalar_text(unsigned kind, mdk_vm_word value) {
  extern long long mdk_int_to_string(long long);
  extern long long mdk_float_to_string(double);
  extern long long mdk_char_to_str(long long);
  if (kind == MDK_BC_KIND_STRING) return mdk_vm_string(value) ? value : 0;
  /* The checked entry type is Unit, so the result carries no value: a read of
     `main` is a closure over it and is a legal Unit-position result. */
  if (kind == MDK_BC_KIND_UNIT) return mdk_runtime_string("()");
  if (kind == MDK_BC_KIND_BOOL)
    return value == 1 ? mdk_runtime_string("false") : value == 3 ? mdk_runtime_string("true") : 0;
  if (kind == MDK_BC_KIND_CHAR) {
    if (!(value & 1) || value < 1) return 0;
    uint64_t code = (uint64_t)value >> 1;
    if (code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff)) return 0;
    return mdk_char_to_str(value);
  }
  uint64_t bits;
  if (!mdk_vm_number_bits(kind, value, &bits)) return 0;
  if (kind == MDK_BC_KIND_FLOAT) {
    double number;
    memcpy(&number, &bits, sizeof(number));
    return mdk_float_to_string(number);
  }
  if (kind == MDK_BC_KIND_U64 || kind == MDK_BC_KIND_I64) {
    char text[32];
    if (kind == MDK_BC_KIND_U64) snprintf(text, sizeof(text), "%" PRIu64, bits);
    else {
      int64_t number;
      memcpy(&number, &bits, sizeof(number));
      snprintf(text, sizeof(text), "%" PRId64, number);
    }
    return mdk_runtime_string(text);
  }
  return mdk_int_to_string(value);
}

long long mdk_vm_run_scalar(long long word, long long entry, long long tagged_kind) {
  if (!(tagged_kind & 1) || tagged_kind < 1 ||
      (uint64_t)((tagged_kind - 1) / 2) > MDK_BC_KIND_UNIT)
    return error("invalid VM result kind");
  mdk_vm_result value = {0};
  long long failure = run_entry(word, entry, &value);
  if (failure) return failure;
  /* The checked entry type supplies the kind; native value headers overlap. */
  long long text = scalar_text((unsigned)((tagged_kind - 1) / 2), value.value);
  long long result = text ? mdk_ok(text) : error("VM entry returned an invalid scalar representation");
  mdk_vm_result_destroy(&value);
  return result;
}

static char *report_text(long long word, const char **reason) {
  if (!mdk_vm_string(word)) {
    *reason = "invalid VM diagnostic template";
    return NULL;
  }
  const long long *cell = (const long long *)(uintptr_t)word;
  size_t length = (size_t)cell[1];
  const char *bytes = (const char *)cell + MDK_STRING_BYTES_OFFSET;
  if (memchr(bytes, 0, length)) {
    *reason = "VM diagnostic template contains NUL";
    return NULL;
  }
  char *copy = malloc(length + 1);
  if (!copy) {
    *reason = "could not allocate VM diagnostic template";
    return NULL;
  }
  memcpy(copy, bytes, length + 1);
  return copy;
}

long long mdk_vm_execute_reported(long long bytes, long long arguments, long long entry,
                                long long reports, long long fallback,
                                long long envelope, long long clean) {
  long long *block = mdk_vm_heap_cell(bytes, 2);
  if (!block || block[0] != MDK_BYTEBLOCK_TAG || block[1] < 0 ||
      (uint64_t)block[1] > GC_size(block) - 2 * sizeof(*block))
    return error("invalid VM bytecode buffer");
  if (!mdk_vm_string_list(arguments)) return error("invalid VM program arguments");
  if (!(entry & 1) || entry < 1 || (uint64_t)(entry / 2) > UINT32_MAX)
    return error("invalid VM entry index");
  size_t count;
  if (!mdk_vm_array(reports, &count) || count > SIZE_MAX / sizeof(char *) - 3)
    return error("invalid VM diagnostic table");
  char **texts = calloc(count + 3, sizeof(*texts));
  if (!texts) return error("could not allocate VM diagnostic table");
  const char *reason = NULL;
  const long long *array = (const long long *)(uintptr_t)reports;
  for (size_t i = 0; i < count && !reason; ++i) texts[i] = report_text(array[i + 1], &reason);
  if (!reason) texts[count] = report_text(fallback, &reason);
  if (!reason) texts[count + 1] = report_text(envelope, &reason);
  if (!reason) texts[count + 2] = report_text(clean, &reason);
  long long result;
  if (reason) result = error(reason);
  else {
    struct mdk_abort_scope report = {
      .envelope = texts[count + 1], .fallback = texts[count], .clean = texts[count + 2],
      .entries = (const char *const *)texts
    };
    mdk_abort_scope_enter(&report);
    mdk_vm_fault fault;
    mdk_vm_program *program = load_program(block + 2, (size_t)block[1], &fault);
    if (!program) result = fault_result("load", &fault);
    else {
      program->arguments = arguments;
      uint32_t selected = (uint32_t)(entry / 2);
      if (selected >= program->function_count) result = error("invalid VM entry");
      else if (selected == program->initializer) result = error("initializer is not a public entry");
      else if (program->functions[selected].arguments) result = error("VM entry arity mismatch");
      else if (program->functions[selected].captures) result = error("VM entry requires a closure");
      else if (count != program->site_count) result = error("VM diagnostic table does not match source sites");
      else {
        report.source_base = (uintptr_t)program->sites;
        report.source_count = count;
        struct mdk_args_scope args;
        mdk_args_scope_enter(&args, arguments);
        mdk_vm_result value = {0};
        if (!mdk_vm_initialize(program, limits, &fault)) result = fault_result("initialize", &fault);
        else if (!mdk_vm_run(program, selected, limits, &value, &fault))
          result = fault_result("run", &fault);
        else {
          result = value.value == 1 ? mdk_ok(1) : error("VM reported entry did not return Unit");
          mdk_vm_result_destroy(&value);
        }
        mdk_args_scope_leave(&args);
      }
      mdk_vm_program_destroy(program);
    }
    mdk_abort_scope_leave(&report);
  }
  for (size_t i = 0; i < count + 3; ++i) free(texts[i]);
  free(texts);
  GC_reachable_here(bytes);
  GC_reachable_here(arguments);
  GC_reachable_here(reports);
  return result;
}
