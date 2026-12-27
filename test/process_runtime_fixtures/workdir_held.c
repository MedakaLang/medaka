#define _GNU_SOURCE
#include "medaka_process.h"
#include "medaka_runtime.h"
const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

/* A launch whose working directory is replaced by a link after the parent has
   opened it and before the child enters it.  The child must be in the
   directory the parent opened, wherever that now is, and not where the link
   leads. */
extern long long mdk_process_test_begin_in(int, int, const char *);
extern int mdk_process_test_pid(long long);
extern int mdk_process_test_abort(long long);
static int checks;
#define CHECK(x) do { ++checks; if (!(x)) { fprintf(stderr,"FAIL line %d: %s (errno %d)\n",__LINE__,#x,errno); _exit(1); } } while (0)

/* What `/proc/<pid>/<what>` links to. */
static void linked(int pid, const char *what, char *out, size_t cap) {
  char path[64];
  snprintf(path, sizeof path, "/proc/%d/%s", pid, what);
  ssize_t n = readlink(path, out, cap - 1);
  out[n < 0 ? 0 : n] = '\0';
}

int mdk_program_main(int argc, char **argv) {
  (void)argc; (void)argv;
  char base[] = "/tmp/medaka-workdir-held-XXXXXX";
  CHECK(mkdtemp(base) != NULL);
  char canon[PATH_MAX], real[PATH_MAX + 16], moved[PATH_MAX + 16];
  CHECK(realpath(base, canon) != NULL);
  snprintf(real, sizeof real, "%s/real", canon);
  snprintf(moved, sizeof moved, "%s/moved", canon);
  CHECK(mkdir(real, 0700) == 0);
  int gate[2], ready[2];
  CHECK(pipe2(gate, O_CLOEXEC) == 0 && pipe2(ready, O_CLOEXEC) == 0);
  long long ticket = mdk_process_test_begin_in(gate[0], ready[1], real);
  CHECK(ticket != 0);
  char byte;
  CHECK(read(ready[0], &byte, 1) == 1);
  CHECK(rename(real, moved) == 0);
  CHECK(symlink("/usr", real) == 0);
  byte = 1;
  CHECK(write(gate[1], &byte, 1) == 1);
  int pid = mdk_process_test_pid(ticket);
  CHECK(pid > 0);
  char exe[PATH_MAX] = "", cwd[PATH_MAX] = "";
  for (int i = 0; i < 5000 && !strstr(exe, "sleep"); ++i) { linked(pid, "exe", exe, sizeof exe); usleep(1000); }
  int started = strstr(exe, "sleep") != NULL;
  linked(pid, "cwd", cwd, sizeof cwd);
  /* The child and the directories are gone before any check can fail. */
  int killed = kill(pid, SIGKILL);
  int step = 0;
  for (int i = 0; i < 10000 && step == 0; ++i) { step = mdk_process_test_abort(ticket); usleep(1000); }
  close(gate[0]); close(gate[1]); close(ready[0]); close(ready[1]);
  int cleared = unlink(real) == 0 && rmdir(moved) == 0 && rmdir(canon) == 0;
  CHECK(started);
  if (strcmp(cwd, moved) != 0) fprintf(stderr, "the child is in %s, not %s\n", cwd, moved);
  CHECK(strcmp(cwd, moved) == 0);
  CHECK(killed == 0);
  CHECK(step != 0);
  CHECK(cleared);
  printf("workdir checks: %d passed\n", checks);
  return 0;
}
