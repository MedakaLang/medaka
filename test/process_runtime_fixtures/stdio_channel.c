#define _GNU_SOURCE
#include "medaka_stdio.h"
#include "medaka_runtime.h"
const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <time.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

long long mdk_read_line_opt(long long);
long long mdk_read_exactly(long long);
long long mdk_read_all(long long);

/* This definition stands before libc's for the runtime linked here. A dup2 onto
   descriptor n fails while deny_dup2[n] is above zero, once per count. */
static int deny_dup2[2];
int dup2(int from, int to) {
  static int (*real)(int, int);
  if (!real) real = (int (*)(int, int))dlsym(RTLD_NEXT, "dup2");
  if ((to == 0 || to == 1) && deny_dup2[to] > 0) { --deny_dup2[to]; errno = EBUSY; return -1; }
  return real(from, to);
}

/* The same for poll: a wait for standard input first writes the next of
   `pieces` to `feed`, so a reader finds each one missing before it comes, and
   the end of input after the last. */
static const char *const *pieces;
static int feed;
int poll(struct pollfd *fds, nfds_t n, int timeout) {
  static int (*real)(struct pollfd *, nfds_t, int);
  if (!real) real = (int (*)(struct pollfd *, nfds_t, int))dlsym(RTLD_NEXT, "poll");
  if (n == 1 && fds[0].fd == 0 && pieces) {
    if (*pieces) { if (write(feed, *pieces, strlen(*pieces)) < 0) _exit(1); ++pieces; }
    else { close(feed); pieces = NULL; }
  }
  return real(fds, n, timeout);
}

static int checks, log_fd;
#define CHECK(x) do { ++checks; if (!(x)) { dprintf(log_fd, "FAIL line %d: %s\n", __LINE__, #x); _exit(1); } } while (0)
static long long boxed(long long n) { return n * 2 + 1; }
static long long field(long long v, int i) { return ((long long *)v)[i]; }
static long long block(const char *bytes, int n) {
  long long *p = mdk_alloc(16 + n + 8);
  p[0] = MDK_BYTEBLOCK_TAG; p[1] = n; memcpy((char *)p + 16, bytes, (size_t)n);
  return (long long)p;
}
static int is_ok(long long r) { return field(r, 0) == MDK_TAG_OK; }
static int err_kind(long long r) {
  CHECK(field(r, 0) == MDK_TAG_ERR);
  return (int)(field(field(r, 1), 1) >> 1);
}
static int err_errno(long long r) { return (int)(field(field(r, 1), 2) >> 1); }
static long long ok_value(long long r) { CHECK(is_ok(r)); return field(r, 1); }
static int is_none(long long r) { return ok_value(r) == mdk_none(); }
static long long some_value(long long r) {
  long long o = ok_value(r);
  /* A `Some` has no cell: the word is its payload's. */
  CHECK(o != mdk_none());
  return o;
}
static int fd_count(void) { int n = 0; for (int i = 0; i < 256; ++i) if (fcntl(i, F_GETFD) >= 0) ++n; return n; }
static int same_file(int a, int b) {
  struct stat x, y;
  return !fstat(a, &x) && !fstat(b, &y) && x.st_dev == y.st_dev && x.st_ino == y.st_ino;
}
static int nonblocking(int fd) { return !!(fcntl(fd, F_GETFL) & O_NONBLOCK); }
static void drain(int fd, char *out, size_t cap) {
  size_t n = 0;
  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
  for (;;) {
    ssize_t k = read(fd, out + n, cap - 1 - n);
    if (k <= 0) break;
    n += (size_t)k;
  }
  out[n] = 0;
}
static void send_all(int fd, const char *s) { CHECK(write(fd, s, strlen(s)) == (ssize_t)strlen(s)); }

static int saved[3];
static void save_std(void) { for (int i = 0; i < 3; ++i) saved[i] = fcntl(i, F_DUPFD_CLOEXEC, 100); }
static void restore_std(void) { for (int i = 0; i < 3; ++i) CHECK(dup2(saved[i], i) == i); }

/* Wire fds 0/1/2 to fresh channels so a scenario owns what the unit repoints. */
static void expect_text(const char *got, const char *want) {
  if (strcmp(got, want)) dprintf(log_fd, "got '%s' want '%s'\n", got, want);
  CHECK(!strcmp(got, want));
}
static void expect_lacks(const char *got, const char *needle) { CHECK(!strstr(got, needle)); }
static void expect_has(const char *got, const char *needle) { CHECK(strstr(got, needle)); }

static void scenario_pipes(void) {
  int in[2], out[2], err[2];
  CHECK(!pipe(in) && !pipe(out) && !pipe(err));
  CHECK(dup2(in[0], 0) == 0 && dup2(out[1], 1) == 1 && dup2(err[1], 2) == 2);
  int flags0 = fcntl(0, F_GETFL), flags1 = fcntl(1, F_GETFL);
  int before = fd_count();
  printf("STRAY-PRE-OPEN\n");
  long long t = ok_value(mdk_stdio_open(1));
  CHECK(fd_count() == before + 2);
  int rpin = (int)(ok_value(mdk_stdio_fd(t, boxed(0))) >> 1), wpin = (int)(ok_value(mdk_stdio_fd(t, boxed(1))) >> 1);
  CHECK(rpin >= 10 && wpin >= 10 && (fcntl(rpin, F_GETFD) & FD_CLOEXEC) && (fcntl(wpin, F_GETFD) & FD_CLOEXEC));
  CHECK(nonblocking(rpin) && nonblocking(wpin));
  CHECK(same_file(1, 2) == 1);
  char c;
  CHECK(read(0, &c, 1) == 0);
  /* would-block, data, then EOF */
  CHECK(is_none(mdk_stdio_try_read(t, boxed(16))));
  send_all(in[1], "hello");
  long long got = some_value(mdk_stdio_try_read(t, boxed(16)));
  CHECK(field(got, 1) == 5 && !memcmp((char *)got + 16, "hello", 5));
  CHECK(is_none(mdk_stdio_try_read(t, boxed(16))));
  close(in[1]);
  got = some_value(mdk_stdio_try_read(t, boxed(16)));
  CHECK(field(got, 1) == 0);
  /* the limit bounds the block */
  /* write window */
  long long b = block("PROTO-OUT", 9);
  CHECK((some_value(mdk_stdio_try_write(t, b, boxed(0), boxed(5))) >> 1) == 5);
  CHECK((some_value(mdk_stdio_try_write(t, b, boxed(5), boxed(4))) >> 1) == 4);
  CHECK((some_value(mdk_stdio_try_write(t, b, boxed(9), boxed(0))) >> 1) == 0);
  /* stray output during the lease */
  printf("STRAY-PRINTF\n");
  CHECK(write(1, "STRAY-RAW\n", 10) == 10);
  char text[256];
  drain(out[0], text, sizeof text);
  expect_text(text, "PROTO-OUT");
  CHECK(is_ok(mdk_stdio_release(t)));
  CHECK(fd_count() == before - 1); /* the pins are gone; in[1] was closed above */
  CHECK(fcntl(0, F_GETFL) == flags0 && fcntl(1, F_GETFL) == flags1);
  CHECK(same_file(0, in[0]) && same_file(1, out[1]) && !same_file(1, 2));
  printf("AFTER\n");
  fflush(stdout);
  drain(out[0], text, sizeof text);
  expect_text(text, "AFTER\n");
  drain(err[0], text, sizeof text);
  expect_has(text, "STRAY-RAW\n");
  expect_has(text, "STRAY-PRINTF\n");
  expect_has(text, "STRAY-PRE-OPEN\n");
  restore_std();
  close(in[0]); close(out[0]); close(out[1]); close(err[0]); close(err[1]);
}

static void scenario_sockets(int shared) {
  int in[2], out[2], err[2];
  CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, in) && !socketpair(AF_UNIX, SOCK_STREAM, 0, out) && !pipe(err));
  CHECK(dup2(in[0], 0) == 0 && dup2(shared ? in[0] : out[0], 1) == 1 && dup2(err[1], 2) == 2);
  int peer_out = shared ? in[1] : out[1];
  CHECK(!nonblocking(0) && !nonblocking(1));
  long long t = ok_value(mdk_stdio_open(1));
  /* O_NONBLOCK lives on the shared open file description, so it is visible on fd 0/1 too */
  int rpin = (int)(ok_value(mdk_stdio_fd(t, boxed(0))) >> 1), wpin = (int)(ok_value(mdk_stdio_fd(t, boxed(1))) >> 1);
  CHECK(nonblocking(rpin) && nonblocking(wpin));
  CHECK(is_none(mdk_stdio_try_read(t, boxed(8))));
  send_all(in[1], "ping");
  long long got = some_value(mdk_stdio_try_read(t, boxed(8)));
  CHECK(field(got, 1) == 4 && !memcmp((char *)got + 16, "ping", 4));
  long long b = block("pong", 4);
  CHECK((some_value(mdk_stdio_try_write(t, b, boxed(0), boxed(4))) >> 1) == 4);
  char text[64];
  ssize_t n = recv(peer_out, text, sizeof text - 1, 0);
  CHECK(n == 4 && !memcmp(text, "pong", 4));
  CHECK(is_ok(mdk_stdio_release(t)));
  CHECK(!nonblocking(0) && !nonblocking(1));
  CHECK(same_file(0, in[0]) && same_file(1, shared ? in[0] : out[0]));
  restore_std();
  close(in[0]); close(in[1]); close(out[0]); close(out[1]); close(err[0]); close(err[1]);
}

static void scenario_merged_stderr(void) {
  int in[2], out[2];
  CHECK(!pipe(in) && !pipe(out));
  CHECK(dup2(in[0], 0) == 0 && dup2(out[1], 1) == 1 && dup2(out[1], 2) == 2);
  int flags0 = fcntl(0, F_GETFL), flags1 = fcntl(1, F_GETFL);
  int before = fd_count();
  /* refused before any effect: descriptors, flags and routing are as found */
  long long r = mdk_stdio_open(1);
  CHECK(err_kind(r) == MDK_STDIO_UNSUPPORTED);
  CHECK(fd_count() == before && fcntl(0, F_GETFL) == flags0 && fcntl(1, F_GETFL) == flags1);
  CHECK(same_file(0, in[0]) && same_file(1, out[1]) && same_file(1, 2));
  CHECK(write(1, "STILL-STDOUT\n", 13) == 13);
  char text[128];
  drain(out[0], text, sizeof text);
  expect_text(text, "STILL-STDOUT\n");
  restore_std();
  close(in[0]); close(in[1]); close(out[0]); close(out[1]);
}

/* fd 2 sharing a file with stdin would turn stderr nonblocking with the pin. */
static void scenario_stdin_stderr_shared(void) {
  int in[2], out[2];
  CHECK(!pipe(in) && !pipe(out));
  CHECK(dup2(in[0], 0) == 0 && dup2(out[1], 1) == 1 && dup2(in[0], 2) == 2);
  int flags0 = fcntl(0, F_GETFL), flags1 = fcntl(1, F_GETFL);
  int before = fd_count();
  long long r = mdk_stdio_open(1);
  CHECK(err_kind(r) == MDK_STDIO_UNSUPPORTED);
  CHECK(fd_count() == before && fcntl(0, F_GETFL) == flags0 && fcntl(1, F_GETFL) == flags1);
  restore_std();
  close(in[0]); close(in[1]); close(out[0]); close(out[1]);
}

/* A legacy read during the lease hits /dev/null; its EOF must not stick. */
static void scenario_sticky_eof(void) {
  int in[2], out[2];
  CHECK(!pipe(in) && !pipe(out));
  CHECK(dup2(in[0], 0) == 0 && dup2(out[1], 1) == 1);
  send_all(in[1], "LINE2\n");
  long long t = ok_value(mdk_stdio_open(1));
  CHECK(mdk_read_line_opt(1) == mdk_none());
  CHECK(is_ok(mdk_stdio_release(t)));
  CHECK(mdk_read_line_opt(1) != mdk_none());
  restore_std();
  close(in[0]); close(in[1]); close(out[0]); close(out[1]);
}

/* Normal return from main or exit() restores the borrowed descriptors. */
static void scenario_exit_restores(void) {
  int in[2], out[2], err[2];
  CHECK(!pipe(in) && !pipe(out) && !pipe(err));
  int flags_out = fcntl(out[1], F_GETFL), flags_in = fcntl(in[0], F_GETFL);
  fflush(stdout);
  pid_t pid = fork();
  CHECK(pid >= 0);
  if (pid == 0) {
    CHECK(dup2(in[0], 0) == 0 && dup2(out[1], 1) == 1 && dup2(err[1], 2) == 2);
    CHECK(is_ok(mdk_stdio_open(1)));
    exit(0);
  }
  int status = 0;
  CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
  CHECK(fcntl(out[1], F_GETFL) == flags_out && fcntl(in[0], F_GETFL) == flags_in);
  close(in[0]); close(in[1]); close(out[0]); close(out[1]); close(err[0]); close(err[1]);
}

/* After sticky_eof: any legacy read sets the process-wide flag, which only a release clears. */
static void scenario_legacy_read_first(void) {
  int in[2], out[2];
  CHECK(!pipe(in) && !pipe(out));
  CHECK(dup2(in[0], 0) == 0 && dup2(out[1], 1) == 1);
  send_all(in[1], "LINE1\nLINE2\n");
  CHECK(mdk_read_line_opt(1) != mdk_none());
  int flags0 = fcntl(0, F_GETFL), flags1 = fcntl(1, F_GETFL);
  int before = fd_count();
  CHECK(err_kind(mdk_stdio_open(1)) == MDK_STDIO_UNSUPPORTED);
  CHECK(fd_count() == before && fcntl(0, F_GETFL) == flags0 && fcntl(1, F_GETFL) == flags1);
  CHECK(same_file(0, in[0]) && same_file(1, out[1]));
  CHECK(mdk_read_line_opt(1) != mdk_none());
  restore_std();
  close(in[0]); close(in[1]); close(out[0]); close(out[1]);
}

static void catch_pipe(int signo) { (void)signo; }
static void scenario_epipe(void) {
  int in[2], out[2];
  CHECK(!pipe(in) && !pipe(out));
  CHECK(dup2(in[0], 0) == 0 && dup2(out[1], 1) == 1);
  struct sigaction mine, before, after;
  memset(&mine, 0, sizeof mine); mine.sa_handler = catch_pipe;
  CHECK(!sigaction(SIGPIPE, &mine, NULL));
  CHECK(!sigaction(SIGPIPE, NULL, &before));
  long long t = ok_value(mdk_stdio_open(1));
  close(out[0]);
  long long b = block("x", 1);
  long long r = mdk_stdio_try_write(t, b, boxed(0), boxed(1));
  CHECK(err_kind(r) == MDK_STDIO_FAILED && err_errno(r) == EPIPE);
  CHECK(!sigaction(SIGPIPE, NULL, &after) && after.sa_handler == before.sa_handler && after.sa_handler == catch_pipe);
  CHECK(is_ok(mdk_stdio_release(t)));
  CHECK(!sigaction(SIGPIPE, NULL, &after) && after.sa_handler == catch_pipe);
  signal(SIGPIPE, SIG_DFL);
  restore_std();
  close(in[0]); close(in[1]); close(out[1]);
}

/* Each case below runs in a child of its own, because a request to end lasts
   as long as the process. */
static void (*handler_of(int sig))(int) {
  struct sigaction now;
  CHECK(!sigaction(sig, NULL, &now));
  return now.sa_handler;
}
static int reads_end(long long t) { return field(some_value(mdk_stdio_try_read(t, boxed(16))), 1) == 0; }
static void catch_own(int signo) { (void)signo; }

static void end_requested(int sig) { /* bytes are waiting, and reads end all the same */
  int other = sig == SIGTERM ? SIGHUP : SIGTERM;
  long long t = ok_value(mdk_stdio_open(1));
  CHECK(!raise(sig));
  CHECK(reads_end(t) && reads_end(t));
  CHECK(!raise(other) && reads_end(t));
  CHECK((some_value(mdk_stdio_try_write(t, block("bye", 3), boxed(0), boxed(3))) >> 1) == 3);
  CHECK(is_ok(mdk_stdio_release(t)));
  for (int s = 1; s < 16; ++s)
    if (s == SIGHUP || s == SIGINT || s == SIGTERM) CHECK(handler_of(s) == SIG_DFL);
  t = ok_value(mdk_stdio_open(1));
  CHECK(reads_end(t) && handler_of(SIGINT) == SIG_DFL);
  CHECK(is_ok(mdk_stdio_release(t)));
  printf(" AFTER");
  exit(3);
}
static void end_unreleased(int sig) { CHECK(is_ok(mdk_stdio_open(1)) && !raise(sig)); exit(0); }
static void end_repeated(int sig) {
  long long t = ok_value(mdk_stdio_open(1));
  CHECK(!raise(sig) && !raise(sig) && !raise(SIGINT) && !raise(SIGTERM) && reads_end(t));
  exit(0);
}
static void end_insisted(int sig) {
  CHECK(is_ok(mdk_stdio_open(1)) && !raise(sig == SIGINT ? SIGTERM : SIGINT));
  struct timespec grace = {3, 100000000};
  CHECK(!nanosleep(&grace, NULL));
  raise(sig); _exit(0);
}
static void end_after_release(int sig) {
  CHECK(is_ok(mdk_stdio_release(ok_value(mdk_stdio_open(1)))));
  raise(sig); _exit(0);
}
static void end_not_ours(int sig) {
  signal(sig, SIG_IGN);
  long long t = ok_value(mdk_stdio_open(1));
  CHECK(handler_of(sig) == SIG_IGN && !raise(sig) && !reads_end(t));
  CHECK(is_ok(mdk_stdio_release(t)) && handler_of(sig) == SIG_IGN);
  signal(sig, catch_own);
  t = ok_value(mdk_stdio_open(1));
  CHECK(handler_of(sig) == catch_own && !raise(sig) && is_ok(mdk_stdio_try_read(t, boxed(16))));
  CHECK(is_ok(mdk_stdio_release(t)) && handler_of(sig) == catch_own);
  exit(0);
}

static void expect_ending(void (*body)(int), int sig, int killed, const char *output) {
  int in[2], out[2];
  CHECK(!pipe(in) && !pipe(out));
  send_all(in[1], "more than one read of input");
  fflush(stdout);
  pid_t pid = fork();
  CHECK(pid >= 0);
  if (pid == 0) {
    sigset_t none;
    sigemptyset(&none);
    CHECK(!sigprocmask(SIG_SETMASK, &none, NULL));
    signal(SIGHUP, SIG_DFL); signal(SIGINT, SIG_DFL); signal(SIGTERM, SIG_DFL);
    CHECK(dup2(in[0], 0) == 0 && dup2(out[1], 1) == 1);
    body(sig);
  }
  int status = 0;
  CHECK(waitpid(pid, &status, 0) == pid);
  if (killed) CHECK(WIFSIGNALED(status) && WTERMSIG(status) == sig);
  else CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
  char text[64];
  drain(out[0], text, sizeof text);
  expect_text(text, output);
  close(in[0]); close(in[1]); close(out[0]); close(out[1]);
}
static void scenario_ending(void) {
  const int each[] = {SIGHUP, SIGINT, SIGTERM};
  for (int i = 0; i < 3; ++i) {
    expect_ending(end_requested, each[i], 1, "bye AFTER");
    expect_ending(end_unreleased, each[i], 1, "");
    expect_ending(end_repeated, each[i], 1, "");
    expect_ending(end_after_release, each[i], 1, "");
    expect_ending(end_not_ours, each[i], 0, "");
  }
  expect_ending(end_insisted, SIGTERM, 1, "");
}

static void scenario_validation(void) {
  int in[2], out[2];
  CHECK(!pipe(in) && !pipe(out));
  CHECK(dup2(in[0], 0) == 0 && dup2(out[1], 1) == 1);
  /* no channel yet */
  CHECK(err_kind(mdk_stdio_try_read(boxed(1), boxed(4))) == MDK_STDIO_CLOSED);
  CHECK(err_kind(mdk_stdio_release(boxed(1))) == MDK_STDIO_CLOSED);
  long long t = ok_value(mdk_stdio_open(1));
  CHECK(err_kind(mdk_stdio_open(1)) == MDK_STDIO_BUSY);
  /* a refused open leaves the live channel usable */
  CHECK(is_none(mdk_stdio_try_read(t, boxed(4))));
  CHECK(err_kind(mdk_stdio_try_read(t + 2, boxed(4))) == MDK_STDIO_CLOSED);
  CHECK(err_kind(mdk_stdio_fd(t + 2, boxed(0))) == MDK_STDIO_CLOSED);
  CHECK(err_kind(mdk_stdio_release(t + 2)) == MDK_STDIO_CLOSED);
  CHECK(err_kind(mdk_stdio_try_read(t, boxed(0))) == MDK_STDIO_INVALID);
  CHECK(err_kind(mdk_stdio_try_read(t, boxed(-1))) == MDK_STDIO_INVALID);
  CHECK(err_kind(mdk_stdio_try_read(t, boxed(4097))) == MDK_STDIO_INVALID);
  CHECK(is_none(mdk_stdio_try_read(t, boxed(4096))));
  CHECK(err_kind(mdk_stdio_fd(t, boxed(2))) == MDK_STDIO_INVALID);
  CHECK(err_kind(mdk_stdio_fd(t, boxed(-1))) == MDK_STDIO_INVALID);
  char big[5000];
  memset(big, 'z', sizeof big);
  long long b = block(big, sizeof big);
  CHECK(err_kind(mdk_stdio_try_write(t, b, boxed(0), boxed(4097))) == MDK_STDIO_INVALID);
  CHECK(err_kind(mdk_stdio_try_write(t, b, boxed(-1), boxed(1))) == MDK_STDIO_INVALID);
  CHECK(err_kind(mdk_stdio_try_write(t, b, boxed(0), boxed(-1))) == MDK_STDIO_INVALID);
  CHECK(err_kind(mdk_stdio_try_write(t, b, boxed(5001), boxed(0))) == MDK_STDIO_INVALID);
  CHECK(err_kind(mdk_stdio_try_write(t, b, boxed(4999), boxed(2))) == MDK_STDIO_INVALID);
  CHECK(err_kind(mdk_stdio_try_write(t, boxed(7), boxed(0), boxed(1))) == MDK_STDIO_INVALID);
  CHECK(err_kind(mdk_stdio_try_write(t + 2, b, boxed(0), boxed(1))) == MDK_STDIO_CLOSED);
  char text[64];
  drain(out[0], text, sizeof text);
  expect_text(text, "");
  CHECK((some_value(mdk_stdio_try_write(t, b, boxed(4090), boxed(5))) >> 1) == 5);
  drain(out[0], text, sizeof text);
  expect_text(text, "zzzzz");
  CHECK(is_ok(mdk_stdio_release(t)));
  /* released: every use is stale, a repeat release has no effect */
  CHECK(err_kind(mdk_stdio_try_read(t, boxed(4))) == MDK_STDIO_CLOSED);
  CHECK(err_kind(mdk_stdio_try_write(t, b, boxed(0), boxed(1))) == MDK_STDIO_CLOSED);
  CHECK(err_kind(mdk_stdio_fd(t, boxed(0))) == MDK_STDIO_CLOSED);
  CHECK(err_kind(mdk_stdio_release(t)) == MDK_STDIO_CLOSED);
  /* the old token stays dead after a reopen */
  long long u = ok_value(mdk_stdio_open(1));
  CHECK(u != t);
  CHECK(err_kind(mdk_stdio_release(t)) == MDK_STDIO_CLOSED);
  CHECK(is_none(mdk_stdio_try_read(u, boxed(4))));
  CHECK(is_ok(mdk_stdio_release(u)));
  restore_std();
  close(in[0]); close(in[1]); close(out[0]); close(out[1]);
}

static void scenario_failed_open(void) {
  int in[2], out[2];
  CHECK(!pipe(in) && !pipe(out));
  CHECK(dup2(in[0], 0) == 0 && dup2(out[1], 1) == 1);
  int flags0 = fcntl(0, F_GETFL);
  /* fd 1 closed: the pin of fd 0 must be released again */
  int before = -1;
  close(1);
  before = fd_count();
  long long r = mdk_stdio_open(1);
  CHECK(err_kind(r) == MDK_STDIO_FAILED && err_errno(r) == EBADF);
  CHECK(fd_count() == before && fcntl(0, F_GETFL) == flags0 && same_file(0, in[0]));
  CHECK(dup2(out[1], 1) == 1);
  /* fd 0 closed */
  close(0);
  before = fd_count();
  r = mdk_stdio_open(1);
  CHECK(err_kind(r) == MDK_STDIO_FAILED && err_errno(r) == EBADF);
  CHECK(fd_count() == before);
  /* the failed attempts left no lease behind */
  CHECK(dup2(in[0], 0) == 0);
  CHECK(is_ok(mdk_stdio_release(ok_value(mdk_stdio_open(1)))));
  restore_std();
  close(in[0]); close(in[1]); close(out[0]); close(out[1]);
}

/* Whichever dup2 a release cannot do, the channel stays open and usable, and
   the next release puts both descriptors back. */
static void scenario_failed_release(int denied) {
  int in[2], out[2], err[2];
  CHECK(!pipe(in) && !pipe(out) && !pipe(err));
  CHECK(dup2(in[0], 0) == 0 && dup2(out[1], 1) == 1 && dup2(err[1], 2) == 2);
  int flags0 = fcntl(0, F_GETFL), flags1 = fcntl(1, F_GETFL);
  int before = fd_count();
  long long t = ok_value(mdk_stdio_open(1));
  deny_dup2[denied] = 1;
  long long r = mdk_stdio_release(t);
  CHECK(err_kind(r) == MDK_STDIO_FAILED && err_errno(r) == EBUSY && deny_dup2[denied] == 0);
  CHECK(fd_count() == before + 2 && same_file(1, 2) && !same_file(0, in[0]));
  CHECK(err_kind(mdk_stdio_open(1)) == MDK_STDIO_BUSY);
  CHECK(is_none(mdk_stdio_try_read(t, boxed(4))));
  CHECK((some_value(mdk_stdio_try_write(t, block("held", 4), boxed(0), boxed(4))) >> 1) == 4);
  CHECK(is_ok(mdk_stdio_release(t)));
  CHECK(fd_count() == before && same_file(0, in[0]) && same_file(1, out[1]));
  CHECK(fcntl(0, F_GETFL) == flags0 && fcntl(1, F_GETFL) == flags1);
  CHECK(err_kind(mdk_stdio_release(t)) == MDK_STDIO_CLOSED);
  char text[16];
  drain(out[0], text, sizeof text);
  expect_text(text, "held");
  restore_std();
  close(in[0]); close(in[1]); close(out[0]); close(out[1]); close(err[0]); close(err[1]);
}

/* An open that fails after it moved stdin, and cannot move it back either: the
   next open does, and so does the exit hook. */
static void scenario_failed_unwind(void) {
  int in[2], out[2];
  CHECK(!pipe(in) && !pipe(out));
  int flags0 = fcntl(in[0], F_GETFL);
  fflush(stdout);
  pid_t pid = fork();
  CHECK(pid >= 0);
  if (pid == 0) {
    CHECK(dup2(in[0], 0) == 0 && dup2(out[1], 1) == 1);
    int before = fd_count();
    for (int again = 0; again < 2; ++again) {
      deny_dup2[1] = 2;
      long long r = mdk_stdio_open(1);
      CHECK(err_kind(r) == MDK_STDIO_FAILED && err_errno(r) == EBUSY && deny_dup2[1] == 0);
      CHECK(fd_count() == before + 2 && !same_file(0, in[0]) && same_file(1, out[1]));
      if (again) exit(0);
      CHECK(is_ok(mdk_stdio_release(ok_value(mdk_stdio_open(1)))));
      CHECK(fd_count() == before && same_file(0, in[0]) && same_file(1, out[1]));
    }
  }
  int status = 0;
  CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
  CHECK(fcntl(in[0], F_GETFL) == flags0);
  close(in[0]); close(in[1]); close(out[0]); close(out[1]);
}

/* The text of a String cell: tag, byte count, character count, bytes. */
static const char *text_of(long long s) { return (const char *)s + 24; }

/* A non-blocking standard input with nothing to read yet is not at its end: a
   line, a count and the rest are each put together from the pieces. */
static void scenario_nonblocking_input(void) {
  static const char *const fed[] = {"he", "llo\nwor", "ld\nfi", "ve", "re", "st", NULL};
  int in[2];
  CHECK(!pipe(in) && dup2(in[0], 0) == 0);
  close(in[0]);
  CHECK(!fcntl(0, F_SETFL, O_NONBLOCK));
  clearerr(stdin);
  feed = in[1];
  pieces = fed;
  expect_text(text_of(mdk_read_line_opt(1)), "hello");
  expect_text(text_of(mdk_read_line_opt(1)), "world");
  expect_text(text_of(mdk_read_exactly(boxed(4))), "five");
  expect_text(text_of(mdk_read_all(1)), "rest");
  CHECK(mdk_read_line_opt(1) == mdk_none());
  CHECK(pieces == NULL);
  restore_std();
}

/* The exit hook has no caller to try again, so it puts back what it can.  Runs
   before any other open, so that its own handler is the older and runs last. */
static void write_last_line(void) { CHECK(write(1, "LAST", 4) == 4); }
static void end_denied_stdin(int sig) {
  (void)sig;
  CHECK(!atexit(write_last_line));
  CHECK(is_ok(mdk_stdio_open(1)));
  deny_dup2[0] = 100;
  exit(0);
}

int mdk_program_main(int argc, char **argv) {
  (void)argc; (void)argv; alarm(30);
  setvbuf(stdout, NULL, _IOFBF, BUFSIZ);
  log_fd = fcntl(2, F_DUPFD_CLOEXEC, 100);
  save_std();
  expect_ending(end_denied_stdin, SIGTERM, 0, "LAST");
  scenario_pipes();
  scenario_sockets(0);
  scenario_sockets(1);
  scenario_merged_stderr();
  scenario_stdin_stderr_shared();
  scenario_epipe();
  scenario_validation();
  scenario_failed_open();
  scenario_failed_release(0);
  scenario_failed_release(1);
  scenario_failed_unwind();
  scenario_exit_restores();
  scenario_ending();
  scenario_sticky_eof();
  scenario_legacy_read_first();
  scenario_nonblocking_input();
  printf("stdio channel: %d checks passed\n", checks);
  return 0;
}
