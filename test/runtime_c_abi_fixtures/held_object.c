/* A primitive that opens a file judges the file it opened.
 *
 * Linked with -Wl,--wrap=open,--wrap=fopen,--wrap=opendir, so every file the
 * runtime opens by name comes through here.  When armed, the wrapper makes
 * the name lead out of the granted directory just before the system opens it:
 * the runtime has judged the name by then, and what it opens is another file.
 *
 * Run as `probe <case> <dir>`, where <dir> is an absolute directory holding
 *   in/name        a file inside the grant, "inside\n"
 *   in/dir/        a directory inside the grant, holding `inner`
 *   out/kept.txt   a file outside it, "outside\n"
 *   out/           holding `outer` as well
 * The grant is `<dir>/in/` and everything below it. */
#include "medaka_abi.h"
#include "medaka_runtime.h"
#include <dirent.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;

extern long long mdk_str_lit(const char *bytes, long long byte_len);
extern long long mdk_cons(long long head, long long tail);
extern long long mdk_read_file(long long path, long long grant);
extern long long mdk_read_file_bytes(long long path, long long grant);
extern long long mdk_hash_file(long long path, long long grant);
extern long long mdk_write_file(long long path, long long content, long long grant);
extern long long mdk_append_file(long long path, long long content, long long grant);
extern long long mdk_list_dir(long long path, long long grant);
extern long long mdk_copy_file(long long src, long long dst, long long src_grant,
                               long long dst_grant);
extern long long mdk_file_open_read(long long path, long long grant);

extern int __real_open(const char *path, int flags, ...);
extern FILE *__real_fopen(const char *path, const char *mode);
extern DIR *__real_opendir(const char *path);

static const char *swap_name;   /* the name to redirect, or NULL when not armed */
static const char *swap_target; /* where it leads afterwards */

static void swap_now(void) {
  char aside[4096];
  const char *name = swap_name;
  swap_name = NULL;
  snprintf(aside, sizeof aside, "%s.was", name);
  if (rename(name, aside) != 0 || symlink(swap_target, name) != 0) {
    perror("swap");
    exit(90);
  }
}

int __wrap_open(const char *path, int flags, ...) {
  mode_t mode = 0;
  if (flags & O_CREAT) {
    va_list ap;
    va_start(ap, flags);
    mode = (mode_t)va_arg(ap, int);
    va_end(ap);
  }
  if (swap_name && strcmp(path, swap_name) == 0) swap_now();
  return __real_open(path, flags, mode);
}

FILE *__wrap_fopen(const char *path, const char *mode) {
  if (swap_name && strcmp(path, swap_name) == 0) swap_now();
  return __real_fopen(path, mode);
}

DIR *__wrap_opendir(const char *path) {
  if (swap_name && strcmp(path, swap_name) == 0) swap_now();
  return __real_opendir(path);
}

static long long str(const char *s) { return mdk_str_lit(s, (long long)strlen(s)); }

/* `Ok` and the text of a String payload, or the Err's token (the text before
 * its first `:`). */
static void show(const char *label, long long result, int text_payload) {
  const long long *cell = (const long long *)result;
  if (cell[0] == MDK_TAG_OK) {
    if (text_payload) {
      const long long *s = (const long long *)cell[1];
      printf("%s: Ok %.*s", label, (int)s[1], (const char *)s + 24);
      if (s[1] == 0 || ((const char *)s + 24)[s[1] - 1] != '\n') putchar('\n');
    } else {
      printf("%s: Ok\n", label);
    }
    return;
  }
  const long long *s = (const long long *)cell[1];
  const char *text = (const char *)s + 24;
  const char *colon = memchr(text, ':', (size_t)s[1]);
  printf("%s: Err %.*s\n", label, (int)(colon ? colon - text : s[1]), text);
}

static void cat(const char *label, const char *path) {
  char buf[256];
  int fd = __real_open(path, O_RDONLY);
  ssize_t n = fd < 0 ? -1 : read(fd, buf, sizeof buf - 1);
  if (fd >= 0) close(fd);
  if (n < 0) { printf("%s: unreadable\n", label); return; }
  buf[n] = '\0';
  printf("%s: %s", label, buf);
  if (n == 0 || buf[n - 1] != '\n') putchar('\n');
}

int mdk_program_main(int argc, char **argv) {
  if (argc != 3) return 80;
  const char *which = argv[1], *dir = argv[2];
  static char name[4096], sub[4096], kept[4096], outdir[4096], pattern[4096], fresh[4096];
  snprintf(name, sizeof name, "%s/in/name", dir);
  snprintf(sub, sizeof sub, "%s/in/dir", dir);
  snprintf(kept, sizeof kept, "%s/out/kept.txt", dir);
  snprintf(outdir, sizeof outdir, "%s/out", dir);
  snprintf(pattern, sizeof pattern, "%s/in/*", dir);
  snprintf(fresh, sizeof fresh, "%s/in/copy.txt", dir);
  long long grant = mdk_cons(str(pattern), mdk_nil());
  int open_run = strncmp(which, "open-", 5) == 0;  /* no grant: nothing is judged */
  if (open_run) { grant = mdk_nil(); which += 5; }
  int bound_run = strncmp(which, "bound-", 6) == 0; /* a bound in force, no grant */
  struct mdk_file_bound read_bound, write_bound;
  if (bound_run) {
    which += 6;
    mdk_file_bound_push(&read_bound, MDK_BOUND_READ, grant);
    mdk_file_bound_push(&write_bound, MDK_BOUND_WRITE, grant);
    grant = mdk_nil();
  }
  int steady = strncmp(which, "steady-", 7) == 0;   /* the name stays where it was */
  if (steady) which += 7;
  if (!steady) { swap_name = name; swap_target = kept; }

  if (strcmp(which, "read") == 0) {
    show("readFile", mdk_read_file(str(name), grant), 1);
  } else if (strcmp(which, "bytes") == 0) {
    show("readFileBytes", mdk_read_file_bytes(str(name), grant), 0);
  } else if (strcmp(which, "hash") == 0) {
    show("hashFile", mdk_hash_file(str(name), grant), 0);
  } else if (strcmp(which, "stream") == 0) {
    const long long *opened = (const long long *)mdk_file_open_read(str(name), grant);
    printf("openReader: %s\n", opened[0] == MDK_TAG_OK ? "Ok" : "Err");
  } else if (strcmp(which, "write") == 0) {
    show("writeFile", mdk_write_file(str(name), str("written\n"), grant), 0);
    cat("outside", kept);
  } else if (strcmp(which, "append") == 0) {
    show("appendFile", mdk_append_file(str(name), str("appended\n"), grant), 0);
    cat("outside", kept);
  } else if (strcmp(which, "copy-from") == 0) {
    show("copyFile", mdk_copy_file(str(name), str(fresh), grant, grant), 0);
    cat("copy", fresh);
  } else if (strcmp(which, "copy-to") == 0) {
    if (!steady) swap_name = NULL;
    static char source[4096];
    snprintf(source, sizeof source, "%s/in/source.txt", dir);
    FILE *f = __real_fopen(source, "w");
    if (!f) return 81;
    fputs("copied\n", f);
    fclose(f);
    if (!steady) swap_name = name;
    show("copyFile", mdk_copy_file(str(source), str(name), grant, grant), 0);
    cat("outside", kept);
  } else if (strcmp(which, "list") == 0) {
    if (!steady) { swap_name = sub; swap_target = outdir; }
    long long listed = mdk_list_dir(str(sub), grant);
    const long long *cell = (const long long *)listed;
    if (cell[0] == MDK_TAG_OK && cell[1] != mdk_nil()) {
      const long long *first = (const long long *)((const long long *)cell[1])[1];
      printf("listDir: Ok %.*s\n", (int)first[1], (const char *)first + 24);
    } else {
      show("listDir", listed, 0);
    }
  } else {
    return 82;
  }
  return 0;
}
