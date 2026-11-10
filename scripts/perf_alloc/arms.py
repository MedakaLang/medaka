#!/usr/bin/env python3
"""Build one compiler, one emitter and the fixed workload programs per runtime arm.

    python3 arms.py --root /abs/medaka --work /abs/empty/scratch [--list] [arm ...]

An arm is a function `patch_<name>(src) -> src` below, applied to the LIVE
`<root>/runtime/medaka_rt.c`. `patch_base` is the identity. Each arm gets its own
tree under `<work>/<arm>/root`: a symlink farm over `--root` with a private copy of
`runtime/`, so the arms differ only in the runtime object. Nothing in `--root` is
written. Outputs per arm, read by measure.py:

    <work>/<arm>/medaka           the compiler (medaka_cli.mdk)
    <work>/<arm>/medaka_emitter   the emitter (llvm_emit_modules_main.mdk)
    <work>/<arm>/progs/<name>     each workloads/*.mdk, built once

To add an arm, write `patch_<name>` and nothing else; `--list` shows the registry.
`preflip` is the runtime of the pre-flip commit and `ptrfree_prechange` the runtime before the
pointer-free free lists landed (#5060); both are references, not patches. The `proto_*` arms and
`mut_ptrfree_head_only` are measurement history: each applies to the `ptrfree_prechange` text, because
the live runtime already holds the final pointer-free allocator. Mutant arms (`mut_*`)
are deliberately unsound: they exist to prove a gate can go red.
"""
import argparse
import os
import pathlib
import shutil
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
COMPILER_ENTRY = "compiler/driver/medaka_cli.mdk"
EMITTER_ENTRY = "compiler/entries/llvm_emit_modules_main.mdk"


def sub(s, old, new):
    assert s.count(old) == 1, (old, s.count(old))
    return s.replace(old, new)


def patch_base(src):
    return src


PREFLIP_SHA = "623d54e58"


def patch_preflip(src):
    """The runtime before the padding byte was removed, from git history, whatever
    the live tree holds. Reference arm for measuring the flip."""
    r = subprocess.run(["git", "-C", str(HERE), "show", PREFLIP_SHA + ":runtime/medaka_rt.c"],
                       capture_output=True, text=True, check=True)
    return r.stdout


PRECHANGE_SHA = "7fb8a80e4"


def patch_ptrfree_prechange(src):
    """The runtime before the pointer-free free lists (#5060), from git history,
    whatever the live tree holds. Reference arm for measuring them."""
    r = subprocess.run(["git", "-C", str(HERE), "show", PRECHANGE_SHA + ":runtime/medaka_rt.c"],
                       capture_output=True, text=True, check=True)
    return r.stdout


def on_prechange(patch):
    """Make an arm's patch apply to the ptrfree_prechange text instead of the live one."""
    def wrapped(src):
        return patch(patch_ptrfree_prechange(src))
    wrapped.__doc__ = patch.__doc__
    return wrapped


def patch_mut_interior_pap(src):
    """Seeded unsound runtime: a partial application stores an INTERIOR pointer
    (closure + 8) to its closure in the heap, and __mdk_apply subtracts 8 again. With
    interior pointers off the collector does not honour a heap-stored interior
    pointer, so the closure is freed while the PAP still needs it. The unflipped
    runtime recognises such pointers, so the gate stays green there."""
    src = sub(src, "  cell[MDK_PAP_CLOSURE_SLOT] = cw;         /* the original closure */",
              "  cell[MDK_PAP_CLOSURE_SLOT] = cw + 8;")
    return sub(src, "    mdk_i64 orig = cell[MDK_PAP_CLOSURE_SLOT];",
               "    mdk_i64 orig = cell[MDK_PAP_CLOSURE_SLOT] - 8;")


def patch_mut_interior_pap_preflip(src):
    """The same seeded PAP mutant on the pre-flip runtime, where interior pointers
    are recognised: the gate must stay green here."""
    return patch_mut_interior_pap(patch_preflip(src))


MUT_ATOMIC = """static __thread void **mdk_atomic_freelists;

void *mdk_alloc_atomic(long long n) {
  mdk_gc_stress_tick();
  size_t size = (size_t)n;
  if (size < MDK_ALLOC_INLINE_LIMIT) {
    void **fl = mdk_atomic_freelists;
    if (fl == NULL) {
      fl = GC_malloc_uncollectable(GC_TINY_FREELISTS * sizeof(void *));
      mdk_atomic_freelists = fl;
    }
    size_t granules = (size + GC_GRANULE_BYTES - 1) / GC_GRANULE_BYTES + (size == 0);
    void *r;
    GC_FAST_MALLOC_GRANS(r, granules, fl, 0, GC_I_PTRFREE, GC_malloc_atomic(size), (void)0);
    return r;
  }
  return GC_malloc_atomic(size);
}"""


def _mut_ptrfree_head_only(src):
    """Seeded unsound runtime: pointer-free cells come from an inline free list kept
    by its head only. The link word of a pointer-free cell is never traced, so every
    cell after the head is unreachable and a collection frees it while it is still
    on the list; it is then handed out again while another object owns it.
    Applies to the ptrfree_prechange text (the live runtime's mdk_alloc_atomic is
    the final allocator, which this patch's anchor no longer matches); the final
    code's own retention mutant is mut_ptrfree_roots_unpushed."""
    return sub(src, """void *mdk_alloc_atomic(long long n) {
  mdk_gc_stress_tick();
  return GC_malloc_atomic((size_t)n);
}""", MUT_ATOMIC)


PTRFREE_KIND_ATOMIC = """#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2

static __thread void **mdk_atomic_freelists;

static __attribute__((noinline)) void *mdk_alloc_atomic_refill(long long n) {
  size_t size = (size_t)n;
  mdk_gc_stress_tick();
  if (size >= MDK_ALLOC_INLINE_LIMIT || !mdk_inline_alloc_ok || mdk_atomic_kind < 0)
    return GC_malloc_atomic(size);
  size_t granules = (size + GC_GRANULE_BYTES - 1) / GC_GRANULE_BYTES;
  if (granules == 0) granules = 1;
  void **fl = mdk_atomic_freelists;
  void *r;
  if (fl == NULL) {
    fl = GC_malloc_uncollectable(GC_TINY_FREELISTS * sizeof(void *));
    if (fl == NULL) return GC_malloc_atomic(size);
    mdk_atomic_freelists = fl;
  }
  GC_FAST_MALLOC_GRANS(r, granules, fl, 0, mdk_atomic_kind, GC_malloc_atomic(size),
                       *(void **)r = 0);
  return r;
}

__attribute__((noinline)) void *mdk_alloc_atomic(long long n) {
  size_t size = (size_t)n;
  void **fl = mdk_atomic_freelists;
  if (__builtin_expect(fl != NULL && size < MDK_ALLOC_INLINE_LIMIT, 1)) {
    void **slot = fl + (size + GC_GRANULE_BYTES - 1) / GC_GRANULE_BYTES;
    void *r = *slot;
    if (__builtin_expect((GC_word)r > GC_TINY_FREELISTS + 1, 1)) {
      void *next = *(void **)r;
      *slot = next;
      *(void **)r = 0;
      GC_PREFETCH_FOR_WRITE(next);
      GC_reachable_here(next);
      return r;
    }
  }
  return mdk_alloc_atomic_refill(n);
}

#else
void *mdk_alloc_atomic(long long n) {
  mdk_gc_stress_tick();
  return GC_malloc_atomic((size_t)n);
}
#endif"""

PTRFREE_KIND_INIT = """  mdk_inline_alloc_ok = GC_get_all_interior_pointers() == 0;
#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2
  mdk_atomic_kind = (int)GC_new_kind(GC_new_free_list(), (GC_word)sizeof(void *) | GC_DS_LENGTH, 0, 0);
#endif
"""


def _proto_ptrfree_kind(src):
    """Candidate (b) of #5060: pointer-free cells below MDK_ALLOC_INLINE_LIMIT come
    from per-thread inline free lists of a private kind (GC_new_kind) whose mark
    descriptor is a GC_DS_LENGTH of one word: the collector traces word 0 (the
    free-list link while the cell is on a list, a header word or 0 once it is
    handed out) and never the payload. The list heads sit in an uncollectable
    block, as mdk_alloc's do, so every cell on a list is reachable. The hit path
    is mdk_alloc's, word 0 cleared; MDK_GC_STRESS counts refills only."""
    src = sub(src, "#include <gc/gc_inline.h>\n", "#include <gc/gc_inline.h>\n#include <gc/gc_mark.h>\n")
    src = sub(src, "static int mdk_inline_alloc_ok = 0;\n",
              "static int mdk_inline_alloc_ok = 0;\nstatic int mdk_atomic_kind = -1;\n")
    src = sub(src, "  mdk_inline_alloc_ok = GC_get_all_interior_pointers() == 0;\n", PTRFREE_KIND_INIT)
    return sub(src, """void *mdk_alloc_atomic(long long n) {
  mdk_gc_stress_tick();
  return GC_malloc_atomic((size_t)n);
}""", PTRFREE_KIND_ATOMIC)


def _proto_mut_ptrfree_kind_untraced(src):
    """Seeded unsound runtime: ptrfree_kind with its private kind replaced by
    GC_I_PTRFREE, so the list link is not traced. Same hit path and the same
    refill-only MDK_GC_STRESS cadence as ptrfree_kind: the gate going red here is
    what shows the knob still exercises that arm's retention."""
    return sub(_proto_ptrfree_kind(src), PTRFREE_KIND_INIT.splitlines()[2] + "\n",
               "  mdk_atomic_kind = GC_I_PTRFREE;\n")


PTRFREE_ROOTS_ATOMIC = """#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2

static __thread void **mdk_atomic_freelists;
static void **mdk_atomic_blocks;
static GC_push_other_roots_proc mdk_prev_push_other_roots;

static void GC_CALLBACK mdk_push_atomic_lists(void) {
  if (mdk_prev_push_other_roots) mdk_prev_push_other_roots();
  for (void **b = __atomic_load_n(&mdk_atomic_blocks, __ATOMIC_ACQUIRE); b != NULL;
       b = (void **)b[GC_TINY_FREELISTS])
    for (int g = 0; g < GC_TINY_FREELISTS; g++)
      for (void *p = b[g]; (GC_word)p > GC_TINY_FREELISTS + 1; p = *(void **)p)
        GC_push_all_eager(p, (char *)p + sizeof(void *));
}

static __attribute__((noinline)) void *mdk_alloc_atomic_refill(long long n) {
  size_t size = (size_t)n;
  mdk_gc_stress_tick();
  if (size >= MDK_ALLOC_INLINE_LIMIT || !mdk_inline_alloc_ok) return GC_malloc_atomic(size);
  size_t granules = (size + GC_GRANULE_BYTES - 1) / GC_GRANULE_BYTES;
  if (granules == 0) granules = 1;
  void **fl = mdk_atomic_freelists;
  void *r;
  if (fl == NULL) {
    fl = GC_malloc_uncollectable((GC_TINY_FREELISTS + 1) * sizeof(void *));
    if (fl == NULL) return GC_malloc_atomic(size);
    void **old = __atomic_load_n(&mdk_atomic_blocks, __ATOMIC_RELAXED);
    do fl[GC_TINY_FREELISTS] = old;
    while (!__atomic_compare_exchange_n(&mdk_atomic_blocks, &old, fl, 1, __ATOMIC_RELEASE,
                                        __ATOMIC_RELAXED));
    mdk_atomic_freelists = fl;
  }
  GC_FAST_MALLOC_GRANS(r, granules, fl, 0, GC_I_PTRFREE, GC_malloc_atomic(size), (void)0);
  return r;
}

__attribute__((noinline)) void *mdk_alloc_atomic(long long n) {
  size_t size = (size_t)n;
  void **fl = mdk_atomic_freelists;
  if (__builtin_expect(fl != NULL && size < MDK_ALLOC_INLINE_LIMIT, 1)) {
    void **slot = fl + (size + GC_GRANULE_BYTES - 1) / GC_GRANULE_BYTES;
    void *r = *slot;
    if (__builtin_expect((GC_word)r > GC_TINY_FREELISTS + 1, 1)) {
      void *next = *(void **)r;
      *slot = next;
      GC_PREFETCH_FOR_WRITE(next);
      return r;
    }
  }
  return mdk_alloc_atomic_refill(n);
}

#else
void *mdk_alloc_atomic(long long n) {
  mdk_gc_stress_tick();
  return GC_malloc_atomic((size_t)n);
}
#endif"""

PTRFREE_ROOTS_INIT = """  mdk_inline_alloc_ok = GC_get_all_interior_pointers() == 0;
#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2
  mdk_prev_push_other_roots = GC_get_push_other_roots();
  GC_set_push_other_roots(mdk_push_atomic_lists);
#endif
"""


def _proto_ptrfree_roots(src):
    """Candidate (c) of #5060: pointer-free cells below MDK_ALLOC_INLINE_LIMIT come
    from per-thread inline free lists of the ordinary PTRFREE kind. Each thread's
    list heads sit in an uncollectable block (so every head is marked), and the
    blocks are chained on a global list that a GC_set_push_other_roots callback
    walks while the world is stopped, scanning each listed cell's link word with
    GC_push_all_eager, so every later cell is marked too. The callback chains to
    the previous one, which pushes the thread stacks. The hit path is mdk_alloc's
    without the word-0 clear: the popped cell keeps its link until the caller
    overwrites it, so a thread stopped between the pop's two steps still leaves
    every list cell reachable from its slot. MDK_GC_STRESS counts refills only."""
    src = sub(src, "#include <gc/gc_inline.h>\n", "#include <gc/gc_inline.h>\n#include <gc/gc_mark.h>\n")
    src = sub(src, """void *mdk_alloc_atomic(long long n) {
  mdk_gc_stress_tick();
  return GC_malloc_atomic((size_t)n);
}""", PTRFREE_ROOTS_ATOMIC)
    src = sub(src, "static void mdk_gc_warn(char *msg, GC_word arg);\n",
              "static void mdk_gc_warn(char *msg, GC_word arg);\n"
              "#if GC_VERSION_MAJOR == 8 && GC_VERSION_MINOR == 2\n"
              "static GC_push_other_roots_proc mdk_prev_push_other_roots;\n"
              "static void GC_CALLBACK mdk_push_atomic_lists(void);\n#endif\n")
    src = sub(src, "static GC_push_other_roots_proc mdk_prev_push_other_roots;\n\nstatic void GC_CALLBACK",
              "\nstatic void GC_CALLBACK")
    return sub(src, "  mdk_inline_alloc_ok = GC_get_all_interior_pointers() == 0;\n", PTRFREE_ROOTS_INIT)


def _proto_mut_ptrfree_roots_unpushed(src):
    """Seeded unsound runtime: ptrfree_roots without its push-other-roots callback,
    so only each list's head is marked (from the uncollectable block). Same hit path
    and refill-only MDK_GC_STRESS cadence: the gate going red here is what shows
    the knob still exercises that arm's retention."""
    return sub(_proto_ptrfree_roots(src), "  GC_set_push_other_roots(mdk_push_atomic_lists);\n", "")


patch_mut_ptrfree_head_only = on_prechange(_mut_ptrfree_head_only)
patch_proto_ptrfree_kind = on_prechange(_proto_ptrfree_kind)
patch_proto_mut_ptrfree_kind_untraced = on_prechange(_proto_mut_ptrfree_kind_untraced)
patch_proto_ptrfree_roots = on_prechange(_proto_ptrfree_roots)
patch_proto_mut_ptrfree_roots_unpushed = on_prechange(_proto_mut_ptrfree_roots_unpushed)


def patch_mut_ptrfree_roots_unpushed(src):
    """Seeded unsound runtime: the live runtime without its push-other-roots
    callback, so only each pointer-free list's head is marked (from the
    uncollectable block) and every later listed cell is freed while still on the
    list. Same hit path and refill-only MDK_GC_STRESS cadence as the live runtime:
    the gate going red here shows the knob still exercises the retention."""
    return sub(src, "  GC_set_push_other_roots(mdk_push_atomic_lists);\n", "")


def registry():
    return {k[len("patch_"):]: v for k, v in globals().items() if k.startswith("patch_")}


def build(wt, out, arm, patch, jobs, progs_only=False):
    root = out / arm / "root"
    if root.exists():
        shutil.rmtree(root)
    root.mkdir(parents=True)
    for e in wt.iterdir():
        if e.name not in ("runtime", ".git"):
            (root / e.name).symlink_to(e)
    shutil.copytree(wt / "runtime", root / "runtime")
    (root / "runtime" / "medaka_rt.c").write_text(patch((wt / "runtime" / "medaka_rt.c").read_text()))
    env = dict(os.environ, MEDAKA_ROOT=str(root), MEDAKA_CACHE_DIR=str(out / arm / "cache"),
               MEDAKA_CODEGEN_JOBS=str(jobs), GC_MARKERS="1")
    progs = out / arm / "progs"
    progs.mkdir(exist_ok=True)
    jobs_ = [] if progs_only else [(wt / COMPILER_ENTRY, out / arm / "medaka"),
                                   (wt / EMITTER_ENTRY, out / arm / "medaka_emitter")]
    src_dir = out / arm / "src"
    src_dir.mkdir(exist_ok=True)
    for p in sorted((HERE / "workloads").glob("*.mdk.txt")):
        name = p.name[: -len(".mdk.txt")]
        shutil.copy(p, src_dir / (name + ".mdk"))
        jobs_.append((src_dir / (name + ".mdk"), progs / name))
    for src, dst in jobs_:
        r = subprocess.run([str(wt / "medaka"), "build", str(src), "-o", str(dst)], env=env,
                           capture_output=True, text=True)
        print(arm, dst.name, "exit", r.returncode, (r.stdout + r.stderr)[-300:], flush=True)
        if r.returncode != 0:
            sys.exit(1)


def main():
    reg = registry()
    ap = argparse.ArgumentParser()
    ap.add_argument("--root")
    ap.add_argument("--work")
    ap.add_argument("--jobs", default="4", help="MEDAKA_CODEGEN_JOBS for the builds")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--progs-only", action="store_true",
                    help="build the root and the workload programs, not the compiler or emitter")
    ap.add_argument("arms", nargs="*", default=["preflip", "base"])
    a = ap.parse_args()
    if a.list:
        print("\n".join(sorted(reg)))
        return
    if not a.root or not a.work:
        ap.error("--root and --work are required")
    for arm in a.arms:
        if arm not in reg:
            ap.error("unknown arm %r (have: %s)" % (arm, ", ".join(sorted(reg))))
    wt, out = pathlib.Path(a.root).resolve(), pathlib.Path(a.work).resolve()
    for arm in a.arms:
        build(wt, out, arm, reg[arm], a.jobs, a.progs_only)


main()
