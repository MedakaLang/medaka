/* What the system call filter of a run's kernel profile refuses, one line an
 * attempt.  Landlock judges none of these calls, so each line is the filter's
 * answer alone.  Built by test/exec_bound_test.mdk and started by
 * `probed.mdk`. */
#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <sys/inotify.h>
#include <sys/ipc.h>
#include <sys/msg.h>
#include <sys/ptrace.h>
#include <sys/resource.h>
#include <sys/shm.h>
#include <sys/socket.h>
#include <unistd.h>

static const char *said(long result) {
  if (result >= 0) return "done";
  return errno == EACCES   ? "EACCES"
         : errno == EPERM  ? "EPERM"
         : errno == ENOSYS ? "ENOSYS"
                           : "another error";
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
  /* The priority it has already, so nothing changes where the call is
   * allowed; and a process group of this process alone. */
  int priority = getpriority(PRIO_PROCESS, 0);
  printf("its own priority: %s\n", said(setpriority(PRIO_PROCESS, 0, priority)));
  setpgid(0, 0);
  printf("a group's priority: %s\n", said(setpriority(PRIO_PGRP, 0, priority)));
  /* A segment and a queue of this process's own, removed at once: the filter
   * answers before the kernel looks at whose they are. */
  int segment = shmget(IPC_PRIVATE, 4096, IPC_CREAT | 0600);
  printf("shared memory: %s\n", said(segment));
  if (segment >= 0) shmctl(segment, IPC_RMID, NULL);
  int queue = msgget(IPC_PRIVATE, IPC_CREAT | 0600);
  printf("a message queue: %s\n", said(queue));
  if (queue >= 0) msgctl(queue, IPC_RMID, NULL);
  int watch = inotify_init1(IN_CLOEXEC);
  printf("a watch on a directory: %s\n", said(watch));
  if (watch >= 0) close(watch);
  return 0;
}
