/* What the system call filter of a run's kernel profile refuses, one line an
 * attempt.  Landlock judges none of these calls, so each line is the filter's
 * answer alone.  Built by test/exec_bound_test.mdk and started by
 * `probed.mdk`. */
#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <sys/ptrace.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <unistd.h>

static const char *said(long result) {
  if (result >= 0) return "done";
  return errno == EACCES ? "EACCES" : errno == EPERM ? "EPERM" : "another error";
}

int main(void) {
  int datagram = socket(AF_INET, SOCK_DGRAM, 0);
  printf("datagram socket: %s\n", said(datagram));
  int local = socket(AF_UNIX, SOCK_STREAM, 0);
  printf("unix socket: %s\n", said(local));
  printf("trace: %s\n", said(ptrace(PTRACE_TRACEME, 0, 0, 0)));
  struct rlimit files;
  printf("its own limits: %s\n", said(prlimit(0, RLIMIT_NOFILE, NULL, &files)));
  printf("another process's limits: %s\n", said(prlimit(getppid(), RLIMIT_NOFILE, NULL, &files)));
  return 0;
}
