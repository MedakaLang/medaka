#include "medaka_abi.h"
#include <gc.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;
extern long long mdk_array_make(long long, long long);
extern void *mdk_array_alloc(long long);
static int armed;
static int fail_next;

void *mdk_alloc(long long bytes) {
  if (armed && (bytes < 8 || bytes > 4096)) {
    fputs("unexpected allocation\n", stderr);
    exit(86);
  }
  if (armed && fail_next) {
    fail_next = 0;
    return NULL;
  }
  return GC_malloc((size_t)bytes);
}

void *mdk_alloc_atomic(long long bytes) {
  return GC_malloc_atomic((size_t)bytes);
}

int mdk_program_main(int argc, char **argv) {
  if (argc != 2) return 80;
  armed = 1;
  if (strcmp(argv[1], "raw-normal") == 0) {
    const long long *empty = mdk_array_alloc(0);
    const long long *three = mdk_array_alloc(3);
    if (empty[0] != 0 || three[0] != 3) return 81;
    puts("array ok");
    return 0;
  }
  if (strcmp(argv[1], "raw-negative") == 0) {
    (void)mdk_array_alloc(-1);
  } else if (strcmp(argv[1], "raw-overflow") == 0) {
    (void)mdk_array_alloc(1152921504606846975LL);
  } else if (strcmp(argv[1], "raw-maximum") == 0) {
    (void)mdk_array_alloc(LLONG_MAX);
  } else if (strcmp(argv[1], "raw-failure") == 0) {
    fail_next = 1;
    (void)mdk_array_alloc(3);
  }
  if (strcmp(argv[1], "normal") == 0) {
    const long long *empty = (const long long *)mdk_array_make(1, 85);
    const long long *three = (const long long *)mdk_array_make(7, 85);
    if (empty[0] != 0 || three[0] != 3 || three[1] != 85 ||
        three[2] != 85 || three[3] != 85) return 81;
    puts("array ok");
    return 0;
  }
  if (strcmp(argv[1], "negative") == 0) {
    (void)mdk_array_make(-1, 1);
  } else if (strcmp(argv[1], "overflow") == 0) {
    const long long count = 1152921504606846975LL;
    (void)mdk_array_make(count * 2 + 1, 1);
  } else if (strcmp(argv[1], "maximum") == 0) {
    (void)mdk_array_make(LLONG_MAX, 1);
  } else if (strcmp(argv[1], "failure") == 0) {
    fail_next = 1;
    (void)mdk_array_make(7, 85);
  } else {
    return 82;
  }
  fputs("unexpected return\n", stderr);
  return 87;
}
