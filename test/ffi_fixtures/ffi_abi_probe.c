/* ffi_abi_probe.c — the C half of the #2074 FFI lowering gate.
 *
 * ⚠️ A NEW FILE KIND under test/: plain C, compiled and linked into a `medaka
 * build` output by test/diff_compiler_llvm_ffi.sh.  Nothing else in the tree
 * reads it.  It is deliberately written the way a REAL C library would be — plain
 * C types, no Medaka header, no knowledge of the tagged value representation —
 * because that is the whole property under test: `compiler/FFI-ABI.md` §2 says
 * the compiler untags/unboxes on the way out and re-tags/copies on the way in, so
 * a C function that knew anything about Medaka's representation would be testing
 * the wrong contract.
 *
 * 🚨 THE FUNCTION NAMES ARE camelCase ON PURPOSE.  #2074's contract is that a
 * declared extern's name is the C symbol VERBATIM — `call @ffiAddInts`, not
 * `@mdk_ffiAddInts` and not a snake_case transliteration.  Renaming these to
 * idiomatic C spelling would break the link, which is precisely the assertion.
 *
 * Every function's Medaka counterpart is declared in ffi_abi_probe.mdk; the
 * expected values are hand-computed in that file's header, not captured. */

#include <string.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

/* §2.1 immediates — plain int64_t both directions, no tag anywhere. */
long long ffiAddInts(long long a, long long b) { return a + b; }

/* Bool: C's own `bool`, both directions. */
bool ffiNegate(bool b) { return !b; }
bool ffiAbove(double x, double y) { return x > y; }

/* Char: a codepoint, plain. */
long long ffiCharNext(long long cp) { return cp + 1; }

/* §2.2 Float — an unboxed C double both directions; the caller never sees, and
 * this function could never dereference, a Medaka `{header, double}` cell. */
double ffiScale(double x, double y) { return x * y; }

/* §2.3 String, Medaka → C: a borrowed NUL-terminated const char*.  Counts BYTES,
 * so a multi-byte UTF-8 input distinguishes a byte count from a codepoint count. */
long long ffiByteLen(const char *s) { return (long long)strlen(s); }

/* §2.3 String, C → Medaka: the returned buffer is C-OWNED and must be COPIED by
 * the compiler, never adopted.  Static on purpose: if the copy were skipped, the
 * next call would visibly clobber the previously returned Medaka String. */
static char ffiEchoBuf[64];
const char *ffiEcho(const char *s) {
  size_t n = strlen(s);
  if (n > sizeof(ffiEchoBuf) - 2) n = sizeof(ffiEchoBuf) - 2;
  memcpy(ffiEchoBuf, s, n);
  ffiEchoBuf[n] = '!';
  ffiEchoBuf[n + 1] = '\0';
  return ffiEchoBuf;
}

/* §2.3 String, hostile C → Medaka returns.  These byte arrays exercise the
 * complete inbound validity contract directly: the valid rows are canonical
 * Unicode scalar UTF-8, while each invalid row violates one distinct rule.
 * Octal escapes keep every byte unambiguous across C compilers. */
const char *ffiStringNull(void) { return NULL; }
const char *ffiStringAscii(void) { return "ASCII"; }
const char *ffiStringTwo(void) { return "\302\242"; }       /* U+00A2 */
const char *ffiStringThree(void) { return "\342\202\254"; } /* U+20AC */
const char *ffiStringFour(void) { return "\360\237\230\200"; } /* U+1F600 */

const char *ffiStringStray(void) { return "\200"; }
const char *ffiStringBadCont(void) { return "\342(\241"; }
const char *ffiStringTruncated(void) { return "\342\202"; }
const char *ffiStringOverlong(void) { return "\300\257"; }
const char *ffiStringSurrogate(void) { return "\355\240\200"; }
const char *ffiStringTooHigh(void) { return "\364\220\200\200"; }

/* §2.4 Array Int, Medaka → C: a flat, UNTAGGED int64_t buffer.  If the compiler
 * handed over the live cell instead, every element would read back as 2*v+1 and
 * the sum would be wrong rather than merely different — which is exactly the
 * point of asserting the value, not the exit code.  The length is an ordinary
 * author-written parameter: §2.4 specifies a bare pointer, so the C signature
 * carries its own length channel. */
long long ffiSumInts(const long long *xs, long long n) {
  long long acc = 0;
  for (long long i = 0; i < n; i++) acc += xs[i];
  return acc;
}

/* §2.6 Unit RETURN — a C `void` function, the commonest foreign shape.  Called
 * for effect only; it accumulates into a counter the next function reads back, so
 * "the call actually happened" is observable in the program's output. */
static long long ffiNotes;
void ffiNote(const char *s) { ffiNotes += (long long)strlen(s); }

/* §2.6 Unit PARAMETER — marshals to nothing, so this takes NO C argument at all
 * despite its Medaka signature being `Unit -> Int`. */
long long ffiNotesLen(void) { return ffiNotes; }

/* Mixed spine: three different marshallings in one signature, returning a
 * fourth. */
double ffiMix(long long i, double f, const char *s) {
  return (double)i + f + (double)strlen(s);
}

/* ── #2128: inbound Bool/Char that a REAL C library is free to return ────────
 *
 * The functions above are all well-behaved.  A C library is under NO obligation to
 * return a value inside Medaka's `Bool`/`Char` subsets (FFI-ABI.md §2.1a).
 *
 * Bool: a function that returns `bool` sets the low 8 bits of the return register
 * and may leave anything above them.  No C compiler can be made to leave garbage in
 * a `bool`, so these return the whole register instead: 0xdeadbeefcafe00 above the
 * byte under test.  Declared `Bool`, they are what a `bool` function may be. */
#define DIRTY(byte) (0xdeadbeefcafe0000u | (byte))
uint64_t cBoolFalse(void) { return DIRTY(0); }
uint64_t cBoolOne(void) { return DIRTY(1); }
/* Bytes C itself never puts in a `bool`.  42 and 2 have a clear low bit, so a
 * reading of that bit alone calls them false; 128 is the byte's sign bit. */
uint64_t cBool42(void) { return DIRTY(42); }
uint64_t cBool2(void) { return DIRTY(2); }
uint64_t cBool128(void) { return DIRTY(128); }

/* A `bool` argument as the 32 bits of its register: 0 or 1 when the caller
 * extended it, as Apple's arm64 ABI and C compilers for x86-64 expect. */
int32_t cBoolArgWord(uint32_t b) { return (int32_t)b; }
/* `bool` arguments that spill to the stack, where each is one slot. */
bool cBoolNinth(bool a, bool b, bool c, bool d, bool e, bool f, bool g, bool h, bool i) {
  return i && !(a || b || c || d || e || f || g || h);
}

/* The yes-or-no `int`: 256 is yes, and its low byte is 0.  Twice, because one C
 * symbol has one signature in a program. */
int cIntYes(void) { return 256; }
int cIntYesAsBool(void) { return 256; }

/* Char, in range: 65 = 'A'. */
long long cCharA(void) { return 65; }
/* Char, above charMaxBound (1114111). */
long long cCharBig(void) { return 1200000; }
/* Char, negative — a distinct arm because it reads as a HUGE unsigned, so it
 * pins that the range check is unsigned rather than a signed `<=` that a
 * negative would sail through. */
long long cCharNeg(void) { return -1; }
/* Char, INSIDE the bounds but still not a Char: 0xD800 is the low end of the
 * UTF-16 surrogate window, which is excluded from the Unicode scalar values
 * (runtime/medaka_rt.c `mdk_char_from_code`, and the lexer, and `charFromCode`,
 * all agree).  The third arm, and the one a BOUNDS-only check cannot catch — it
 * is exactly what the check was before the ffi-boundary-honesty review round
 * (S0-1): `icmp ult i64 %r, 1114112` alone accepted this and `println` emitted
 * malformed UTF-8 at exit 0. */
long long cCharSurrogate(void) { return 0xD800; }

/* ── #2164: §2.4 COPY-BACK — a C function that FILLS a caller-allocated array ──
 *
 * The mirror of ffiSumInts.  That one only READS the buffer, so it passes even
 * with the copy-back missing; this one WRITES, which is the half that was
 * silently discarded before #2164 (the C side filled the throwaway §2.4 copy and
 * the Medaka array came back unchanged, at exit 0).
 *
 * Deliberately writes a CONSTANT rather than a function of the input, so the
 * expected sum is hand-computable without reference to what was in the array
 * before: 99 * 3 = 297, versus 1 + 2 + 3 = 6 for the untouched array. */
void ffiFill99(long long *xs, long long n) {
  for (long long i = 0; i < n; i++) xs[i] = 99;
}

/* Cell 14: the fixed-width C twins (FFI-ABI.md §2.1b).  Each function prints the
 * value it RECEIVED, formatted at its own C type, so a missing or doubled
 * extension shows as a wrong line on the C side before Medaka prints the result;
 * each returns a value one step past its argument in its own type's wrap. */
uint8_t ffiFwU8(uint8_t x) { printf("C u8 %u\n", (unsigned)x); fflush(stdout); return (uint8_t)(x + 1u); }
uint16_t ffiFwU16(uint16_t x) { printf("C u16 %u\n", (unsigned)x); fflush(stdout); return (uint16_t)(x + 1u); }
uint32_t ffiFwU32(uint32_t x) { printf("C u32 %u\n", x); fflush(stdout); return x + 1u; }
int32_t ffiFwI32(int32_t x) {
  printf("C i32 %d\n", x); fflush(stdout);
  return x == INT32_MAX ? INT32_MIN : x + 1;
}
uint64_t ffiFwU64(uint64_t x) { printf("C u64 %llu\n", (unsigned long long)x); fflush(stdout); return x + 1u; }
int64_t ffiFwI64(int64_t x) {
  printf("C i64 %lld\n", (long long)x); fflush(stdout);
  return x == INT64_MAX ? INT64_MIN : x + 1;
}
/* Returns at each type's far edge, where a sign extension in place of a zero
 * extension (or the reverse) changes the number. */
uint32_t ffiFwU32Max(void) { return UINT32_MAX; }
int32_t ffiFwI32Min(void) { return INT32_MIN; }
uint64_t ffiFwU64Max(void) { return UINT64_MAX; }
int64_t ffiFwI64Min(void) { return INT64_MIN; }

/* Cell 15 (#3477): an int64_t that an `Int` result cannot hold, and one it can. */
int64_t ffiIntTooBig(void) { return INT64_MAX; }
int64_t ffiIntLowest(void) { return -((int64_t)1 << 62); }

/* Cell 16: a copy-back word an `Array Int` cannot hold.  Only element 1 is out of
 * range; the call must stop the program rather than store any of them. */
void ffiFillBig(long long *xs, long long n) {
  for (long long i = 0; i < n; i++) xs[i] = 7;
  if (n > 1) xs[1] = INT64_MAX;
}
