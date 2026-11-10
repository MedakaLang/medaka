/* Does clang -O2 keep only a one-past-the-end pointer live across an
 * allocating call?  Three loops over Medaka-shaped variable-length cells
 * (Array [count | elems...], ByteBlock [tag | count | bytes...]) that call an
 * allocator (`cons`) per element.  Compile with
 *   clang -O2 -S -o lsr_end_pointer.s lsr_end_pointer.c
 * and read which register survives each `call cons`. */
long long cons(long long h, long long t);

/* reverse walk building a list in order (mdk_list_append's shape) */
long long arr_to_list(const long long *arr) {
  long long n = arr[0], acc = 1;
  for (long long i = n - 1; i >= 0; i--) acc = cons(arr[i + 1], acc);
  return acc;
}

/* forward walk, consing onto acc */
long long arr_rev_list(const long long *arr) {
  long long n = arr[0], acc = 1;
  for (long long i = 0; i < n; i++) acc = cons(arr[i + 1], acc);
  return acc;
}

/* ByteBlock reverse walk, one allocation per byte */
long long bytes_to_list(const unsigned char *bb) {
  long long n = ((const long long *)bb)[1], acc = 1;
  for (long long i = n - 1; i >= 0; i--)
    acc = cons(((long long)bb[16 + i] << 1) | 1, acc);
  return acc;
}

/* pointer-style reverse walk from an end pointer, as hand-written C would */
long long arr_to_list_ptr(const long long *arr) {
  const long long *p = arr + 1 + arr[0], *start = arr + 1;
  long long acc = 1;
  while (p != start) acc = cons(*--p, acc);
  return acc;
}
