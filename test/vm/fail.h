#ifndef MDK_VM_TEST_FAIL_H
#define MDK_VM_TEST_FAIL_H

#include <stdio.h>

/* Leaves a test through its `fail` label and says which check sent it there. */
#define FAIL() do { \
    fprintf(stderr, "%s:%d: check failed\n", __FILE__, __LINE__); \
    goto fail; \
  } while (0)

#endif
