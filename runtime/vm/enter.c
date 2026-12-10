#include "enter.h"
#include "apply.h"
#include "object.h"
#include "value.h"
#include "number.h"
#include "opcodes.h"
#include "session.h"
#include "budget.h"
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
static const char session_identity, value_identity;
typedef struct {
  const void *identity;
  mdk_vm_session *session;
  mdk_vm_word arguments;
} session_handle;
typedef struct {
  const void *identity;
  const mdk_vm_program *source;
  mdk_vm_word value;
} value_handle;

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
  if (!mdk_vm_closure_target(closure, NULL, &program, &target))
    mdk_panic_source(mdk_runtime_string("invalid VM callback closure"), NULL);
  mdk_vm_result result = {0};
  mdk_vm_fault fault;
  struct mdk_args_scope scope;
  if (program->arguments) mdk_args_scope_enter(&scope, program->arguments);
  int ok = mdk_vm_apply_resolved(program, target, closure, arguments, program->functions[target].arguments,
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

static long long initialized_handle(mdk_vm_program *program, mdk_vm_word arguments) {
  mdk_vm_fault fault;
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

long long mdk_vm_load_object(long long bytes, long long arguments) {
  size_t size;
  if (!mdk_vm_byteblock(bytes, &size)) return error("invalid VM bytecode buffer");
  if (!mdk_vm_string_list(arguments)) return error("invalid VM program arguments");
  mdk_vm_fault fault;
  mdk_vm_program *program = load_program((mdk_vm_word *)(uintptr_t)bytes + 2, size, &fault);
  GC_reachable_here((void *)(uintptr_t)bytes);
  return program ? initialized_handle(program, arguments) : fault_result("load", &fault);
}

long long mdk_vm_open_session(long long arguments) {
  if (!mdk_vm_string_list(arguments)) return error("invalid VM program arguments");
  mdk_vm_fault fault;
  mdk_vm_session *session = mdk_vm_session_managed(mdk_pkg.digest ? &mdk_pkg : NULL, &fault);
  if (!session) return fault_result("session", &fault);
  session_handle *handle = mdk_alloc(sizeof(*handle));
  *handle = (session_handle){&session_identity, session, arguments};
  return mdk_ok((mdk_vm_word)(uintptr_t)handle);
}

static const char *binding_name(mdk_vm_word value) {
  if (!mdk_vm_string(value)) return NULL;
  const mdk_vm_word *cell = (const mdk_vm_word *)(uintptr_t)value;
  const char *bytes = (const char *)cell + MDK_STRING_BYTES_OFFSET;
  return cell[1] && !memchr(bytes, 0, (size_t)cell[1]) ? bytes : NULL;
}

static value_handle *saved_value(mdk_vm_word word) {
  value_handle *handle = (value_handle *)mdk_vm_heap_cell(word, 3);
  return handle && handle->identity == &value_identity ? handle : NULL;
}

long long mdk_vm_load_input(long long which, long long bytes, long long bindings) {
  session_handle *handle = (session_handle *)mdk_vm_heap_cell(which, 3);
  if (!handle || handle->identity != &session_identity) return error("invalid VM session handle");
  size_t size, count;
  if (!mdk_vm_byteblock(bytes, &size)) return error("invalid VM bytecode buffer");
  if (!mdk_vm_array(bindings, &count) || count > SIZE_MAX / sizeof(mdk_vm_input_binding))
    return error("invalid VM input bindings");
  mdk_vm_input_binding *rows = count ? GC_malloc(count * sizeof(*rows)) : NULL;
  if (count && !rows) return error("could not allocate VM input bindings");
  const mdk_vm_word *array = (const mdk_vm_word *)(uintptr_t)bindings;
  for (size_t i = 0; i < count; ++i) {
    if (!mdk_vm_tuple(array[i + 1], 3)) return error("invalid VM input binding");
    const mdk_vm_word *entry = (const mdk_vm_word *)(uintptr_t)array[i + 1];
    const char *module = binding_name(entry[1]), *name = binding_name(entry[2]);
    value_handle *value = saved_value(entry[3]);
    if (!module || !name || !value) return error("invalid VM input binding");
    rows[i] = (mdk_vm_input_binding){value->source, module, name, value->value};
  }
  /* A runtime error in an initializer of the input, or under it, is the
     input's failure: the session and its earlier inputs stand. */
  struct mdk_recover_scope recover;
  mdk_vm_budget *executing = mdk_vm_budget_checkpoint();
  mdk_vm_program *volatile program = NULL;
  mdk_recover_enter(&recover);
  if (setjmp(recover.resume)) {
    mdk_vm_interrupt_disarm();
    mdk_session_input_leave();
    mdk_vm_budget_abandon(executing);
    mdk_recover_leave(&recover);
    mdk_vm_program_destroy(program);
    return error(recover.text);
  }
  mdk_vm_interrupt_arm();
  mdk_session_input_enter();
  mdk_vm_fault fault;
  program = mdk_vm_session_load(handle->session, (mdk_vm_word *)(uintptr_t)bytes + 2,
                                size, rows, count, &fault);
  GC_reachable_here((void *)(uintptr_t)bytes);
  GC_reachable_here((void *)(uintptr_t)bindings);
  long long result = program ? initialized_handle(program, handle->arguments) : fault_result("load", &fault);
  mdk_vm_interrupt_disarm();
  mdk_session_input_leave();
  mdk_recover_leave(&recover);
  if (program && program->init_state == MDK_VM_READY) {
    const char *refusal = mdk_vm_session_publish(handle->session, program);
    if (refusal) result = error(refusal);
  }
  GC_reachable_here(program);
  return result;
}

static program_handle *opened_program(long long word) {
  program_handle *handle = (program_handle *)mdk_vm_heap_cell(word, 3);
  if (!handle || handle->identity != &handle_identity) return NULL;
  mdk_vm_program *program = handle->program;
  if (!program || GC_base(program) != program || GC_size(program) < sizeof(*program) ||
      program->identity != &mdk_vm_program_identity) return NULL;
  return handle;
}

static long long run_entry(long long word, long long entry, mdk_vm_result *value) {
  program_handle *handle = opened_program(word);
  if (!handle) return error("invalid VM program handle");
  mdk_vm_program *program = handle->program;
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

static long long save_value(const mdk_vm_program *source, mdk_vm_word value) {
  value_handle *saved = mdk_alloc(sizeof(*saved));
  *saved = (value_handle){&value_identity, source, value};
  return mdk_ok((mdk_vm_word)(uintptr_t)saved);
}

long long mdk_vm_run_value(long long word, long long entry) {
  mdk_vm_result result = {0};
  /* A runtime error under a session's expression is the expression's result. */
  struct mdk_recover_scope recover;
  mdk_vm_budget *executing = mdk_vm_budget_checkpoint();
  mdk_recover_enter(&recover);
  if (setjmp(recover.resume)) {
    mdk_vm_interrupt_disarm();
    mdk_session_input_leave();
    mdk_vm_budget_abandon(executing);
    mdk_recover_leave(&recover);
    return error(recover.text);
  }
  mdk_vm_interrupt_arm();
  mdk_session_input_enter();
  long long failure = run_entry(word, entry, &result);
  mdk_vm_interrupt_disarm();
  mdk_session_input_leave();
  mdk_recover_leave(&recover);
  if (failure) return failure;
  program_handle *handle = (program_handle *)(uintptr_t)word;
  long long saved = save_value(handle->program, result.value);
  mdk_vm_result_destroy(&result);
  return saved;
}

/* Index into the checked object's reference table. Strict definitions are
   read from their initialized cells. Their zero-argument initializer bodies
   may have effects and cannot be published as function values. */
long long mdk_vm_read_binding(long long word, long long index) {
  program_handle *handle = opened_program(word);
  if (!handle) return error("invalid VM program handle");
  const mdk_vm_program *program = handle->program;
  if (!(index & 1) || index < 1 || (uint64_t)(index / 2) >= program->reference_count)
    return error("invalid VM binding reference");
  const mdk_vm_reference *ref = &program->references[index / 2];
  if (ref->kind == 6 && ref->global->written)
    return save_value(program, ref->global->value);
  if (ref->kind == 0) {
    const mdk_vm_function *function = &program->functions[ref->function];
    if (function->arguments && !function->captures) {
      mdk_vm_word closure = mdk_vm_closure_new(program, ref->function, NULL);
      if (!closure) return error("could not allocate VM binding closure");
      return save_value(program, closure);
    }
  }
  return error("VM reference is not a local binding value");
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

static int valid_scalar_kind(long long kind) {
  return (kind & 1) && kind >= 1 && (uint64_t)(kind / 2) <= MDK_BC_KIND_UNIT;
}

static long long render_scalar(long long kind, mdk_vm_word value) {
  /* The checked entry type supplies the kind; native value headers overlap. */
  long long text = scalar_text((unsigned)(kind / 2), value);
  return text ? mdk_ok(text) : error("VM entry returned an invalid scalar representation");
}

long long mdk_vm_run_scalar(long long word, long long entry, long long kind) {
  if (!valid_scalar_kind(kind)) return error("invalid VM result kind");
  mdk_vm_result value = {0};
  long long failure = run_entry(word, entry, &value);
  if (failure) return failure;
  long long result = render_scalar(kind, value.value);
  mdk_vm_result_destroy(&value);
  return result;
}

long long mdk_vm_value_scalar(long long word, long long kind) {
  value_handle *saved = saved_value(word);
  if (!saved) return error("invalid VM value handle");
  if (!valid_scalar_kind(kind)) return error("invalid VM result kind");
  return render_scalar(kind, saved->value);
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
      .entries = (const char *const *)texts,
      .located = count == 2 && !strcmp(texts[0], "\x01" "range-v1") ? texts[1] : NULL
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
      else if (!report.located && count != program->site_count) result = error("VM diagnostic table does not match source sites");
      else {
        report.source_base = (uintptr_t)program->sites;
        report.source_count = report.located ? 0 : count;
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
