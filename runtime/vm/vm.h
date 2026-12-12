#ifndef MEDAKA_VM_H
#define MEDAKA_VM_H

#include <stddef.h>
#include <stdint.h>

typedef struct mdk_vm_program mdk_vm_program;

typedef struct {
  const char *reason;
  uint32_t function;
  size_t offset;
  int stack_limit;
} mdk_vm_fault;

typedef struct {
  size_t words;
  size_t frames;
  uint64_t steps;
} mdk_vm_limits;

typedef struct {
  long long value;
  uint64_t steps;
  size_t peak_words;
  size_t peak_frames;
  void *root;
} mdk_vm_result;

/* The runtime/collector must already be initialized. Loading copies and checks
   bytes without executing code. Initialize under exclusive ownership before
   publishing a program to callers; initialization failure cannot be retried. */
mdk_vm_program *mdk_vm_load(const void *, size_t, mdk_vm_fault *);
int mdk_vm_initialize(mdk_vm_program *, mdk_vm_limits, mdk_vm_fault *);
void mdk_vm_program_destroy(mdk_vm_program *);
int mdk_vm_run(const mdk_vm_program *, uint32_t entry, mdk_vm_limits,
               mdk_vm_result *, mdk_vm_fault *);
/* A successful result owns a GC root independently of its program and stack.
   Destroy it before reusing the result slot. Scalars need no allocated root. */
void mdk_vm_result_destroy(mdk_vm_result *);
/* VM and private native-bridge application. The caller roots the callable and arguments. */
int mdk_vm_apply(long long, const long long *, uint32_t, mdk_vm_limits,
                 mdk_vm_result *, mdk_vm_fault *);

#endif
