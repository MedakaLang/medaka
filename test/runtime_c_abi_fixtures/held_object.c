/* A primitive that opens a file opens its last name in the directory the
 * runtime holds, with no link followed.
 *
 * Linked with -Wl,--wrap=openat,--wrap=open,--wrap=fopen,--wrap=opendir,
 * --wrap=syscall, so every open the runtime makes comes through here.  When
 * armed, the wrapper makes a name lead out of the granted directory just
 * before the system opens it: the runtime has looked at the name by then.
 *
 * In a plain case the name is the file's own.  The open follows no link, so
 * the call is refused and nothing outside is read or written.  A stream is
 * opened the same way.
 *
 * In the `late-dir` case the name is the directory that holds the file.  It
 * leads out while the file is opened and is put back afterwards.  The runtime
 * holds the directory by then, so the call reads the file inside.
 *
 * In the `early-dir` case that directory comes to lead out just before the
 * runtime enters it.  The walk enters no name it has not looked at, so the
 * call fails as one whose name changed under it does, with EAGAIN.
 *
 * In the `replaced` case another file is renamed over the name just after it
 * is opened, as a writer that replaces a file whole does.  Both files are
 * inside the grant, and the call reads the one it opened.
 *
 * In a `moved-...` case the file is renamed out of the granted directory just
 * after the runtime opened it.  A read reads the file it opened, which was
 * inside.  A call that then judges the file by where it is, `canonicalizePath`
 * and a stream open, is refused, and the refusal names the path the program
 * wrote and not where the file went.
 *
 * A case named `filtered-...` answers the runtime's openat2 with EPERM, as a
 * system call filter that does not know the call does; the case must come
 * out as it does without the filter.
 *
 * Run as `probe <case> <dir>`, where <dir> is an absolute directory holding
 *   in/name        a file inside the grant, "inside\n"
 *   in/dir/        a directory inside the grant, holding `inner` and
 *                  `both`, "inside\n"
 *   out/kept.txt   a file outside it, "outside\n"
 *   out/           holding `outer` as well, and `both`, "outside\n"
 * The grant is `<dir>/in/` and everything below it. */
#include "medaka_abi.h"
#include "medaka_runtime.h"
#include <dirent.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <sys/stat.h>
#include <sys/syscall.h>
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
extern long long mdk_canonicalize_path(long long path, long long grant);
extern long long mdk_write_file_bytes(long long path, long long arr, long long grant);
extern long long mdk_write_file_mode(long long path, long long mode_tagged, long long content,
                                     long long grant);
extern long long mdk_append_file_except_stdout(long long path, long long content,
                                               long long grant);
extern long long mdk_fsync(long long path, long long grant);
extern void *mdk_array_alloc(long long length);

extern int __real_open(const char *path, int flags, ...);
extern int __real_openat(int dirfd, const char *path, int flags, ...);
extern DIR *__real_opendir(const char *path);
extern FILE *__real_fopen(const char *path, const char *mode);

extern long __real_syscall(long number, ...);
static int filtered;            /* openat2 is refused */

long __wrap_syscall(long number, ...) {
  va_list ap;
  va_start(ap, number);
  long a = va_arg(ap, long), b = va_arg(ap, long), c = va_arg(ap, long);
  long d = va_arg(ap, long), e = va_arg(ap, long), f = va_arg(ap, long);
  va_end(ap);
#ifdef SYS_openat2
  if (filtered && number == SYS_openat2) {
    errno = EPERM;
    return -1;
  }
#endif
  return __real_syscall(number, a, b, c, d, e, f);
}

static const char *swap_name;   /* the name to redirect, or NULL when not armed */
static const char *swap_target; /* where it leads afterwards */

static const char *swap_via;    /* a `-dir` case: the directory to redirect, for swap_name */
static int swap_early;          /* `early-dir`: redirect it as the runtime enters it */
static int swap_done;           /* a `-dir` case: the directory was redirected */
static const char *replace_name; /* `replaced`: the name to rename a new file over */
static const char *move_name;    /* `moved-`: the file to rename out once it is opened */
static const char *move_to;      /* where it goes */

/* The last name of a path: what the runtime gives openat. */
static const char *leaf(const char *path) {
  const char *slash = strrchr(path, '/');
  return slash ? slash + 1 : path;
}

static void replace_now(void) {
  char next[4096];
  const char *name = replace_name;
  replace_name = NULL;
  snprintf(next, sizeof next, "%s.next", name);
  FILE *f = __real_fopen(next, "w");
  if (!f || fputs("replaced\n", f) < 0 || fclose(f) != 0 || rename(next, name) != 0) {
    perror("replace");
    exit(92);
  }
}

static void move_now(void) {
  const char *name = move_name;
  move_name = NULL;
  if (rename(name, move_to) != 0) {
    perror("move");
    exit(93);
  }
}

static void redirect(const char *name) {
  char aside[4096];
  snprintf(aside, sizeof aside, "%s.was", name);
  if (rename(name, aside) != 0 || symlink(swap_target, name) != 0) {
    perror("swap");
    exit(90);
  }
}

static void put_back(const char *name) {
  char aside[4096];
  snprintf(aside, sizeof aside, "%s.was", name);
  if (unlink(name) != 0 || rename(aside, name) != 0) {
    perror("restore");
    exit(91);
  }
}

static void swap_now(void) {
  const char *name = swap_name;
  swap_name = NULL;
  redirect(name);
}

int __wrap_open(const char *path, int flags, ...) {
  mode_t mode = 0;
  if (flags & O_CREAT) {
    va_list ap;
    va_start(ap, flags);
    mode = (mode_t)va_arg(ap, int);
    va_end(ap);
  }
  if (swap_name && !swap_via && strcmp(path, swap_name) == 0) swap_now();
  return __real_open(path, flags, mode);
}

int __wrap_openat(int dirfd, const char *path, int flags, ...) {
  mode_t mode = 0;
  if (flags & O_CREAT) {
    va_list ap;
    va_start(ap, flags);
    mode = (mode_t)va_arg(ap, int);
    va_end(ap);
  }
  if (swap_via && !swap_done && swap_early && strcmp(path, leaf(swap_via)) == 0) {
    swap_done = 1;
    redirect(swap_via);
    return __real_openat(dirfd, path, flags, mode);
  }
  if (swap_via && !swap_done && !swap_early && strcmp(path, leaf(swap_name)) == 0) {
    swap_done = 1;
    redirect(swap_via);
    int fd = __real_openat(dirfd, path, flags, mode);
    put_back(swap_via);
    return fd;
  }
  if (swap_name && !swap_via && strcmp(path, leaf(swap_name)) == 0) swap_now();
  int fd = __real_openat(dirfd, path, flags, mode);
  if (replace_name && strcmp(path, leaf(replace_name)) == 0) replace_now();
  if (move_name && fd >= 0 && strcmp(path, leaf(move_name)) == 0) move_now();
  return fd;
}

FILE *__wrap_fopen(const char *path, const char *mode) {
  if (swap_name && !swap_via && strcmp(path, swap_name) == 0) swap_now();
  return __real_fopen(path, mode);
}

DIR *__wrap_opendir(const char *path) {
  if (swap_name && !swap_via && strcmp(path, swap_name) == 0) swap_now();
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

/* What a refusal names: the path the program wrote, and not `elsewhere`.  A
 * stream's error is `kinded`: a pair of its kind, 9 for a refusal, and its
 * text. */
static void show_refusal(const char *label, long long result, int kinded, const char *written,
                         const char *elsewhere) {
  const long long *cell = (const long long *)result;
  const long long *s = (const long long *)cell[1];
  if (cell[0] == MDK_TAG_OK || !kinded) show(label, result, 0);
  if (cell[0] == MDK_TAG_OK) return;
  if (kinded) {
    long long kind = s[1] >> 1;
    s = (const long long *)s[2];
    if (kind == 9) printf("%s: Err ENOTCAPABLE\n", label);
    else printf("%s: Err of kind %lld\n", label, kind);
  }
  char text[8192];
  snprintf(text, sizeof text, "%.*s", (int)s[1], (const char *)s + 24);
  printf("names the path as written: %s\n", strstr(text, written) ? "yes" : "no");
  printf("names where the file went: %s\n", strstr(text, elsewhere) ? "yes" : "no");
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
  static char both[4096];
  snprintf(both, sizeof both, "%s/in/dir/both", dir);
  snprintf(name, sizeof name, "%s/in/name", dir);
  snprintf(sub, sizeof sub, "%s/in/dir", dir);
  snprintf(kept, sizeof kept, "%s/out/kept.txt", dir);
  snprintf(outdir, sizeof outdir, "%s/out", dir);
  snprintf(pattern, sizeof pattern, "%s/in/*", dir);
  snprintf(fresh, sizeof fresh, "%s/in/copy.txt", dir);
  long long grant = mdk_cons(str(pattern), mdk_nil());
  if (strncmp(which, "filtered-", 9) == 0) { filtered = 1; which += 9; }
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
  static char moved[4096];
  snprintf(moved, sizeof moved, "%s/out/private-name", dir);
  if (strncmp(which, "moved-", 6) == 0) {
    swap_name = NULL;
    move_name = name;
    move_to = moved;
  }

  if (strcmp(which, "read") == 0) {
    show("readFile", mdk_read_file(str(name), grant), 1);
  } else if (strcmp(which, "bytes") == 0) {
    show("readFileBytes", mdk_read_file_bytes(str(name), grant), 0);
  } else if (strcmp(which, "hash") == 0) {
    show("hashFile", mdk_hash_file(str(name), grant), 0);
  } else if (strcmp(which, "stream") == 0) {
    const long long *opened = (const long long *)mdk_file_open_read(str(name), grant);
    printf("openReader: %s\n", opened[0] == MDK_TAG_OK ? "Ok" : "Err");
  } else if (strcmp(which, "moved-read") == 0) {
    show("readFile", mdk_read_file(str(name), grant), 1);
  } else if (strcmp(which, "moved-canonical") == 0) {
    show_refusal("canonicalizePath", mdk_canonicalize_path(str(name), grant), 0, name,
                 "private-name");
  } else if (strcmp(which, "moved-stream") == 0) {
    show_refusal("openReader", mdk_file_open_read(str(name), grant), 1, name, "private-name");
  } else if (strcmp(which, "replaced") == 0) {
    swap_name = NULL;
    replace_name = name;
    show("readFile", mdk_read_file(str(name), grant), 1);
  } else if (strcmp(which, "late-dir") == 0 || strcmp(which, "early-dir") == 0) {
    swap_name = both;
    swap_via = sub;
    swap_early = which[0] == 'e';
    swap_target = outdir;
    show("readFile", mdk_read_file(str(both), grant), 1);
  } else if (strcmp(which, "write") == 0) {
    show("writeFile", mdk_write_file(str(name), str("written\n"), grant), 0);
    cat("outside", kept);
    if (steady) cat("inside", name);
  } else if (strcmp(which, "write-bytes") == 0) {
    long long *bytes = mdk_array_alloc(2);
    bytes[1] = ('h' << 1) | 1;
    bytes[2] = ('i' << 1) | 1;
    show("writeFileBytes", mdk_write_file_bytes(str(name), (long long)bytes, grant), 0);
    cat("outside", kept);
    if (steady) cat("inside", name);
  } else if (strcmp(which, "write-mode") == 0) {
    show("writeFileMode",
         mdk_write_file_mode(str(name), (0600 << 1) | 1, str("moded\n"), grant), 0);
    cat("outside", kept);
    if (steady) cat("inside", name);
  } else if (strcmp(which, "append-except") == 0) {
    show("appendFileExceptStdout",
         mdk_append_file_except_stdout(str(name), str("appended\n"), grant), 0);
    cat("outside", kept);
  } else if (strcmp(which, "fsync") == 0) {
    show("fsync", mdk_fsync(str(name), grant), 0);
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
  if (move_name) return 94; /* the file was never moved: the case tested nothing */
  return 0;
}
