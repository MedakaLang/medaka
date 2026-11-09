#define LEASE_FIXTURE_MAIN unused_lease_fixture_main
#include "stdio_lease_fixture.c"

/* One live lease, two owned CLOEXEC pins, and no native pointer in Medaka. */
static long long generation, live;
static int interrupted_read;
static int initial_flags[2];
static long long tagged(long long n) { return n * 2 + 1; }
static long long failure(int error) { return mdk_err(tagged(error)); }
static void unpin(void) {
  for (int i = 0; i < 2; ++i) if (pins[i] >= 0) {
    assert(!close(pins[i])); pins[i] = -1;
  }
  claimed = 0;
}
static int valid(long long token, int direction) {
  if (!live || token != live || direction < 0 || direction > 1) return EBADF;
  for (int i = 0; i < 2; ++i) {
    struct stat borrowed, pinned;
    int a = fcntl(i, F_GETFL), b = fcntl(pins[i], F_GETFL);
    if (fstat(i, &borrowed) || fstat(pins[i], &pinned) || a < 0 || b < 0) return EBADF;
    if (!(a & O_NONBLOCK) || !(b & O_NONBLOCK) ||
        (a & O_ACCMODE) != (i ? O_WRONLY : O_RDONLY) ||
        (b & O_ACCMODE) != (i ? O_WRONLY : O_RDONLY)) return EINVAL;
    if (!disabled("identity") &&
        (!same(&borrowed, &endpoints[i]) || !same(&pinned, &endpoints[i]))) return ESTALE;
  }
  return 0;
}
long long mdk_transport_acquire(long long unit) {
  (void)unit;
  if (live) return failure(EBUSY);
  if (generation == 0x3fffffffffffffffLL) return failure(EOVERFLOW);
  if (claim()) { unpin(); return failure(EINVAL); }
  live = tagged(++generation);
  event("acquired", (int)generation, 0);
  return mdk_ok(live);
}
long long mdk_transport_read(long long token, long long limit) {
  long long n = limit >> 1;
  int error = valid(token, 0);
  if (error) return failure(error);
  if (n <= 0 || n > 4096) return failure(EINVAL);
  long long *block = mdk_byteblock_alloc(n);
  ssize_t got;
  if (getenv("TRANSPORT_INJECT_EINTR") && !interrupted_read++) {
    errno = EINTR; got = -1;
    event("injected_eintr", 1, EINTR);
  } else got = read(pins[0], mdk_byteblock_bytes((long long)block), (size_t)n);
  if (got < 0) {
    if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return mdk_ok(mdk_none());
    return failure(errno);
  }
  block[1] = got;
  if (got && disabled("bytes")) mdk_byteblock_bytes((long long)block)[0] ^= 1;
  event("transport_read", (int)got, 0);
  return mdk_ok(mdk_some((long long)block));
}
long long mdk_transport_write(long long token, long long block, long long offset, long long count) {
  long long start = offset >> 1, n = count >> 1;
  int error = valid(token, 1);
  if (error) return failure(error);
  if (!mdk_is_byteblock(block) || start < 0 || n < 0 || n > 4096 ||
      start > mdk_byteblock_count(block) || n > mdk_byteblock_count(block) - start) return failure(EINVAL);
  if (!n) return mdk_ok(mdk_some(tagged(0)));
  ssize_t sent = write(pins[1], mdk_byteblock_bytes(block) + start, (size_t)n);
  if (sent < 0) {
    if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return mdk_ok(mdk_none());
    return failure(errno);
  }
  event("transport_write", (int)sent, 0);
  return mdk_ok(mdk_some(tagged(sent)));
}
long long mdk_transport_descriptor(long long token, long long direction) {
  long long d = direction >> 1;
  if (d < 0 || d > 1) return failure(EINVAL);
  int error = valid(token, (int)d);
  return error ? failure(error) : mdk_ok(tagged(pins[d]));
}
long long mdk_transport_read_descriptor(long long token) {
  return mdk_transport_descriptor(token, tagged(0));
}
long long mdk_transport_write_descriptor(long long token) {
  return mdk_transport_descriptor(token, tagged(1));
}
long long mdk_transport_release(long long token) {
  if (!live || token != live) return failure(EBADF);
  /* Identity errors retain the pins; release must still reclaim them. */
  unpin(); live = 0;
  event("released", (int)generation, 0);
  return mdk_ok(1);
}

/* This acknowledged test barrier never transfers target bytes. The observer
   supplies replacement descriptors; only the compiled target calls transport. */
long long mdk_transport_stage(long long number) {
  int n = (int)(number >> 1);
  event("stage", n, 0);
  char ack;
  assert(read(control_fd, &ack, 1) == 1 && ack == 'R');
  if (n == 18) {
    int replacement = atoi(getenv("TRANSPORT_REPLACEMENT_OUT_FD"));
    assert(dup2(replacement, 1) == 1);
  }
  if (n == 3 && getenv("TRANSPORT_SWAP")) {
    int replacement = atoi(getenv("TRANSPORT_REPLACEMENT_FD"));
    assert(dup2(replacement, pins[0]) == pins[0]);
    event("pin_replaced", pins[0], 0);
  }
  return 1;
}
int main(int argc, char **argv) {
  report_fd = atoi(getenv("TRANSPORT_REPORT_FD"));
  control_fd = atoi(getenv("TRANSPORT_CONTROL_FD"));
  mutation = getenv("TRANSPORT_MUTATION"); scenario = "transport";
  int before = fd_count();
  for (int i = 0; i < 2; ++i) initial_flags[i] = fcntl(i, F_GETFL);
  int result = embedded_runtime_main(argc, argv);
  event("compiled_main_returned", result, 0);
  assert(mdk_process_test_roots() == 0);
  for (int i = 0; i < 8; ++i) assert(atomic_load(&submissions[i].phase) == SUBMISSION_FREE);
  atomic_store(&shutdown_owner, 1);
  assert(!sem_post(&submission_jobs));
  assert(!GC_pthread_join(owner_thread, NULL));
  assert(!sem_destroy(&submission_jobs));
  event("owner_thread_joined", 1, 0);
  event("live_handles", live != 0, 0);
  event("fd_delta", fd_count() - before, 0);
  for (int i = 0; i < 2; ++i) event("borrowed_flags", fcntl(i, F_GETFL) == initial_flags[i], i);
  if (live) { unpin(); live = 0; return 1; }
  return result;
}
