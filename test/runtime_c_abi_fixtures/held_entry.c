/* A primitive that makes, removes, moves or inspects an entry acts in the
 * directory it judged, and one that reads or changes what a file is acts on
 * the file it judged.
 *
 * Linked with -Wl,--wrap=open, so the runtime's open of the directory (or of
 * the file) it is about to hold comes through here.  The runtime has judged
 * the name by then.
 *
 * In an `early-` case the name is made to lead out of the grant just before
 * that open: what the runtime holds is outside, and the call is refused with
 * nothing outside changed.  In a `late-` case the name is changed just after
 * it: the call goes ahead in the directory, or on the file, that was held,
 * and still changes nothing outside.  A `steady-` case leaves the name alone.
 *
 * Run as `probe <case> <dir>`, where <dir> is an empty absolute directory.
 * The probe lays out
 *   in/name            a file inside the grant
 *   in/dir/            a directory inside it, holding `both`, a link `lnk`
 *                      and an empty directory `empty`
 *   out/               a directory outside it, holding `kept`, `both`, `lnk`
 *                      and `empty` as well
 * The grant is `<dir>/in/` and everything below it.  For an entry the name
 * that changes is `in/dir`, which comes to lead to `out`; for a file it is
 * `in/name`, which comes to lead to `out/kept`. */
#include "medaka_abi.h"
#include "medaka_runtime.h"
#include <errno.h>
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
extern long long mdk_remove_file(long long path, long long grant);
extern long long mdk_remove_dir(long long path, long long grant);
extern long long mdk_make_dir(long long path, long long grant);
extern long long mdk_rename(long long oldp, long long newp, long long grant_src,
                            long long grant_dst);
extern long long mdk_rename_link(long long oldp, long long newp, long long grant_src,
                                 long long grant_dst);
extern long long mdk_create_symlink(long long target, long long path, long long grant);
extern long long mdk_create_private_entry(long long path, long long directory, long long grant);
extern long long mdk_set_file_mode(long long path, long long mode_tagged, long long grant);
extern long long mdk_is_symlink(long long path, long long grant);
extern long long mdk_read_link(long long path, long long grant);
extern long long mdk_stat_file(long long path, long long grant);
extern long long mdk_file_mode(long long path, long long grant);
extern long long mdk_set_modified_time(long long path, double seconds, long long grant);
extern long long mdk_canonicalize_path(long long path, long long grant);
extern long long mdk_file_exists(long long path, long long grant);
extern long long mdk_path_entry_exists(long long path, long long grant);

extern int __real_open(const char *path, int flags, ...);

static const char *swap_name;   /* the name to redirect, or NULL when not armed */
static const char *swap_target; /* where it leads afterwards */
static int swap_late;           /* after the open, not before it */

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
  int ours = swap_name && strcmp(path, swap_name) == 0;
  if (ours && !swap_late) swap_now();
  int fd = __real_open(path, flags, mode);
  if (ours && swap_late) swap_now();
  return fd;
}

static long long str(const char *s) { return mdk_str_lit(s, (long long)strlen(s)); }

/* `Ok`, with the text of a String payload, or the Err's token (the text
 * before its first `:`). */
static void show(const char *label, long long result, int text_payload) {
  const long long *cell = (const long long *)result;
  const long long *s = (const long long *)cell[1];
  if (cell[0] == MDK_TAG_OK) {
    if (text_payload) printf("%s: Ok %.*s\n", label, (int)s[1], (const char *)s + 24);
    else printf("%s: Ok\n", label);
    return;
  }
  const char *text = (const char *)s + 24;
  const char *colon = memchr(text, ':', (size_t)s[1]);
  printf("%s: Err %.*s\n", label, (int)(colon ? colon - text : s[1]), text);
}

static char root[4096];

/* The path of `rest` under the probe's directory; each call has its own
 * storage. */
static const char *at(const char *rest) {
  static char paths[16][4096];
  static int next;
  char *path = paths[next++ % 16];
  snprintf(path, 4096, "%s/%s", root, rest);
  return path;
}

/* What the entry `rest` is now: absent, a directory, a link and its text, or
 * a file with its mode and whether its time is the one the probe sets. */
static void entry(const char *label, const char *rest) {
  struct stat st;
  char text[256];
  if (lstat(at(rest), &st) != 0) {
    printf("%s: absent\n", label);
  } else if (S_ISDIR(st.st_mode)) {
    printf("%s: a directory\n", label);
  } else if (S_ISLNK(st.st_mode)) {
    ssize_t n = readlink(at(rest), text, sizeof text - 1);
    printf("%s: a link to %.*s\n", label, (int)(n < 0 ? 0 : n), text);
  } else {
    printf("%s: a file, mode %o%s\n", label, (unsigned)(st.st_mode & 0777),
           st.st_mtime == 1000 ? ", time set" : "");
  }
}

static void file(const char *rest) {
  int fd = __real_open(at(rest), O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0 || fchmod(fd, 0644) != 0 || close(fd) != 0) {
    perror("layout");
    exit(93);
  }
}

static void lay_out(void) {
  if (mkdir(at("in"), 0755) || mkdir(at("in/dir"), 0755) || mkdir(at("out"), 0755)
      || mkdir(at("in/dir/empty"), 0755) || mkdir(at("out/empty"), 0755)
      || symlink("inside-text", at("in/dir/lnk")) || symlink("outside-text", at("out/lnk"))) {
    perror("layout");
    exit(93);
  }
  file("in/name");
  file("in/dir/both");
  file("out/both");
  file("out/kept");
}

int mdk_program_main(int argc, char **argv) {
  if (argc != 3) return 80;
  const char *which = argv[1];
  snprintf(root, sizeof root, "%s", argv[2]);
  lay_out();
  long long grant = mdk_cons(str(at("in/*")), mdk_nil());
  /* Where the entries of `in/dir` are once its name is changed. */
  const char *inside = "in/dir";
  int entry_swap = 0, file_swap = 0;
  if (strncmp(which, "early-", 6) == 0) {
    which += 6;
    entry_swap = file_swap = 1;
  } else if (strncmp(which, "late-", 5) == 0) {
    which += 5;
    entry_swap = file_swap = swap_late = 1;
  } else if (strncmp(which, "steady-", 7) == 0) {
    which += 7;
  } else {
    return 81;
  }
  if (entry_swap) inside = "in/dir.was";
  const char *sub = strdup(at("in/dir")), *name = strdup(at("in/name"));
  const char *out = strdup(at("out")), *kept = strdup(at("out/kept"));
  static char in_dir[4096];
#define IN_DIR(leaf) (snprintf(in_dir, sizeof in_dir, "%s/%s", inside, leaf), in_dir)
#define ENTRY_CASE() do { if (entry_swap) { swap_name = sub; swap_target = out; } } while (0)
#define FILE_CASE() do { if (file_swap) { swap_name = name; swap_target = kept; } } while (0)

  if (strcmp(which, "remove") == 0) {
    ENTRY_CASE();
    show("removeFile", mdk_remove_file(str(at("in/dir/both")), grant), 0);
    entry("inside", IN_DIR("both"));
    entry("outside", "out/both");
  } else if (strcmp(which, "rmdir") == 0) {
    ENTRY_CASE();
    show("removeDir", mdk_remove_dir(str(at("in/dir/empty")), grant), 0);
    entry("inside", IN_DIR("empty"));
    entry("outside", "out/empty");
  } else if (strcmp(which, "mkdir") == 0) {
    ENTRY_CASE();
    show("makeDir", mdk_make_dir(str(at("in/dir/made")), grant), 0);
    entry("inside", IN_DIR("made"));
    entry("outside", "out/made");
  } else if (strcmp(which, "private") == 0) {
    ENTRY_CASE();
    show("createPrivateEntryRaw", mdk_create_private_entry(str(at("in/dir/made")), 1, grant), 0);
    entry("inside", IN_DIR("made"));
    entry("outside", "out/made");
  } else if (strcmp(which, "symlink") == 0) {
    ENTRY_CASE();
    show("createSymlink", mdk_create_symlink(str("made-text"), str(at("in/dir/made")), grant), 0);
    entry("inside", IN_DIR("made"));
    entry("outside", "out/made");
  } else if (strcmp(which, "rename-from") == 0) {
    ENTRY_CASE();
    show("rename", mdk_rename(str(at("in/dir/both")), str(at("in/moved")), grant, grant), 0);
    entry("moved", "in/moved");
    entry("inside", IN_DIR("both"));
    entry("outside", "out/both");
  } else if (strcmp(which, "rename-to") == 0) {
    ENTRY_CASE();
    show("rename", mdk_rename(str(at("in/name")), str(at("in/dir/both")), grant, grant), 0);
    entry("source", "in/name");
    entry("outside", "out/both");
  } else if (strcmp(which, "rename-link") == 0) {
    ENTRY_CASE();
    show("renameLink", mdk_rename_link(str(at("in/dir/lnk")), str(at("in/moved")), grant, grant),
         0);
    entry("moved", "in/moved");
    entry("outside", "out/lnk");
  } else if (strcmp(which, "chmod") == 0) {
    ENTRY_CASE();
    show("setFileMode", mdk_set_file_mode(str(at("in/dir/both")), (0600 << 1) | 1, grant), 0);
    entry("inside", IN_DIR("both"));
    entry("outside", "out/both");
  } else if (strcmp(which, "is-link") == 0) {
    ENTRY_CASE();
    const long long *is = (const long long *)mdk_is_symlink(str(at("in/dir/lnk")), grant);
    if (is[0] == MDK_TAG_OK) printf("isSymlink: Ok %s\n", is[1] == 3 ? "True" : "False");
    else show("isSymlink", (long long)is, 0);
  } else if (strcmp(which, "read-link") == 0) {
    ENTRY_CASE();
    show("readLink", mdk_read_link(str(at("in/dir/lnk")), grant), 1);
  } else if (strcmp(which, "entry-exists") == 0) {
    ENTRY_CASE();
    printf("pathEntryExists: %s\n",
           mdk_path_entry_exists(str(at("in/dir/lnk")), grant) ? "True" : "False");
  } else if (strcmp(which, "stat") == 0) {
    FILE_CASE();
    show("statFile", mdk_stat_file(str(name), grant), 0);
  } else if (strcmp(which, "mode") == 0) {
    FILE_CASE();
    show("fileMode", mdk_file_mode(str(name), grant), 0);
  } else if (strcmp(which, "times") == 0) {
    FILE_CASE();
    show("setModifiedTime", mdk_set_modified_time(str(name), 1000.0, grant), 0);
    entry("inside", file_swap ? "in/name.was" : "in/name");
    entry("outside", "out/kept");
  } else if (strcmp(which, "canonical") == 0) {
    FILE_CASE();
    const long long *found = (const long long *)mdk_canonicalize_path(str(name), grant);
    const long long *text = (const long long *)found[1];
    size_t skip = strlen(root);
    if (found[0] == MDK_TAG_OK && (size_t)text[1] >= skip)
      printf("canonicalizePath: Ok %s\n", (const char *)text + 24 + skip);
    else show("canonicalizePath", (long long)found, 0);
  } else if (strcmp(which, "exists") == 0) {
    FILE_CASE();
    printf("fileExists: %s\n", mdk_file_exists(str(name), grant) ? "True" : "False");
  } else {
    return 82;
  }
  return 0;
}
