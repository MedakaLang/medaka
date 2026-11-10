/* Third round: base+index SOURCE (the shape emitted Medaka code has: every
 * array read is word + 8*(i+1)) with a data-dependent exit, so the exit value
 * of i is not a closed form and a post-loop read uses the IV's exit value.
 *   clang -O2 -S -o lsr_end_pointer3.s lsr_end_pointer3.c
 *   clang -target arm64-apple-macos13 -O2 -S -o lsr_end_pointer3.arm64.s lsr_end_pointer3.c */
long long cons(long long h, long long t);

/* walk while the element is nonzero, consing each; then reread the last one */
long long scan_then_back(const long long *arr) {
  long long n = arr[0], s = 1, i = 0;
  while (i < n && arr[i + 1] != 1) {
    s = cons(arr[i + 1], s);
    i++;
  }
  return i > 0 ? cons(arr[i], s) : s;
}

/* the same, with the allocating call after the index step */
long long scan_step_then_back(const long long *arr) {
  long long n = arr[0], s = 1, i = 0;
  while (i < n && arr[i + 1] != 1) {
    long long x = arr[i + 1];
    i++;
    s = cons(x, s);
  }
  return i > 0 ? cons(arr[i], s) : s;
}
