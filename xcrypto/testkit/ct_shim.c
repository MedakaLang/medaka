/* The taint shim for xcrypto/testkit/ct_audit.mdk. Test code only: a probe
   program declares these functions as `<FFI "c">` externs, and the harness
   links this file into the runtime object of the probe's build. The library
   under audit (xcrypto/lib/) never names them.

   Memcheck tracks which bits of every value are defined. Marking a secret
   undefined makes it report each conditional jump, address and syscall
   argument computed from the secret. A no-op outside valgrind. */

#include <stdint.h>
#include <stdlib.h>
#include <valgrind/memcheck.h>

extern unsigned long GC_get_gc_no(void);

/* v with its least significant byte marked undefined (x86_64 and arm64 are
   little-endian, so that byte is the first in memory). With CT_NO_TAINT set,
   v unchanged: the probe's no-taint run, which must report nothing. */
int64_t ctTaint(int64_t v) {
  volatile int64_t t = v;
  if (getenv("CT_NO_TAINT") == NULL) {
    VALGRIND_MAKE_MEM_UNDEFINED((void *)&t, 1);
  }
  return t;
}

/* A copy of v that memcheck treats as defined. */
int64_t ctDeclassify(int64_t v) {
  volatile int64_t t = v;
  VALGRIND_MAKE_MEM_DEFINED((void *)&t, sizeof t);
  return t;
}

/* A summary of the undefined-bit mask of v (a 1 bit is undefined), read
   without branching on v: the mask's low 62 bits, with bit 0 also set when
   a higher bit is undefined. A probe's Int holds 63 bits, so the raw mask
   could panic the foreign-call range check; the summary is non-zero exactly
   when the mask is. Zero outside valgrind. */
int64_t ctVbits(int64_t v) {
  int64_t word = v;
  uint64_t vbits = 0;
  VALGRIND_GET_VBITS(&word, &vbits, sizeof word);
  return (int64_t)(vbits & 0x3fffffffffffffffULL) | (int64_t)(vbits >> 62 != 0);
}

/* The collector's collection count, so a probe can show none ran. */
int64_t ctGcCount(int64_t unused) {
  (void)unused;
  return (int64_t)GC_get_gc_no();
}

/* One byte of a heap block that was never written. Its memcheck origin is
   the allocation, not a client request: the harness control for a probe
   that reads uninitialised memory. */
int64_t ctUninitByte(int64_t unused) {
  (void)unused;
  volatile unsigned char *block = malloc(16);
  if (block == NULL) {
    return 0;
  }
  int64_t v = block[3];
  free((void *)block);
  return v;
}
