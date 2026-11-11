#!/usr/bin/env python3
"""Build a compiler whose runtime histograms allocated cells by (header word, size, atomic).

    histarm.py <worktree> <work-dir>

A cell's header is read when the NEXT allocation of the same kind is requested, by which
time the emitted code has stamped it. The table is written at exit to $MDK_ALLOC_HIST.
The tree is a symlink farm with a private runtime/, as scripts/perf_alloc/arms.py builds.
"""
import os
import pathlib
import shutil
import subprocess
import sys

HOOK = r'''
/* ---- allocation histogram (measurement arm only) ---- */
#define MDK_HIST_SLOTS (1 << 16)
static long long mdk_hist_key[MDK_HIST_SLOTS];
static long long mdk_hist_sz[MDK_HIST_SLOTS];
static long long mdk_hist_cnt[MDK_HIST_SLOTS];
static void *mdk_hist_prev[2];
static long long mdk_hist_prev_n[2];
static int mdk_hist_armed;
static long long mdk_clo_key[MDK_HIST_SLOTS];
static long long mdk_clo_cnt[MDK_HIST_SLOTS];
static void mdk_hist_dump(void) {
  const char *p = getenv("MDK_ALLOC_HIST");
  if (!p) return;
  FILE *f = fopen(p, "w");
  if (!f) return;
  for (int i = 0; i < MDK_HIST_SLOTS; i++)
    if (mdk_hist_cnt[i])
      fprintf(f, "%lld\t%lld\t%lld\n", mdk_hist_key[i], mdk_hist_sz[i], mdk_hist_cnt[i]);
  fclose(f);
  char q[4096];
  snprintf(q, sizeof q, "%s.clo", p);
  f = fopen(q, "w");
  if (!f) return;
  extern char __executable_start;
  for (int i = 0; i < MDK_HIST_SLOTS; i++)
    if (mdk_clo_cnt[i])
      fprintf(f, "%llx\t%lld\n", (unsigned long long)(mdk_clo_key[i] - (long long)&__executable_start), mdk_clo_cnt[i]);
  fclose(f);
}
static long long mdk_clo_key[MDK_HIST_SLOTS];
static long long mdk_clo_cnt[MDK_HIST_SLOTS];
static void mdk_clo_note(long long code) {
  unsigned i = (unsigned)(((unsigned long long)code * 0x9E3779B97F4A7C15ULL) >> 40) & (MDK_HIST_SLOTS - 1);
  for (int probes = 0; probes < 64; probes++) {
    if (mdk_clo_cnt[i] == 0) mdk_clo_key[i] = code;
    if (mdk_clo_key[i] == code) { mdk_clo_cnt[i]++; return; }
    i = (i + 1) & (MDK_HIST_SLOTS - 1);
  }
}
static void mdk_hist_note(int atomic) {
  long long *c = (long long *)mdk_hist_prev[atomic];
  if (!c) return;
  long long h = c[0], n = mdk_hist_prev_n[atomic];
  if (n > 512) n = 512 + (n >> 12 << 12);
  if (atomic) {
    if (h != 1 && h != 2 && h != MDK_BYTEBLOCK_TAG && h != MDK_U64_TAG && h != MDK_I64_TAG) h = -3;
  } else if (h >= 0 && h <= 16 && n >= 24 && n != 8 * (h + 1)) {
    mdk_clo_note(c[1]);
  } else if (h > 16 && h < (1LL << 32)) {
    h = -2;
  } else if (h >= 0 && h <= 16 && n == 8 * (h + 1)) {
    h = -4; /* an array whose length word looks like an arity */
  } else if (!(h == -1 || h == -2 || (h >= 0 && h <= 16) || h == MDK_TUPLE_TAG || h == MDK_REF_TAG ||
               ((h >> 32) >= 1 && (h >> 32) < 65536 + 64 && (h & 0xFFFFFFFFLL) < 4096))) {
    h = -5; /* a raw first word: a runtime buffer, or a dictionary's hashed head */
  }
  long long key = h * 2 + atomic;
  unsigned long long x = (unsigned long long)key * 0x9E3779B97F4A7C15ULL + (unsigned long long)n * 0xC2B2AE3D27D4EB4FULL;
  unsigned i = (unsigned)(x >> 40) & (MDK_HIST_SLOTS - 1);
  for (int probes = 0; probes < 64; probes++) {
    if (mdk_hist_cnt[i] == 0) { mdk_hist_key[i] = key; mdk_hist_sz[i] = n; }
    if (mdk_hist_key[i] == key && mdk_hist_sz[i] == n) { mdk_hist_cnt[i]++; return; }
    i = (i + 1) & (MDK_HIST_SLOTS - 1);
  }
}
static void mdk_hist_set(int atomic, void *r, long long n) {
  if (!mdk_hist_armed) { mdk_hist_armed = 1; atexit(mdk_hist_dump); }
  mdk_hist_prev[atomic] = r;
  mdk_hist_prev_n[atomic] = n;
}
'''


def sub(s, old, new):
    assert s.count(old) == 1, (old, s.count(old))
    return s.replace(old, new)


def patch(src):
    src = sub(src, "__attribute__((noinline)) void *mdk_alloc(long long n) {",
              HOOK + "static inline void *mdk_alloc_orig(long long n) {")
    src = sub(src, "#else\nvoid *mdk_alloc(long long n) {",
              "__attribute__((noinline)) void *mdk_alloc(long long n) {\n"
              "  mdk_hist_note(0);\n  void *r = mdk_alloc_orig(n);\n"
              "  mdk_hist_set(0, r, n);\n  return r;\n}\n"
              "#else\nvoid *mdk_alloc(long long n) {")
    src = sub(src, "__attribute__((noinline)) void *mdk_alloc_atomic(long long n) {",
              "static inline void *mdk_alloc_atomic_orig(long long n) {")
    src = sub(src, "#else\nvoid *mdk_alloc_atomic(long long n) {",
              "__attribute__((noinline)) void *mdk_alloc_atomic(long long n) {\n"
              "  mdk_hist_note(1);\n  void *r = mdk_alloc_atomic_orig(n);\n"
              "  mdk_hist_set(1, r, n);\n  return r;\n}\n"
              "#else\nvoid *mdk_alloc_atomic(long long n) {")
    return src


def main():
    if sys.argv[1] == '--emit':
        sys.stdout.write(patch(open(sys.argv[2]).read()))
        return
    wt, out = pathlib.Path(sys.argv[1]).resolve(), pathlib.Path(sys.argv[2]).resolve()
    root = out / "root"
    if root.exists():
        shutil.rmtree(root)
    root.mkdir(parents=True)
    for e in wt.iterdir():
        if e.name not in ("runtime", ".git"):
            (root / e.name).symlink_to(e)
    shutil.copytree(wt / "runtime", root / "runtime")
    rt = root / "runtime" / "medaka_rt.c"
    rt.write_text(patch((wt / "runtime" / "medaka_rt.c").read_text()))
    env = dict(os.environ, MEDAKA_ROOT=str(root), MEDAKA_CACHE_DIR=str(out / "cache"),
               MEDAKA_CODEGEN_JOBS="4", GC_MARKERS="1")
    for src in sys.argv[3:] or ["compiler/driver/medaka_cli.mdk"]:
        dst = out / pathlib.Path(src).stem
        r = subprocess.run(["nice", "-n", "10", str(wt / "medaka"), "build", "--keep-ir",
                            str((wt / src) if not os.path.isabs(src) else src), "-o", str(dst)],
                           env=env, capture_output=True, text=True)
        print(dst.name, "exit", r.returncode, (r.stdout + r.stderr)[-600:], flush=True)


main()
