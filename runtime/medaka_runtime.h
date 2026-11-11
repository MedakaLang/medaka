#ifndef MEDAKA_RUNTIME_H
#define MEDAKA_RUNTIME_H

#include "medaka_abi.h"

void *mdk_alloc(long long n);
long long mdk_none(void);
long long mdk_some(long long value);
long long mdk_ok(long long value);
long long mdk_err(long long value);
long long mdk_runtime_string(const char *value);

/* Nonzero once any legacy stdin reader (readLine, readLineOpt, readExactly,
   readAll) has run; defined in medaka_rt.c. */
extern int mdk_stdin_legacy_read;

struct mdk_file_bound {
  int write;
  long long grant;
  struct mdk_file_bound *parent;
};

/* Storage must remain stable and keep the grant rooted until restore. */
struct mdk_file_bound *mdk_file_bound_checkpoint(void);
int mdk_file_bound_push(struct mdk_file_bound *storage, int write, long long grant);
void mdk_file_bound_restore(struct mdk_file_bound *checkpoint);

struct mdk_args_scope {
  long long arguments;
  struct mdk_args_scope *parent;
};

/* Scoped arguments are borrowed; storage and values stay rooted until leave. */
void mdk_args_scope_enter(struct mdk_args_scope *storage, long long arguments);
void mdk_args_scope_leave(struct mdk_args_scope *storage);
int mdk_args_scope_active(void);

#endif
