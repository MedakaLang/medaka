#!/usr/bin/env python3
"""Build one compiler, one emitter and the fixed workload programs per runtime arm.

    python3 arms.py --root /abs/medaka --work /abs/empty/scratch [--list] [arm ...]

An arm is a function `patch_<name>(src) -> src` below, applied to the LIVE
`<root>/runtime/medaka_rt.c`. `patch_base` is the identity. Each arm gets its own
tree under `<work>/<arm>/root`: a symlink farm over `--root` with a private copy of
`runtime/`, so arms without a compiler patch differ only in the runtime object. Nothing
in `--root` is written. Outputs per arm, read by measure.py:

    <work>/<arm>/medaka           the compiler (medaka_cli.mdk)
    <work>/<arm>/medaka_emitter   the emitter (llvm_emit_modules_main.mdk)
    <work>/<arm>/progs/<name>     each workloads/*.mdk, built once

An arm may also name a compiler patch `cpatch_<name>(path, src) -> src`, called with each
repo-relative `compiler/**.mdk` path and its text (return `src` to leave a file alone; at
least one file must change). The arm's tree then holds REAL copies of `compiler/`,
`stdlib/` and `runtime/` (the rest stays symlinked) and the compiler is built as
`make medaka` builds it, by `test/build_native_medaka.sh` run from that tree: stage A
rebuilds the emitter from the patched sources with the live tree's emitter, stage B
builds `medaka_cli` with the result. The build cache is private to the arm. Real
copies are needed because the script's fingerprint walks `find compiler`, which does
not descend a symlinked directory. A `cpatch` arm's workload programs are built by its
own compiler.

To add an arm, write `patch_<name>` (identity for a compiler-only arm); `--list` shows the registry.
`preflip` is the runtime of the commit before the padding byte was removed and
`ptrfree_prechange` the runtime before the pointer-free free lists; both are read from
git, not patched. Mutant arms (`mut_*`) are deliberately unsound: they exist to prove a
gate can go red.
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


def from_git(sha, doc):
    """An arm whose runtime is `runtime/medaka_rt.c` at commit `sha`, whatever the live
    tree holds."""
    def patch(src):
        r = subprocess.run(["git", "-C", str(HERE), "show", sha + ":runtime/medaka_rt.c"],
                           capture_output=True, text=True, check=True)
        return r.stdout
    patch.__doc__ = doc
    return patch


PREFLIP_SHA = "623d54e58"
PRECHANGE_SHA = "7fb8a80e4"

patch_preflip = from_git(PREFLIP_SHA, "The runtime before the padding byte was removed.")
patch_ptrfree_prechange = from_git(PRECHANGE_SHA, "The runtime before the pointer-free free lists.")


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


def patch_mut_ptrfree_roots_unpushed(src):
    """Seeded unsound runtime: the live runtime without its push-other-roots
    callback, so only each pointer-free list's head is marked (from the
    uncollectable block) and every later listed cell is freed while still on the
    list. Same hit path and refill-only MDK_GC_STRESS cadence as the live runtime."""
    return sub(src, "  GC_set_push_other_roots(mdk_push_atomic_lists);\n", "")


def patch_mut_ptrfree_skip_top(src):
    """Seeded unsound runtime: the push-other-roots callback walks every list but the
    last, so the 369..384 byte class is never pushed and its cells after the first are
    freed while still on the list."""
    return sub(src, "for (int g = 0; g < GC_TINY_FREELISTS; g++)",
               "for (int g = 0; g < GC_TINY_FREELISTS - 1; g++)")


def patch_mut_fields_lists_kept(src):
    """Seeded unsound runtime: mdk_alloc_fields's lists are never emptied at the
    start of a collection. Their heads are not scanned, so the collector sweeps
    cells still on a list and they are handed out twice."""
    return sub(src, "    GC_set_start_callback(mdk_drop_fields_lists);\n", "")


def patch_mut_fields_padding_kept(src):
    """Seeded leaky runtime: mdk_alloc_fields leaves a cell's last word as the slot's
    previous occupant left it, so a stale pointer there retains dead cells. Output
    stays right; the stress gate's stale_words heap bound must be red."""
    src = sub(src, "      ((void **)r)[2 * granules - 1] = 0;\n", "")
    return sub(src, "                       ((void **)r)[2 * granules - 1] = 0);",
               "                       (void)0);")


def cpatch_cmt_emit(path, src):
    """Compiler-patch test arm: one comment line appended to the emitter's main module."""
    if path == "compiler/backend/llvm_emit.mdk":
        return src + "\n-- perf_alloc cmt_emit arm: comment-only probe\n"
    return src


def patch_cmt_emit(src):
    return src


INLINE_NORMAL = """
/* Entry point for emitted code: mdk_alloc's hit path without its noinline and
 * without GC_reachable_here, so a ThinLTO link inlines it at every emitted site.
 * Inlined, the slot store may be delayed or merged with the next pop's; until it
 * lands, `next` is a live value that the collector finds in a register or a
 * spill slot, and every later cell hangs off its link word. */
__attribute__((always_inline)) void *mdk_alloc_inline(long long n) {
  size_t size = (size_t)n;
  void **fl = mdk_alloc_freelists;
  if (__builtin_expect(fl != NULL && size < MDK_ALLOC_INLINE_LIMIT, 1)) {
    void **slot = fl + mdk_granules(size);
    void *r = *slot;
    if (__builtin_expect((GC_word)r > GC_TINY_FREELISTS + 1, 1)) {
      void *next = *(void **)r;
      *slot = next;
      *(void **)r = 0;
      GC_PREFETCH_FOR_WRITE(next);%s
      return r;
    }
  }
  return mdk_alloc_refill(n);
}
"""

INLINE_ATOMIC = """
/* Entry point for emitted code: mdk_alloc_atomic's hit path, always_inline. It
 * reads the same mdk_atomic_freelists, which stays NULL under incremental mode. */
__attribute__((always_inline)) void *mdk_alloc_atomic_inline(long long n) {
  size_t size = (size_t)n;
  void **fl = mdk_atomic_freelists;
  if (__builtin_expect(fl != NULL && size < MDK_ALLOC_INLINE_LIMIT, 1)) {
    void **slot = fl + mdk_granules(size);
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
"""

FALLBACK_NORMAL = """void *mdk_alloc_inline(long long n) {
  mdk_gc_stress_tick();
  return GC_malloc((size_t)n);
}
"""

FALLBACK_ATOMIC = """void *mdk_alloc_atomic_inline(long long n) {
  mdk_gc_stress_tick();
  return GC_malloc_atomic((size_t)n);
}
"""


def inline_alloc_runtime(src, barrier="", normal=INLINE_NORMAL):
    """The live runtime plus the two always_inline entry points (libgc 8.2) and their
    GC_malloc / GC_malloc_atomic twins in the `#else` branches. `barrier` is pasted
    after the prefetch of the NORMAL copy, whose text is `normal`."""
    src = sub(src, "  return mdk_alloc_refill(n);\n}\n\n#else\n",
              "  return mdk_alloc_refill(n);\n}\n" + normal % barrier + "\n#else\n" + FALLBACK_NORMAL)
    return sub(src, "  return mdk_alloc_atomic_refill(n);\n}\n\n#else\n",
               "  return mdk_alloc_atomic_refill(n);\n}\n" + INLINE_ATOMIC + "\n#else\n" + FALLBACK_ATOMIC)


def patch_inline_alloc(src):
    """Prototype for #5061: external always_inline entry points mdk_alloc_inline and
    mdk_alloc_atomic_inline, each a copy of the kind's hit path that misses into the
    existing refill. mdk_alloc and mdk_alloc_atomic stay as they are for the runtime's
    own callers. The emitted IR names the new callees, so the `emit` and `build` digests
    differ from the reference by construction. The arm's stage-A emitter is emitted by
    the live tree's emitter and so has no inlined site, and `<work>/<arm>/medaka_emitter`
    (what `emit` runs and what `medaka build` spawns) is that copy. Before measuring `emit`
    or `build`: rebuild it in the arm root with FORCE_EMITTER_REBUILD=1 (test/build_native_medaka.sh),
    copy `<root>/medaka` and `<root>/medaka_emitter` back to `<work>/<arm>/`, and re-run
    `medaka interface write <root>/stdlib/core.mdk` with MEDAKA_ROOT=<root>."""
    return inline_alloc_runtime(src)


def cpatch_inline_alloc(path, src):
    """Emitted allocation sites call the inline entry points: the preamble declares the
    new names with the old attribute strings, and rtLine renames the two callees, so
    every site that goes through it follows. A site that bypasses rtLine would call an
    undeclared @mdk_alloc and fail at clang."""
    if path == "compiler/backend/llvm_preamble.mdk":
        src = sub(src, '    "mdk_alloc"\n    ["i64"]', '    "mdk_alloc_inline"\n    ["i64"]')
        return sub(src, '    "mdk_alloc_atomic"\n    ["i64"]', '    "mdk_alloc_atomic_inline"\n    ["i64"]')
    if path == "compiler/backend/llvm_emit.mdk":
        return sub(src, "  let call = directCall e (Foreign fn) ret ops\n",
                   "  let callee = if fn == \"mdk_alloc\" then \"mdk_alloc_inline\" else if fn == \"mdk_alloc_atomic\" then \"mdk_alloc_atomic_inline\" else fn\n"
                   "  let call = directCall e (Foreign callee) ret ops\n")
    return src


def patch_inline_alloc_atomic(src):
    """The inline_alloc runtime; the arms differ only in which callees the compiler
    patch renames."""
    return inline_alloc_runtime(src)


def cpatch_inline_alloc_atomic(path, src):
    """The pointer-free kind only: emitted float boxes call mdk_alloc_atomic_inline,
    every NORMAL-kind site keeps calling mdk_alloc. `<work>/<arm>/medaka_emitter` is the
    stage-A copy emitted by the live emitter; see patch_inline_alloc for the rebuild
    recipe `emit` and `build` need."""
    if path == "compiler/backend/llvm_preamble.mdk":
        return sub(src, '    "mdk_alloc_atomic"\n    ["i64"]', '    "mdk_alloc_atomic_inline"\n    ["i64"]')
    if path == "compiler/backend/llvm_emit.mdk":
        return sub(src, "  let call = directCall e (Foreign fn) ret ops\n",
                   "  let callee = if fn == \"mdk_alloc_atomic\" then \"mdk_alloc_atomic_inline\" else fn\n"
                   "  let call = directCall e (Foreign callee) ret ops\n")
    return src


def patch_inline_alloc_barrier(src):
    """The prototype runtime with GC_reachable_here(next) kept in the NORMAL inline
    copy, as mdk_alloc has it. Its programs must be built by the inline_alloc compiler
    (`MEDAKA_BIN=<work>/inline_alloc/medaka arms.py --progs-only`); with the live
    compiler no program calls the inline copy."""
    return inline_alloc_runtime(src, "\n      GC_reachable_here(next);")


def patch_mut_inline_no_pop(src):
    """Seeded unsound runtime: the NORMAL inline copy hands out the head cell without
    advancing the slot, so two emitted allocations of a size class share one cell
    while mdk_alloc (the runtime's own path) stays correct. Red only if the gate's
    programs run the inline entry point, i.e. are built by the inline_alloc compiler."""
    return inline_alloc_runtime(src, normal=sub(INLINE_NORMAL, "      *slot = next;\n      *(void **)r = 0;\n", ""))


def patch_mut_inline_heads_unscanned(src):
    """Seeded unsound runtime: the NORMAL list heads live in an atomic (never scanned)
    uncollectable block, so nothing roots a listed cell and the collector frees cells
    still on the list. The retention claim of the inline copy rests on that block
    being scanned; the stress gate must be red here."""
    return sub(inline_alloc_runtime(src), "  void **fl = GC_malloc_uncollectable(GC_TINY_FREELISTS * sizeof(void *));",
               "  void **fl = GC_malloc_atomic_uncollectable(GC_TINY_FREELISTS * sizeof(void *));")


def registry():
    return {k[len("patch_"):]: v for k, v in globals().items() if k.startswith("patch_")}


def cregistry():
    return {k[len("cpatch_"):]: v for k, v in globals().items() if k.startswith("cpatch_")}


def build_compiler(wt, out, arm, root, cpatch, jobs):
    """Two-stage build of a patched compiler inside `root`; returns once
    `<out>/<arm>/medaka` and `medaka_emitter` are in place."""
    changed = 0
    for f in sorted((root / "compiler").rglob("*.mdk")):
        rel = f.relative_to(root).as_posix()
        old = f.read_text()
        new = cpatch(rel, old)
        if new != old:
            f.write_text(new)
            changed += 1
            print(arm, "cpatch changed", rel, flush=True)
    assert changed > 0, "compiler patch of arm %s changed no file" % arm
    shutil.copy2(wt / "medaka_emitter", root / "medaka_emitter")
    for stamp in (".medaka_emitter.srcstamp", ".medaka"):
        s = wt / stamp
        if s.is_dir():
            shutil.copytree(s, root / stamp)
        elif s.exists():
            shutil.copy2(s, root / stamp)
    env = dict(os.environ, MEDAKA_BUILD_CACHE_DIR=str(out / arm / "buildcache"),
               MEDAKA_CODEGEN_JOBS=str(jobs))
    env.pop("MEDAKA_ROOT", None)
    log = out / arm / "compiler_build.log"
    with open(log, "w") as lf:
        r = subprocess.run(["sh", str(root / "test" / "build_native_medaka.sh")], env=env,
                           stdout=lf, stderr=subprocess.STDOUT)
    text = log.read_text()
    print(arm, "compiler build exit", r.returncode, "log", log, flush=True)
    print("\n".join(l for l in text.splitlines() if l.startswith(("stage A", "stage B", "BUILT"))), flush=True)
    if r.returncode != 0:
        sys.exit(1)
    shutil.copy2(root / "medaka", out / arm / "medaka")
    shutil.copy2(root / "medaka_emitter", out / arm / "medaka_emitter")
    # The prelude interface files are keyed to the compiler binary's location, so the copy
    # must re-derive them or every `check` prints "prelude interface stale".
    r = subprocess.run([str(out / arm / "medaka"), "interface", "write", str(root / "stdlib" / "core.mdk")],
                       env=dict(env, MEDAKA_ROOT=str(root)), capture_output=True, text=True)
    print(arm, "interface write exit", r.returncode, flush=True)
    if r.returncode != 0:
        sys.exit(1)


def build(wt, out, arm, patch, jobs, progs_only=False, cpatch=None):
    root = out / arm / "root"
    if root.exists():
        shutil.rmtree(root)
    root.mkdir(parents=True)
    real = ("runtime", ".git") if cpatch is None else \
        ("runtime", ".git", "compiler", "stdlib", "test", "medaka", "medaka_emitter", ".medaka", ".medaka_emitter.srcstamp")
    for e in wt.iterdir():
        if e.name not in real:
            (root / e.name).symlink_to(e)
    shutil.copytree(wt / "runtime", root / "runtime")
    if cpatch is not None:
        shutil.copytree(wt / "compiler", root / "compiler", symlinks=True)
        shutil.copytree(wt / "stdlib", root / "stdlib", symlinks=True)
        (root / "test").mkdir()
        for e in (wt / "test").iterdir():
            (root / "test" / e.name).symlink_to(e)
    (root / "runtime" / "medaka_rt.c").write_text(patch((wt / "runtime" / "medaka_rt.c").read_text()))
    env = dict(os.environ, MEDAKA_ROOT=str(root), MEDAKA_CACHE_DIR=str(out / arm / "cache"),
               MEDAKA_CODEGEN_JOBS=str(jobs), GC_MARKERS="1")
    progs = out / arm / "progs"
    progs.mkdir(exist_ok=True)
    jobs_ = [] if progs_only or cpatch is not None else [(wt / COMPILER_ENTRY, out / arm / "medaka"),
                                                         (wt / EMITTER_ENTRY, out / arm / "medaka_emitter")]
    driver = pathlib.Path(os.environ.get("MEDAKA_BIN") or wt / "medaka")
    if cpatch is not None and not progs_only:
        build_compiler(wt, out, arm, root, cpatch, jobs)
        driver = out / arm / "medaka"
    src_dir = out / arm / "src"
    src_dir.mkdir(exist_ok=True)
    for p in sorted((HERE / "workloads").glob("*.mdk.txt")):
        name = p.name[: -len(".mdk.txt")]
        shutil.copy(p, src_dir / (name + ".mdk"))
        jobs_.append((src_dir / (name + ".mdk"), progs / name))
    for src, dst in jobs_:
        r = subprocess.run([str(driver), "build", str(src), "-o", str(dst)], env=env,
                           capture_output=True, text=True)
        print(arm, dst.name, "exit", r.returncode, (r.stdout + r.stderr)[-300:], flush=True)
        if r.returncode != 0:
            sys.exit(1)


def main():
    reg, creg = registry(), cregistry()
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
        print("\n".join(k + ("  [+compiler patch]" if k in creg else "") for k in sorted(reg)))
        return
    if not a.root or not a.work:
        ap.error("--root and --work are required")
    for arm in a.arms:
        if arm not in reg:
            ap.error("unknown arm %r (have: %s)" % (arm, ", ".join(sorted(reg))))
    wt, out = pathlib.Path(a.root).resolve(), pathlib.Path(a.work).resolve()
    for arm in a.arms:
        build(wt, out, arm, reg[arm], a.jobs, a.progs_only, creg.get(arm))


main()
