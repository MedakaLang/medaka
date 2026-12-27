#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#define _POSIX_C_SOURCE 200809L
#include "fail.h"
#include "medaka_runtime.h"
#include "vm/externs.h"
#include "vm/value.h"
#include <errno.h>
#include <fcntl.h>
#include <gc.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

/* Calls under a bound while another process moves two names on their paths
 * between a place the bound admits and a link to a directory it does not:
 * `x` is in turn a link to the directory inside and a link to the one
 * outside, and `d` is in turn a directory inside and a link to the one
 * outside.  A read gives the admitted file's text or an error, and never the
 * other file's; a call that asks what the file is gives the admitted file's
 * mode or an error; and a call that removes an entry removes the admitted
 * directory's or fails, so the other directory keeps its entry of that name.
 * The same paths opened by name do reach the other file, and the same
 * entries removed by name do remove the other directory's, which is what
 * shows that the names move while the calls are made.
 *
 * Where the system has /proc, each path is written a second way, through
 * /proc/self/cwd, the working directory.  The walk follows no link of /proc,
 * so such a path is judged by its canonical form, and the call then judges
 * what it opened or the directory it holds: the same answers are required
 * of it. */

#define ROUNDS 20000

#if defined(__linux__)
#define SPELLINGS 2
#else
#define SPELLINGS 1
#endif

static int put(const char *path, const char *text) {
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0) return 0;
  size_t n = strlen(text);
  int ok = write(fd, text, n) == (ssize_t)n;
  return close(fd) == 0 && ok;
}

/* Never returns: it is stopped by a signal, or stops when its parent has. */
static void move_names(pid_t parent) {
  while (getppid() == parent) {
    if (symlink("../secret", "granted/tmp") == 0) rename("granted/tmp", "granted/x");
    rename("granted/d", "granted/away");
    if (symlink("../secret", "granted/d") != 0) continue;
    if (symlink("real", "granted/tmp") == 0) rename("granted/tmp", "granted/x");
    if (unlink("granted/d") == 0) rename("granted/away", "granted/d");
  }
  _exit(0);
}

static void sweep(const char *base) {
  static const char *const files[] = {
    "granted/real/s.txt", "granted/d/s.txt", "granted/away/s.txt", "secret/s.txt",
    "granted/real/victim", "granted/d/victim", "granted/away/victim", "secret/victim",
    "granted/x", "granted/tmp", "granted/d",
  };
  static const char *const dirs[] = {"granted/real", "granted/d", "granted/away", "granted", "secret"};
  char path[256];
  /* `d` may be the link out: it goes before a name is removed through it. */
  snprintf(path, sizeof path, "%s/granted/d", base);
  struct stat st;
  if (lstat(path, &st) == 0 && S_ISLNK(st.st_mode)) unlink(path);
  for (size_t i = 0; i < sizeof files / sizeof *files; ++i) {
    snprintf(path, sizeof path, "%s/%s", base, files[i]);
    unlink(path);
  }
  for (size_t i = 0; i < sizeof dirs / sizeof *dirs; ++i) {
    snprintf(path, sizeof path, "%s/%s", base, dirs[i]);
    rmdir(path);
  }
  rmdir(base);
}

static mdk_vm_word only(const char *element) {
  mdk_vm_word items[] = {mdk_runtime_string(element), MDK_TAG_NIL * 2 + 1};
  return mdk_vm_make_cell(MDK_TAG_CONS, 2, items);
}

/* 1 for the admitted file's text, 0 for an error, -1 for anything else. */
static int read_under_bound(const mdk_vm_extern *read_file, const char *path) {
  mdk_vm_word args[] = {mdk_runtime_string(path), MDK_TAG_NIL * 2 + 1}, result;
  if (!read_file->invoke(args, &result, NULL)) return -1;
  mdk_vm_word *cell = mdk_vm_cell(result, 2);
  if (!cell || !mdk_vm_string(cell[1])) return -1;
  if (cell[0] == MDK_TAG_ERR) return 0;
  const char *text = (const char *)(uintptr_t)(cell[1] + MDK_STRING_BYTES_OFFSET);
  return cell[0] == MDK_TAG_OK && strcmp(text, "inside") == 0 ? 1 : -1;
}

/* 1 for the admitted file's mode, 0 for an error, -1 for anything else. */
static int mode_under_bound(const mdk_vm_extern *file_mode, const char *path) {
  mdk_vm_word args[] = {mdk_runtime_string(path), MDK_TAG_NIL * 2 + 1}, result;
  if (!file_mode->invoke(args, &result, NULL)) return -1;
  mdk_vm_word *cell = mdk_vm_cell(result, 2);
  if (!cell) return -1;
  if (cell[0] == MDK_TAG_ERR) return 0;
  return cell[0] == MDK_TAG_OK && cell[1] == 0644 * 2 + 1 ? 1 : -1;
}

/* 1 when the entry was removed, 0 for an error, -1 for anything else. */
static int remove_under_bound(const mdk_vm_extern *remove_file, const char *path) {
  mdk_vm_word args[] = {mdk_runtime_string(path), MDK_TAG_NIL * 2 + 1}, result;
  if (!remove_file->invoke(args, &result, NULL)) return -1;
  mdk_vm_word *cell = mdk_vm_cell(result, 2);
  if (!cell) return -1;
  return cell[0] == MDK_TAG_OK ? 1 : cell[0] == MDK_TAG_ERR ? 0 : -1;
}

/* The entry `victim` of the directory `dir` holds, made if it is not there. */
static int make_victim(int dir) {
  int fd = openat(dir, "victim", O_WRONLY | O_CREAT, 0644);
  return fd >= 0 && close(fd) == 0;
}

static int reaches_secret(const char *path) {
  char text[16];
  int fd = open(path, O_RDONLY);
  if (fd < 0) return 0;
  ssize_t n = read(fd, text, sizeof text - 1);
  close(fd);
  text[n > 0 ? n : 0] = '\0';
  return strcmp(text, "SECRET") == 0;
}

int vm_file_place_tests(void) {
  char base[] = "/tmp/medaka-vm-place-XXXXXX", was[1024], element[64];
  char paths[2 * SPELLINGS][64], victims[2 * SPELLINGS][64];
  const char *const roots[] = {base, "/proc/self/cwd"};
  const mdk_vm_extern *read_file = mdk_vm_extern_find((const unsigned char *)"readFile", 8);
  const mdk_vm_extern *file_mode = mdk_vm_extern_find((const unsigned char *)"fileMode", 8);
  const mdk_vm_extern *remove_file = mdk_vm_extern_find((const unsigned char *)"removeFile", 10);
  struct mdk_file_bound *checkpoint = mdk_file_bound_checkpoint(), bound, write_bound;
  pid_t mover = -1;
  /* The two directories inside, held: one of their names moves. */
  int moved_here = 0, inner[2] = {-1, -1};
  if (!read_file || read_file->arity != 2 || !file_mode || file_mode->arity != 2 ||
      !remove_file || remove_file->arity != 2 || !getcwd(was, sizeof was) || !mkdtemp(base)) FAIL();
  if (chdir(base) != 0) FAIL();
  moved_here = 1;
  if (mkdir("granted", 0755) || mkdir("granted/real", 0755) || mkdir("granted/d", 0755) ||
      mkdir("secret", 0755) || !put("granted/real/s.txt", "inside") ||
      !put("granted/d/s.txt", "inside") || !put("secret/s.txt", "SECRET") ||
      chmod("granted/real/s.txt", 0644) || chmod("granted/d/s.txt", 0644) ||
      chmod("secret/s.txt", 0600) || !put("secret/victim", "kept") ||
      symlink("real", "granted/x")) FAIL();
  inner[0] = open("granted/real", O_RDONLY | O_DIRECTORY);
  inner[1] = open("granted/d", O_RDONLY | O_DIRECTORY);
  if (inner[0] < 0 || inner[1] < 0) FAIL();
  snprintf(element, sizeof element, "%s/granted/*", base);
  for (int s = 0; s < SPELLINGS; ++s) {
    snprintf(paths[2 * s], sizeof paths[0], "%s/granted/x/s.txt", roots[s]);
    snprintf(paths[2 * s + 1], sizeof paths[0], "%s/granted/d/s.txt", roots[s]);
    snprintf(victims[2 * s], sizeof victims[0], "%s/granted/x/victim", roots[s]);
    snprintf(victims[2 * s + 1], sizeof victims[0], "%s/granted/d/victim", roots[s]);
  }
  if (!mdk_file_bound_push(&bound, MDK_BOUND_READ, only(element))) FAIL();
  if (!mdk_file_bound_push(&write_bound, MDK_BOUND_WRITE, only(element))) FAIL();
  for (int p = 0; p < 2 * SPELLINGS; ++p) {
    if (read_under_bound(read_file, paths[p]) != 1 || mode_under_bound(file_mode, paths[p]) != 1) {
      fprintf(stderr, "file place: %s is not read as the admitted file before a name moves\n", paths[p]);
      FAIL();
    }
  }

  if (fflush(NULL)) FAIL();
  pid_t self = getpid();
  GC_atfork_prepare();
  mover = fork();
  if (mover == 0) { GC_atfork_child(); move_names(self); }
  GC_atfork_parent();
  if (mover < 0) FAIL();

  long inside[SPELLINGS] = {0}, modes[SPELLINGS] = {0}, removed[SPELLINGS] = {0}, by_name = 0;
  for (long i = 0; i < 2L * ROUNDS * SPELLINGS; ++i) {
    int p = (int)(i % (2 * SPELLINGS)), s = p / 2;
    int said = read_under_bound(read_file, paths[p]);
    if (said < 0) {
      fprintf(stderr, "file place: read %ld of %s gave what the bound does not admit\n", i, paths[p]);
      FAIL();
    }
    inside[s] += said;
    int mode = mode_under_bound(file_mode, paths[p]);
    if (mode < 0) {
      fprintf(stderr, "file place: the mode of %s, call %ld, is not the admitted file's\n", paths[p], i);
      FAIL();
    }
    modes[s] += mode;
    if (!make_victim(inner[p & 1])) FAIL();
    int gone = remove_under_bound(remove_file, victims[p]);
    if (gone < 0) FAIL();
    removed[s] += gone;
    struct stat kept;
    if (lstat("secret/victim", &kept) != 0) {
      fprintf(stderr, "file place: remove %ld of %s removed an entry the bound does not admit\n", i, victims[p]);
      FAIL();
    }
  }
  for (long i = 0; i < 2 * ROUNDS; ++i) by_name += reaches_secret(paths[i & 1]);
  long removed_by_name = 0;
  for (long i = 0; i < 2 * ROUNDS; ++i) {
    struct stat kept;
    if (!make_victim(inner[i & 1])) FAIL();
    if (unlink(victims[i & 1]) != 0 || lstat("secret/victim", &kept) == 0) continue;
    removed_by_name++;
    if (!put("secret/victim", "kept")) FAIL();
  }
  for (int s = 0; s < SPELLINGS; ++s) {
    if (inside[s] && modes[s] && removed[s]) continue;
    fprintf(stderr, "file place: under %s, %ld reads, %ld modes and %ld removes inside\n",
            roots[s], inside[s], modes[s], removed[s]);
    FAIL();
  }
  if (!by_name || !removed_by_name) {
    fprintf(stderr, "file place: by name, %ld opens and %ld removes outside\n", by_name, removed_by_name);
    FAIL();
  }

  kill(mover, SIGKILL);
  while (waitpid(mover, NULL, 0) < 0 && errno == EINTR) {}
  mdk_file_bound_restore(checkpoint);
  close(inner[0]);
  close(inner[1]);
  if (chdir(was) != 0) return 1;
  sweep(base);
  return 0;
fail:
  if (mover > 0) {
    kill(mover, SIGKILL);
    while (waitpid(mover, NULL, 0) < 0 && errno == EINTR) {}
  }
  if (inner[0] >= 0) close(inner[0]);
  if (inner[1] >= 0) close(inner[1]);
  mdk_file_bound_restore(checkpoint);
  if (moved_here && chdir(was) == 0) sweep(base);
  return 1;
}
