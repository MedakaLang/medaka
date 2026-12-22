#define _GNU_SOURCE
#include "medaka_stdio.h"
#include "medaka_runtime.h"
#include <errno.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <fcntl.h>
#include <string.h>
#include <time.h>
#include <sys/stat.h>
#include <unistd.h>

#define STDIO_CALL_CAP 4096
#define STDIO_PIN_FLOOR 10

void mdk_flushstdout(long long);

static long long generation, live;
static int pins[2] = {-1, -1};
static int saved_flags[2];
static int exit_hook_registered;

/* Termination while the channel is open (the contract is in medaka_stdio.h).
   The handler runs on whichever thread the kernel picks. It uses a lock-free
   atomic, clock_gettime, signal and raise, all allowed in a handler. Nothing
   wakes the reader: `readUntil` parks for at most 10 ms at a time, so it sees
   the request on its next attempt. */
#if ATOMIC_LLONG_LOCK_FREE != 2
#error "the termination handler needs a lock-free atomic long long"
#endif
static const int ending[] = {SIGHUP, SIGINT, SIGTERM};
#define ENDING_COUNT ((int)(sizeof ending / sizeof ending[0]))
#define ENDING_GRACE_MS 3000
/* The first such signal, with the monotonic millisecond it came at above its
   low byte, or 0. One word, so no handler sees the one without the other. */
static atomic_llong asked_to_end;

static void note_ending(int sig) {
  int saved = errno;
  struct timespec t = {0, 0};
  clock_gettime(CLOCK_MONOTONIC, &t);
  long long now = (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000, first = 0;
  if (!atomic_compare_exchange_strong(&asked_to_end, &first, now << 8 | sig) &&
      now - (first >> 8) >= ENDING_GRACE_MS) {
    /* Blocked while its handler runs, so it ends the process on return. */
    signal(sig, SIG_DFL);
    raise(sig);
  }
  errno = saved;
}
/* Only a default disposition is taken: an ignored signal stays ignored, and a
   handler the program installed stays in charge. Without the exit hook a
   signal held back could not be delivered, so none is. */
static void take_signals(void) {
  if (!exit_hook_registered || atomic_load(&asked_to_end)) return;
  struct sigaction ours, now;
  memset(&ours, 0, sizeof ours);
  ours.sa_handler = note_ending;
  sigemptyset(&ours.sa_mask);
  ours.sa_flags = SA_RESTART;
  for (int i = 0; i < ENDING_COUNT; ++i)
    if (!sigaction(ending[i], NULL, &now) && now.sa_handler == SIG_DFL)
      sigaction(ending[i], &ours, NULL);
}
static void give_signals_back(void) {
  struct sigaction now;
  for (int i = 0; i < ENDING_COUNT; ++i)
    if (!sigaction(ending[i], NULL, &now) && now.sa_handler == note_ending)
      signal(ending[i], SIG_DFL);
}

static long long box_int(long long n) { return n * 2 + 1; }
static long long fail(int kind, int err, const char *message) {
  long long *tuple = mdk_alloc(4 * sizeof(long long));
  tuple[0] = MDK_TUPLE_TAG; tuple[1] = box_int(kind); tuple[2] = box_int(err);
  tuple[3] = mdk_runtime_string(message);
  return mdk_err((long long)tuple);
}
static long long stale(void) { return fail(MDK_STDIO_CLOSED, 0, "stdio channel closed"); }
static long long invalid(const char *message) { return fail(MDK_STDIO_INVALID, 0, message); }
static int is_byteblock(long long w) {
  return (w & 1) == 0 && ((const long long *)w)[0] == MDK_BYTEBLOCK_TAG;
}
static void drop_pins(void) {
  for (int i = 0; i < 2; ++i) if (pins[i] >= 0) { close(pins[i]); pins[i] = -1; }
}
static int put_flags(void) {
  int bad = 0;
  for (int i = 0; i < 2; ++i) if (fcntl(pins[i], F_SETFL, saved_flags[i]) < 0) bad = errno;
  return bad;
}
static int same_file(int a, int b) {
  struct stat x, y;
  return !fstat(a, &x) && !fstat(b, &y) && x.st_dev == y.st_dev && x.st_ino == y.st_ino;
}

static void restore_at_exit(void);

long long mdk_stdio_open(long long unit) {
  mdk_performed_extern("stdioOpenRaw", 0);
  (void)unit;
  mdk_session_withheld("hand over its standard streams", MDK_SESSION_BUILD_INSTEAD);
  if (live) return fail(MDK_STDIO_BUSY, 0, "stdio channel already open");
  if (generation == 0x3fffffffffffffffLL) return fail(MDK_STDIO_FAILED, EOVERFLOW, "stdio token space exhausted");
  if (mdk_stdin_legacy_read) return fail(MDK_STDIO_UNSUPPORTED, 0, "stdin was already read through legacy input");
  if (same_file(1, 2)) return fail(MDK_STDIO_UNSUPPORTED, 0, "stdout and stderr are the same file");
  if (same_file(0, 2)) return fail(MDK_STDIO_UNSUPPORTED, 0, "stdin and stderr are the same file");
  int stage = 0, err = 0, null_in = -1;
  pins[0] = fcntl(0, F_DUPFD_CLOEXEC, STDIO_PIN_FLOOR);
  if (pins[0] < 0) { err = errno; goto unwind; }
  pins[1] = fcntl(1, F_DUPFD_CLOEXEC, STDIO_PIN_FLOOR);
  if (pins[1] < 0) { err = errno; goto unwind; }
  for (int i = 0; i < 2; ++i) {
    saved_flags[i] = fcntl(pins[i], F_GETFL);
    if (saved_flags[i] < 0) { err = errno; goto unwind; }
  }
  null_in = open("/dev/null", O_RDONLY | O_CLOEXEC);
  if (null_in < 0) { err = errno; goto unwind; }
  stage = 1;
  for (int i = 0; i < 2; ++i)
    if (fcntl(pins[i], F_SETFL, saved_flags[i] | O_NONBLOCK) < 0) { err = errno; goto unwind; }
  stage = 2;
  if (dup2(null_in, 0) < 0) { err = errno; goto unwind; }
  stage = 3;
  if (dup2(2, 1) < 0) { err = errno; goto unwind; }
  close(null_in);
  if (!exit_hook_registered && atexit(restore_at_exit) == 0) exit_hook_registered = 1;
  take_signals();
  live = box_int(++generation);
  return mdk_ok(live);
unwind:
  if (stage >= 3) dup2(pins[1], 1);
  if (stage >= 2) dup2(pins[0], 0);
  if (stage >= 1) put_flags();
  if (null_in >= 0) close(null_in);
  drop_pins();
  return fail(MDK_STDIO_FAILED, err, "open stdio channel");
}

long long mdk_stdio_try_read(long long token, long long limit_word) {
  mdk_performed_extern("stdioTryReadRaw", 0);
  if (!live || token != live) return stale();
  long long limit = limit_word >> 1;
  if (limit < 1 || limit > STDIO_CALL_CAP) return invalid("invalid read limit");
  unsigned char buf[STDIO_CALL_CAP];
  ssize_t n = atomic_load(&asked_to_end) ? 0 : read(pins[0], buf, (size_t)limit);
  if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) return mdk_ok(mdk_none());
  if (n < 0) return fail(MDK_STDIO_FAILED, errno, "read stdio channel");
  size_t size = 16 + ((size_t)n + 7) / 8 * 8;
  long long *block = mdk_alloc(size);
  memset(block, 0, size); block[0] = MDK_BYTEBLOCK_TAG; block[1] = n;
  memcpy((char *)block + 16, buf, (size_t)n);
  return mdk_ok(mdk_some((long long)block));
}

long long mdk_stdio_try_write(long long token, long long block_word, long long offset_word,
                              long long count_word) {
  mdk_performed_extern("stdioTryWriteRaw", 0);
  if (!live || token != live) return stale();
  long long offset = offset_word >> 1, count = count_word >> 1;
  if (!is_byteblock(block_word)) return invalid("not a byte block");
  const long long *block = (const long long *)block_word;
  long long length = block[1];
  if (offset < 0 || count < 0 || count > STDIO_CALL_CAP || offset > length || count > length - offset)
    return invalid("invalid write window");
  if (!count) return mdk_ok(mdk_some(box_int(0)));
  ssize_t n = write(pins[1], (const char *)block + 16 + offset, (size_t)count);
  if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) return mdk_ok(mdk_none());
  if (n < 0) return fail(MDK_STDIO_FAILED, errno, "write stdio channel");
  return mdk_ok(mdk_some(box_int(n)));
}

long long mdk_stdio_fd(long long token, long long direction_word) {
  mdk_performed_extern("stdioFdRaw", 0);
  if (!live || token != live) return stale();
  long long direction = direction_word >> 1;
  if (direction < 0 || direction > 1) return invalid("invalid direction");
  return mdk_ok(box_int(pins[direction]));
}

static int restore(void) {
  int err = 0;
  give_signals_back();
  mdk_flushstdout(0);
  if (dup2(pins[0], 0) < 0) err = errno;
  if (dup2(pins[1], 1) < 0) err = errno;
  int flags = put_flags();
  if (flags && !err) err = flags;
  drop_pins();
  live = 0;
  /* Reads during the lease hit /dev/null: EOF is sticky in libc and nothing
     real was consumed, so both are cleared for post-release legacy reads. */
  clearerr(stdin);
  mdk_stdin_legacy_read = 0;
  return err;
}

static void restore_at_exit(void) {
  if (live) restore();
  int sig = (int)(atomic_load(&asked_to_end) & 0xff);
  if (!sig) return;
  /* The program has finished; now the signal has the effect it was sent for,
     so whoever waits for this process sees that it was terminated. libc has
     yet to flush its streams, and a killed process never does. */
  mdk_flushstdout(0);
  raise(sig);
}

long long mdk_stdio_release(long long token) {
  mdk_performed_extern("stdioReleaseRaw", 0);
  if (!live || token != live) return stale();
  int err = restore();
  return err ? fail(MDK_STDIO_FAILED, err, "release stdio channel") : mdk_ok(box_int(1));
}
