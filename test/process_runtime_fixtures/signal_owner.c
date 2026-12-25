#define _GNU_SOURCE
#include "medaka_stdio.h"
#include "medaka_runtime.h"
const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

long long mdk_signal_watch(long long);
long long mdk_signal_pending(long long, long long);
void mdk_signal_unwatch(long long);

/* The runtime's one owner of signals: who gets a signal, when its default
   effect comes back, and the three-second rule with its clock set to 0. Every
   case runs in a process of its own. */
static int checks;
#define CHECK(x) do { ++checks; if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); _exit(99); } } while (0)
static long long boxed(long long n) { return n * 2 + 1; }
static long long field(long long v, int i) { return ((long long *)v)[i]; }
static int is_ok(long long r) { return field(r, 0) == MDK_TAG_OK; }

enum { HUP = 1, INT = 2, TERM = 4, USR1 = 8, USR2 = 16, WINCH = 32 };
static const int numbers[] = {SIGHUP, SIGINT, SIGTERM, SIGUSR1, SIGUSR2, SIGWINCH};
static long long watch(int set) { long long r = mdk_signal_watch(boxed(set)); CHECK(is_ok(r)); return field(r, 1); }
static int take(long long w) { return (int)(mdk_signal_pending(w, 3) >> 1); }
static int peek(long long w) { return (int)(mdk_signal_pending(w, 1) >> 1); }
static int readable(long long w) {
  struct pollfd p = {(int)(w >> 1), POLLIN, 0};
  return poll(&p, 1, 0) == 1;
}
static void (*handler_of(int sig))(int) {
  struct sigaction now;
  CHECK(!sigaction(sig, NULL, &now));
  return now.sa_handler;
}
static int fd_count(void) { int n = 0; for (int i = 0; i < 256; ++i) if (fcntl(i, F_GETFD) >= 0) ++n; return n; }

static void each_signal_has_its_bit(void) {
  long long w = watch(63);
  for (int i = 0; i < 6; ++i) {
    CHECK(!readable(w) && take(w) == 0);
    CHECK(!raise(numbers[i]) && readable(w));
    CHECK(peek(w) == 1 << i && peek(w) == 1 << i && readable(w));
    CHECK(take(w) == 1 << i && take(w) == 0);
  }
  CHECK(!raise(SIGUSR1) && !raise(SIGUSR1) && !raise(SIGHUP) && take(w) == (USR1 | HUP) && !readable(w));
  mdk_signal_unwatch(w);
  for (int i = 0; i < 6; ++i) CHECK(handler_of(numbers[i]) == SIG_DFL);
}
static void every_watch_gets_what_it_asked_for(void) {
  long long a = watch(USR1 | USR2), b = watch(USR1);
  CHECK(a != b && !raise(SIGUSR1) && !raise(SIGUSR2));
  CHECK(take(a) == (USR1 | USR2) && take(b) == USR1);
  mdk_signal_unwatch(a);
  CHECK(!raise(SIGUSR1) && take(b) == USR1 && handler_of(SIGUSR2) == SIG_DFL);
  CHECK(take(a) == 0); /* a closed watch has nothing */
  mdk_signal_unwatch(a);
  mdk_signal_unwatch(b);
  CHECK(handler_of(SIGUSR1) == SIG_DFL);
}
static void a_closed_watch_reports_nothing_to_the_next(void) {
  long long a = watch(USR1 | TERM);
  CHECK(!raise(SIGUSR1) && !raise(SIGTERM));
  mdk_signal_unwatch(a);
  int before = fd_count();
  long long b = watch(USR1);
  CHECK(b == a && fd_count() == before && !readable(b) && take(b) == 0);
}
static void the_table_is_bounded(void) {
  long long w[16];
  for (int i = 0; i < 16; ++i) w[i] = watch(USR1);
  CHECK(!is_ok(mdk_signal_watch(boxed(USR1))));
  CHECK(!raise(SIGUSR1));
  for (int i = 0; i < 16; ++i) CHECK(take(w[i]) == USR1);
  mdk_signal_unwatch(w[7]);
  CHECK(watch(USR2) == w[7]);
}
static void an_ignored_signal_stays_ignored(void) {
  signal(SIGHUP, SIG_IGN);
  long long w = watch(HUP | USR1);
  CHECK(handler_of(SIGHUP) == SIG_IGN && !raise(SIGHUP) && take(w) == 0);
  CHECK(!raise(SIGUSR1) && take(w) == USR1);
  mdk_signal_unwatch(w);
  CHECK(handler_of(SIGHUP) == SIG_IGN);
}
static void catch_own(int sig) { (void)sig; }
static void another_handler_keeps_its_signal(void) {
  signal(SIGTERM, catch_own);
  CHECK(!is_ok(mdk_signal_watch(boxed(TERM | USR1))));
  CHECK(handler_of(SIGTERM) == catch_own && handler_of(SIGUSR1) == SIG_DFL);
}
static void taking_every_signal_keeps_the_program(void) {
  mdk_signal_test_grace(0);
  long long w = watch(HUP | INT | TERM);
  for (int i = 0; i < 100; ++i) CHECK(!raise(numbers[i % 3]) && take(w) == 1 << i % 3);
}
static void no_rule_for_the_others(void) {
  mdk_signal_test_grace(0);
  long long w = watch(63);
  CHECK(!raise(SIGUSR1) && !raise(SIGUSR1) && !raise(SIGWINCH) && !raise(SIGUSR1) && !raise(SIGTERM));
  CHECK(peek(w) == (USR1 | WINCH | TERM));
}
/* The byte that wakes a reader never goes missing, wherever the handler runs:
   the sender waits for each signal to be seen before it sends the next. */
static atomic_int seen, stop_sending;
static void *sender(void *unused) {
  (void)unused;
  for (int i = 0; i < 20000; ++i) {
    /* The handler runs on either thread. */
    if (i & 1) pthread_kill(pthread_self(), SIGUSR1); else kill(getpid(), SIGUSR1);
    while (atomic_load(&seen) <= i) {}
  }
  while (!atomic_load(&stop_sending)) kill(getpid(), SIGUSR1);
  return NULL;
}
static void no_signal_goes_unseen(void) {
  pthread_t other;
  long long w = watch(USR1);
  CHECK(!pthread_create(&other, NULL, sender, NULL));
  for (int i = 0; i < 20000;) {
    struct pollfd p = {(int)(w >> 1), POLLIN, 0};
    poll(&p, 1, -1);
    if (take(w) == USR1) atomic_store(&seen, ++i);
  }
  /* Watches come and go in the other slots while the signals keep arriving. */
  for (int i = 0; i < 20000; ++i) {
    long long a = watch(USR1 | USR2), b = watch(USR2);
    CHECK((take(a) & ~USR1) == 0 && take(b) == 0);
    mdk_signal_unwatch(a);
    mdk_signal_unwatch(b);
  }
  atomic_store(&stop_sending, 1);
  CHECK(!pthread_join(other, NULL));
  take(w);
  CHECK(!raise(SIGUSR1) && take(w) == USR1);
}

/* What waits is always readable, although signals arrive while it is taken. */
static atomic_int asked_round, sent_round;
static void *burst(void *unused) {
  (void)unused;
  for (int i = 1; i <= 50000; ++i) {
    while (atomic_load(&asked_round) < i) {}
    for (int k = 0; k < 4; ++k) pthread_kill(pthread_self(), SIGUSR1);
    atomic_store(&sent_round, i);
  }
  return NULL;
}
static void what_waits_is_readable(void) {
  pthread_t other;
  long long w = watch(USR1);
  CHECK(!pthread_create(&other, NULL, burst, NULL));
  for (int i = 1; i <= 50000; ++i) {
    atomic_store(&asked_round, i);
    while (atomic_load(&sent_round) < i) take(w);
    CHECK(!peek(w) || readable(w));
    take(w);
  }
  CHECK(!pthread_join(other, NULL));
}

/* These end the process by the signal. */
static void closed_then(int sig) { mdk_signal_unwatch(watch(63)); raise(sig); }
static void insisted(int sig) {
  mdk_signal_test_grace(0);
  watch(HUP | INT | TERM | USR1);
  CHECK(!raise(sig == SIGTERM ? SIGINT : SIGTERM) && !raise(SIGUSR1));
  raise(sig);
}
static void insisted_on_a_watch_that_waits(int sig) { /* though another takes every one */
  mdk_signal_test_grace(0);
  watch(HUP | INT | TERM);
  long long other = watch(HUP | INT | TERM);
  CHECK(!raise(sig) && take(other) != 0);
  raise(sig);
}

static long long channel(void) { long long r = mdk_stdio_open(1); CHECK(is_ok(r)); return field(r, 1); }
static void release(long long t) { CHECK(is_ok(mdk_stdio_release(t))); }
static int reads_end(long long t) {
  long long r = mdk_stdio_try_read(t, boxed(16));
  CHECK(is_ok(r));
  return field(r, 1) != mdk_none();
}
static void watch_around_channel(int sig) {
  long long w = watch(TERM), t = channel();
  CHECK(!raise(SIGTERM) && take(w) == TERM && !reads_end(t));
  release(t);
  CHECK(!raise(SIGTERM) && take(w) == TERM);
  mdk_signal_unwatch(w);
  raise(sig);
}
static void channel_around_watch(int sig) {
  long long t = channel(), w = watch(TERM);
  CHECK(!raise(SIGTERM) && take(w) == TERM && !reads_end(t));
  mdk_signal_unwatch(w);
  CHECK(handler_of(SIGTERM) != SIG_DFL);
  release(t);
  raise(sig);
}
static void watch_first_closed_first(int sig) {
  long long w = watch(TERM), t = channel();
  mdk_signal_unwatch(w);
  CHECK(handler_of(SIGTERM) != SIG_DFL);
  release(t);
  raise(sig);
}
static void channel_first_closed_first(int sig) {
  long long t = channel(), w = watch(TERM);
  release(t);
  CHECK(!raise(SIGTERM) && take(w) == TERM);
  mdk_signal_unwatch(w);
  raise(sig);
}
static void channel_after_watch_ends_by_it(int sig) {
  long long t = channel(), w = watch(63);
  mdk_signal_unwatch(w);
  CHECK(!raise(sig) && reads_end(t));
  exit(3);
}
static void asked_then_watched_at_exit(int sig) {
  long long t = channel();
  CHECK(!raise(sig) && reads_end(t));
  watch(63);
  exit(3);
}

static void run(void (*body)(void), void (*dies)(int), int sig, int line) {
  fflush(stdout);
  pid_t pid = fork();
  if (pid == 0) {
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
    for (int i = 0; i < 6; ++i) signal(numbers[i], SIG_DFL);
    int in[2], out[2];
    CHECK(!pipe(in) && !pipe(out) && dup2(in[0], 0) == 0 && dup2(out[1], 1) == 1);
    alarm(60);
    if (dies) dies(sig); else body();
    _exit(0);
  }
  int status = 0;
  CHECK(pid > 0 && waitpid(pid, &status, 0) == pid);
  int as_wanted = dies ? WIFSIGNALED(status) && WTERMSIG(status) == sig
                       : WIFEXITED(status) && WEXITSTATUS(status) == 0;
  if (!as_wanted) fprintf(stderr, "case at line %d, signal %d: status %x\n", line, sig, status);
  CHECK(as_wanted);
}
#define LIVES(body) run(body, NULL, 0, __LINE__)
#define DIES(body, sig) run(NULL, body, sig, __LINE__)

int mdk_program_main(int argc, char **argv) {
  (void)argc; (void)argv;
  LIVES(each_signal_has_its_bit);
  LIVES(every_watch_gets_what_it_asked_for);
  LIVES(a_closed_watch_reports_nothing_to_the_next);
  LIVES(the_table_is_bounded);
  LIVES(an_ignored_signal_stays_ignored);
  LIVES(another_handler_keeps_its_signal);
  LIVES(taking_every_signal_keeps_the_program);
  LIVES(no_rule_for_the_others);
  LIVES(no_signal_goes_unseen);
  LIVES(what_waits_is_readable);
  for (int i = 0; i < 5; ++i) DIES(closed_then, numbers[i]);
  for (int i = 0; i < 3; ++i) {
    DIES(insisted, numbers[i]);
    DIES(insisted_on_a_watch_that_waits, numbers[i]);
    DIES(channel_after_watch_ends_by_it, numbers[i]);
    DIES(asked_then_watched_at_exit, numbers[i]);
  }
  DIES(watch_around_channel, SIGTERM);
  DIES(channel_around_watch, SIGTERM);
  DIES(watch_first_closed_first, SIGTERM);
  DIES(channel_first_closed_first, SIGTERM);
  printf("signal_owner: %d checks passed\n", checks);
  return 0;
}
