/* Answers: what endpoints a stdio server receives, whether dup+repoint of fds 0/1 keeps stray stdout off the protocol descriptor, and whether O_NONBLOCK set on the dups is restorable. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static int ctl;
static const char *kind(mode_t m) {
  if (S_ISFIFO(m)) return "fifo";
  if (S_ISSOCK(m)) return "sock";
  if (S_ISCHR(m)) return "chr";
  if (S_ISREG(m)) return "reg";
  return "other";
}
static void census(const char *tag) {
  for (int i = 0; i < 3; ++i) {
    struct stat st;
    int fl = fcntl(i, F_GETFL);
    if (fstat(i, &st) || fl < 0) { dprintf(ctl, "%s fd%d error\n", tag, i); continue; }
    const char *acc = (fl & O_ACCMODE) == O_RDONLY ? "RDONLY" : (fl & O_ACCMODE) == O_WRONLY ? "WRONLY" : "RDWR";
    dprintf(ctl, "%s fd%d kind=%s access=%s nonblock=%d tty=%d dev=%llu ino=%llu\n", tag, i, kind(st.st_mode), acc,
            !!(fl & O_NONBLOCK), isatty(i), (unsigned long long)st.st_dev, (unsigned long long)st.st_ino);
  }
}
static void sync_point(const char *what) {
  char b;
  dprintf(ctl, "SYNC %s\n", what);
  if (read(ctl, &b, 1) != 1) _exit(3);
}
static void wr(int fd, const char *s) {
  size_t n = strlen(s);
  while (n) { ssize_t k = write(fd, s, n); if (k < 0) { if (errno == EINTR) continue; return; } s += k; n -= (size_t)k; }
}
/* Mirrors medaka_rt.c: mdk_flush_run_stdout_on_abort replays the stash with write(1), mdk_abort_write reports on fd 2. */
static void abort_report(void) {
  wr(1, "STRAY-ABORT-STASH-REPLAY\n");
  wr(2, "runtime error [E-TEST]: abort report\n");
}
static void child_stdout(void) {
  pid_t p = fork();
  if (p == 0) { execl("/bin/echo", "echo", "STRAY-CHILD-STDOUT", (char *)0); _exit(127); }
  int st; waitpid(p, &st, 0);
  system("echo STRAY-SYSTEM-STDOUT");
}

int main(int argc, char **argv) {
  const char *mode = argc > 1 ? argv[1] : "census";
  ctl = argc > 2 ? atoi(argv[2]) : 3;
  census("start");
  if (!strcmp(mode, "census")) return 0;

  int flush_first = strstr(mode, "flush") != 0;
  int unbuf = strstr(mode, "unbuf") != 0;
  int do_abort = strstr(mode, "abort") != 0;
  int nb = strstr(mode, "nb") != 0;
  if (unbuf) setvbuf(stdout, NULL, _IONBF, 0);

  /* bytes sitting in the stdio buffer at repoint time */
  printf("STRAY-PREBUFFERED\n");
  if (flush_first) fflush(stdout);

  int p0 = fcntl(0, F_DUPFD_CLOEXEC, 10), p1 = fcntl(1, F_DUPFD_CLOEXEC, 10);
  int f0 = fcntl(p0, F_GETFL), f1 = fcntl(p1, F_GETFL);
  int dn = open("/dev/null", O_RDONLY);
  dup2(dn, 0); close(dn);
  dup2(2, 1);
  census("repointed");
  dprintf(ctl, "pins p0=%d p1=%d cloexec=%d,%d\n", p0, p1, fcntl(p0, F_GETFD) & FD_CLOEXEC, fcntl(p1, F_GETFD) & FD_CLOEXEC);

  if (nb) {
    fcntl(p0, F_SETFL, f0 | O_NONBLOCK);
    fcntl(p1, F_SETFL, f1 | O_NONBLOCK);
    sync_point("acquired");
  }

  /* stray output, every path */
  printf("STRAY-PRINTF\n");
  puts("STRAY-PUTS");
  fwrite("STRAY-FWRITE\n", 1, 13, stdout);
  wr(1, "STRAY-RAW-WRITE\n");
  abort_report();
  child_stdout();

  char buf[64];
  ssize_t r = read(p0, buf, sizeof buf);
  int e1 = errno;
  dprintf(ctl, "read_via_pin n=%zd errno=%d data=%.*s", r, r < 0 ? e1 : 0, r > 0 ? (int)r : 0, buf);
  if (r > 0 && buf[r - 1] != '\n') dprintf(ctl, "\n");
  if (nb) {
    ssize_t r2 = read(p0, buf, sizeof buf);
    dprintf(ctl, "second_read n=%zd eagain=%d\n", r2, r2 < 0 && (errno == EAGAIN || errno == EWOULDBLOCK));
  }
  char z; ssize_t r0 = read(0, &z, 1);
  dprintf(ctl, "fd0_after_repoint read=%zd\n", r0);

  wr(p1, "PROTO-OUT\n");

  if (nb) {
    fflush(stdout); /* release must drain stdio before fd 1 points at the protocol pipe again */
    fcntl(p0, F_SETFL, f0);
    fcntl(p1, F_SETFL, f1);
    dup2(p0, 0); dup2(p1, 1); close(p0); close(p1);
    census("released");
    sync_point("released");
  }
  if (do_abort) { printf("STRAY-BEFORE-ABORT\n"); abort(); }
  if (!nb) printf("STRAY-AT-EXIT\n");
  return 0;
}
