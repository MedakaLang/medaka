#ifndef MEDAKA_RUNTIME_H
#define MEDAKA_RUNTIME_H

#include "medaka_abi.h"

void *mdk_alloc(long long n);
long long mdk_none(void);
long long mdk_some(long long value);
long long mdk_ok(long long value);
long long mdk_err(long long value);
long long mdk_runtime_string(const char *value);

struct mdk_file_bound {
  int write;
  long long grant;
  struct mdk_file_bound *parent;
};

/* Storage must remain stable and keep the grant rooted until restore. */
struct mdk_file_bound *mdk_file_bound_checkpoint(void);
int mdk_file_bound_push(struct mdk_file_bound *storage, int write, long long grant);
void mdk_file_bound_restore(struct mdk_file_bound *checkpoint);

#endif
