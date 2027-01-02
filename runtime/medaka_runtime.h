#ifndef MEDAKA_RUNTIME_H
#define MEDAKA_RUNTIME_H

#include "medaka_abi.h"
#include <setjmp.h>
#include <stddef.h>
#include <stdint.h>

/* Hands what the program has printed on standard output to the OS. */
void mdk_stdout_sync(void);

/* Explicit locations belong to the calling program, independent of native file IDs. */
struct mdk_source_location {
  const char *file;
  size_t file_size;
  uint32_t line, column;
  uint32_t end_line, end_column;
};

struct mdk_call_scope {
  struct mdk_call_scope *previous;
  const struct mdk_source_location *(*lookup)(const struct mdk_call_scope *, struct mdk_source_location *);
};
void mdk_enter_call_scope(struct mdk_call_scope *);
void mdk_leave_call_scope(const struct mdk_call_scope *);

/* A binary's own file table, and the one a linked bytecode object owns for its
   extra native file ids and the counted paths in its image. Rows are sorted by
   id, and an object's ids are never the host's. */
struct mdk_site_file { uint32_t id; const unsigned char *path; uint32_t size; };
struct mdk_package_site { uint64_t start; uint32_t end_line, end_column; };
struct mdk_package_sites { size_t count; const struct mdk_package_site *rows; };
struct mdk_site_file_table {
  uint32_t count;
  struct mdk_site_file *rows;
  const struct mdk_package_sites *ranges;
  uint32_t object_count;
  const struct mdk_source_location *object_sites;
};
int mdk_binary_has_site_file(uint32_t id);
const struct mdk_site_file_table *mdk_swap_site_files(const struct mdk_site_file_table *);
int mdk_packed_site_source(unsigned long long site, struct mdk_source_location *source);

/* Report strings and the entry table must remain in malloc-owned storage while
   active: fatal-signal reporting cannot depend on GC reachability. */
struct mdk_abort_message;
struct mdk_abort_scope {
  struct mdk_abort_scope *previous;
  const char *envelope, *fallback, *clean;
  const char *located;
  const char *const *entries;
  uintptr_t source_base;
  size_t source_count;
  void (*render)(const struct mdk_abort_scope *, unsigned long long,
                 const struct mdk_source_location *, const struct mdk_abort_message *);
};
void mdk_abort_scope_enter(struct mdk_abort_scope *);
void mdk_abort_scope_leave(struct mdk_abort_scope *);

/* A caller that takes a coded runtime error as text: while its scope is the
   innermost on the thread, such an error jumps to `resume` with its report in
   `text` and the process goes on. `mdk_recover_leave` puts back the thread's
   site files, call scope, abort scope, program arguments and file bounds as
   `mdk_recover_enter` found them, so it is called on both ways out. Stack
   exhaustion found by the fault handler still ends the process. */
struct mdk_args_scope;
struct mdk_file_bound;
struct mdk_recover_scope {
  jmp_buf resume;
  struct mdk_recover_scope *previous;
  const struct mdk_site_file_table *site_files;
  struct mdk_call_scope *call_scope;
  struct mdk_abort_scope *abort_scope;
  struct mdk_args_scope *arguments;
  struct mdk_file_bound *file_bounds;
  /* Called with `unwind_to` before the jump, while the C frames it leaves
     behind still hold what they held. NULL calls nothing. */
  void (*unwind)(void *);
  void *unwind_to;
  size_t size;
  char text[2048];
};
void mdk_recover_enter(struct mdk_recover_scope *);
void mdk_recover_leave(struct mdk_recover_scope *);

_Noreturn void mdk_vm_stack_overflow(void);
/* The abort of an execution a SIGINT stopped (`mdk_vm_interrupt_arm`). */
_Noreturn void mdk_vm_interrupted(void);
/* An input of a VM session acquires nothing `medaka run` withholds from a
   program started without a policy: a subprocess, a socket, the stdio
   channel.  A session has no policy, and the package it links runs the
   standard library's callers of those natively, past any check of the input's
   bytecode, so the acquiring runtime entries ask: `mdk_session_withheld`
   aborts the input when one is executing and returns otherwise. */
void mdk_session_input_enter(void);
void mdk_session_input_leave(void);
void mdk_session_withheld(const char *what, const char *instead);
#define MDK_SESSION_EXEC_INSTEAD \
  "run a program that does under a policy that grants `Exec`, `medaka run --policy <file>`"
#define MDK_SESSION_BUILD_INSTEAD "build a program that does with `medaka build`"
_Noreturn void mdk_div_zero_source(const struct mdk_source_location *);
_Noreturn void mdk_mod_zero_source(const struct mdk_source_location *);
_Noreturn void mdk_int_overflow_source(long long, long long, long long,
                                      const struct mdk_source_location *);

/* On tagged Ints, signed overflow of (2a + 1) +/- 2b or a * 2b is
   exactly overflow of the 63-bit result. Trap operands are untagged. */
static inline long long mdk_tagged_add(long long l, long long r,
                                       const struct mdk_source_location *source) {
  long long result;
  if (__builtin_add_overflow(l, r - 1, &result))
    mdk_int_overflow_source(0, l >> 1, r >> 1, source);
  return result;
}

static inline long long mdk_tagged_sub(long long l, long long r,
                                       const struct mdk_source_location *source) {
  long long result;
  if (__builtin_sub_overflow(l, r - 1, &result))
    mdk_int_overflow_source(1, l >> 1, r >> 1, source);
  return result;
}

static inline long long mdk_tagged_mul(long long l, long long r,
                                       const struct mdk_source_location *source) {
  long long result;
  if (__builtin_mul_overflow(l >> 1, r - 1, &result))
    mdk_int_overflow_source(2, l >> 1, r >> 1, source);
  return result | 1;
}

_Noreturn void mdk_nonexhaustive_match_source(const struct mdk_source_location *);
_Noreturn void mdk_let_refute_source(const struct mdk_source_location *);
_Noreturn void mdk_variant_update_miss_source(long long, const struct mdk_source_location *);
_Noreturn void mdk_oob_at_source(long long, const struct mdk_source_location *);
_Noreturn void mdk_panic_source(long long, const struct mdk_source_location *);

/* Trusted compiler descriptors name immutable cells with process lifetime.
   Registration keeps the caller's rows, which must stay as they are until exit;
   it never initializes or allocates through GC. */
struct mdk_static_cell {
  const void *address;
  long long words;
};
void mdk_register_static_cells(const void *rows, long long count);
long long mdk_static_cell_bytes(const void *address);

/* The performed log (MEDAKA_PERFORMED_LOG): whether one is being written, one
   whole line of it, newline included, and the line for a call of the extern
   `name` with the `count` String cells its effect row names. */
int mdk_performed_on(void);
void mdk_performed_line(const char *line, size_t length);
void mdk_performed_extern(const char *name, int count, ...);

/* Compiler images retain these immutable adapter tables for process lifetime. */
struct mdk_tail_vector {
  void *ordinary;
  void *tail;
  long long arity;
};
void mdk_register_tail_vectors(const struct mdk_tail_vector *rows, long long count);

/* A non-null entry transfers control to tailcc with the closure and a GC-owned
   argument vector. A null entry means the ordinary return value is final. */
struct mdk_apply_transfer {
  void *entry;
  long long closure;
  const long long *arguments;
};
long long mdk_apply_at(long long closure, long long argc, const long long *argv,
                       struct mdk_apply_transfer *transfer, unsigned long long packed);
long long mdk_apply_tail(long long closure, long long argc, const long long *argv,
                         struct mdk_apply_transfer *transfer);

/* The stdio channel's part of the owner of signals in medaka_rt.c. While the
   channel is open it holds SIGHUP, SIGINT and SIGTERM, those of them that have
   their default effect, for a program that is not watching them itself.
   `asked` is the number of the first one it was given, or 0. That outlasts the
   channel, and a channel opened later holds none. `end_as` gives a signal its
   default effect, unless another handler has it, and raises it. */
void mdk_signal_channel_open(void);
void mdk_signal_channel_close(void);
int mdk_signal_channel_asked(void);
void mdk_signal_end_as(int sig);

/* Called before a program an interpreter of this process runs: from then on
   SIGINT and SIGTERM write out standard output before the process dies. */
void mdk_signal_end_interpreted(void);
#ifdef MDK_PROCESS_TESTING
/* How long an ending signal waits before the next has its default effect. */
void mdk_signal_test_grace(long long ms);
#endif

/* A cleared cell of the collected heap for a program value: word 0 is its
 * header and every later word is a value (a tagged immediate, an `Option`
 * word, a cell's address).  A region's exit reads those words and rewrites the
 * ones that are its cells (medaka_rt.c, "regions"), so raw words belong in
 * mdk_alloc_atomic and a struct or a scratch buffer in mdk_alloc_private. */
void *mdk_alloc(long long n);
/* A pointer-free cell, not cleared: the collector does not scan it. */
void *mdk_alloc_atomic(long long n);
/* A cleared cell the collector scans and a region's exit does not: a struct or
 * a scratch buffer of the runtime's own.  It must not hold a cell built in a
 * region past the call that stored it. */
void *mdk_alloc_private(long long n);
/* The collector's write barrier: call after storing a pointer into a cell that
 * the storing function did not hold since it allocated it (a cell read from
 * another cell, or passed in).  `cell` is any address inside a value cell.
 * Generated code calls the second, with the cell's start and the word it
 * stored.  The third is the barrier after a store into a cell of
 * mdk_alloc_private, or into storage on the stack. */
void mdk_gc_wb(void *cell);
void mdk_gc_wb_val(void *base, long long value);
void mdk_gc_wb_private(void *cell);
void mdk_gc_barriers_emitted(void);
void mdk_gc_generational_off(void);
/* Set by a client that registers a 16-byte displacement with the collector. */
extern int mdk_gc_displacement_16;
long long mdk_none(void);
long long mdk_some(long long value);
long long mdk_ok(long long value);
long long mdk_err(long long value);
long long mdk_runtime_string(const char *value);
long long mdk_nil(void);

/* Nonzero once any legacy stdin reader (readLine, readLineOpt, readExactly,
   readAll) has run; defined in medaka_rt.c. */
extern int mdk_stdin_legacy_read;
extern int mdk_stdout_fd;

/* What a bound holds of. The compiler writes the numbers (`runtimeBoundKind`,
   compiler/ir/core_ir.mdk; the VM's bound opcodes). */
enum mdk_bound_kind {
  MDK_BOUND_READ = 0, MDK_BOUND_WRITE = 1, MDK_BOUND_EXEC = 2, MDK_BOUND_NET = 3
};

/* One element of a bound as the file system read it when the bound was entered,
   or, for `Net`, the normal form of its text;
   the last of an array has kind -1.  A file element also has `written`, the
   absolute text of its directory (a pattern) or of itself (an exact element)
   with no link read; a pattern has `dir`, its directory's canonical path, and
   `stem`.  An element, or a pattern's directory, that led to nothing through a
   link with no target has `pointed`, the canonical form of the place the path
   pointed at, which a read is judged by and which admits no write.
   Any of the texts is absent when it could not be read, and when a bound
   around this one refuses the way to it (mdk_fixed_leave; mdk_program_judged
   for `Exec`).  `returns` is set on an `Exec` path element whose own links
   went back by a `..` when it was fixed (mdk_program_way).  `links` is the
   links the element was fixed through, or absent when its own text has none
   (mdk_way_kept). */
struct mdk_fixed_element {
  int kind;
  const char *followed, *named;
  const char *written, *dir, *stem;
  const char *pointed;
  int returns;
  const char *links;
};

struct mdk_file_bound {
  int kind;
  long long grant;
  struct mdk_file_bound *parent;
  struct mdk_fixed_element *fixed;
};

/* Storage must remain stable and keep the grant rooted until restore. */
struct mdk_file_bound *mdk_file_bound_checkpoint(void);
int mdk_file_bound_push(struct mdk_file_bound *storage, int kind, long long grant);
void mdk_file_bound_restore(struct mdk_file_bound *checkpoint);

/* What a call that starts a program may do under its own grant and the `Exec`
   bounds in force (EFFECTS-SEMANTICS section 2.3).
   OPEN: nothing confines it, so the program runs as it is written.
   JUDGED: `file` holds the real path that was admitted, the one to execute.
   MISSING: the name is within every authority as text and `PATH` gives no
   program for it; `*error` is why, and there is nothing to execute.
   REFUSED: `*refusal` is the message. `file` holds PATH_MAX bytes. */
enum mdk_program_verdict {
  MDK_PROGRAM_OPEN, MDK_PROGRAM_JUDGED, MDK_PROGRAM_MISSING, MDK_PROGRAM_REFUSED
};
enum mdk_program_verdict mdk_program_judge(long long program, long long grant, char *file,
                                           int *error, long long *refusal);
/* The program file PATH gives for a name without a `/`, as a canonical
   absolute path into `file` (PATH_MAX bytes): 1 when there is one, else 0
   with errno ENOENT or EACCES. */
int mdk_program_file(const char *name, char *file);
/* Whether a start of `file` that failed with EACCES was refused by the kernel
   profile this process has taken, and not by the system for a reason of its
   own; then `why` says so of `called`, the program as the call named it, or
   of "it" for NULL. */
int mdk_start_refused(const char *file, const char *called, char *why, size_t size);

struct mdk_args_scope {
  long long arguments;
  struct mdk_args_scope *parent;
};

/* Scoped arguments are borrowed; storage and values stay rooted until leave. */
void mdk_args_scope_enter(struct mdk_args_scope *storage, long long arguments);
void mdk_args_scope_leave(struct mdk_args_scope *storage);
int mdk_args_scope_active(void);
int mdk_args_scope_holds(long long arguments);

/* Whether the word is a read job this runtime produced. */
int mdk_read_job_owner(long long word);

#endif
