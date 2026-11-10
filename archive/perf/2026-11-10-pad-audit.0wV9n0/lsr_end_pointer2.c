/* Second round: shapes where the walk that reaches the end pointer is
 * followed by more reads of the same cell.  If clang derives those reads from
 * the end pointer and drops the base, the end pointer is the only reference
 * live across the allocating call.
 *   clang -O2 -S -o lsr_end_pointer2.s lsr_end_pointer2.c
 *   clang -target arm64-apple-macos13 -O2 -S -o lsr_end_pointer2.arm64.s lsr_end_pointer2.c */
long long cons(long long h, long long t);
long long note(long long x);

/* forward pass with an opaque call per element, then a reverse pass */
long long two_pass(const long long *arr) {
  long long n = arr[0], s = 1;
  for (long long i = 0; i < n; i++) s = note(arr[i + 1]);
  for (long long i = n - 1; i >= 0; i--) s = cons(arr[i + 1], s);
  return s;
}

/* forward walk that allocates, then rereads the last element */
long long walk_then_last(const long long *arr) {
  long long n = arr[0], s = 1;
  for (long long i = 0; i < n; i++) s = cons(arr[i + 1], s);
  return n > 0 ? cons(arr[n], s) : s;
}

/* hand-written C end-pointer idiom: p runs to end, then reads back */
long long ptr_forward_then_back(const long long *arr) {
  const long long *p = arr + 1, *end = arr + 1 + arr[0];
  long long s = 1;
  while (p != end) s = cons(*p++, s);
  if (p != arr + 1) s = cons(p[-1], s);
  return s;
}
