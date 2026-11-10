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
Measurement arms such as `nopad` are not known to be sound. Mutant arms (`mut_*`)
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


def patch_nopad(src):
    """No interior-pointer padding byte: sizes are not rounded up by one byte."""
    src = sub(src, "  GC_INIT();\n  mdk_gc_prev_warn",
              "  GC_set_all_interior_pointers(0);\n  GC_INIT();\n  mdk_gc_prev_warn")
    src = sub(src, "  size_t granules = (size + GC_GRANULE_BYTES) / GC_GRANULE_BYTES;",
              "  size_t granules = (size + GC_GRANULE_BYTES - 1) / GC_GRANULE_BYTES + (size == 0);")
    return sub(src, "    void **slot = fl + (size + GC_GRANULE_BYTES) / GC_GRANULE_BYTES;",
               "    void **slot = fl + (size + GC_GRANULE_BYTES - 1) / GC_GRANULE_BYTES + (size == 0);")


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
    size_t granules = (size + GC_GRANULE_BYTES) / GC_GRANULE_BYTES;
    void *r;
    GC_FAST_MALLOC_GRANS(r, granules, fl, 0, GC_I_PTRFREE, GC_malloc_atomic(size), (void)0);
    return r;
  }
  return GC_malloc_atomic(size);
}"""


def patch_mut_ptrfree_head_only(src):
    """Seeded unsound runtime: pointer-free cells come from an inline free list kept
    by its head only. The link word of a pointer-free cell is never traced, so every
    cell after the head is unreachable and a collection frees it while it is still
    on the list; it is then handed out again while another object owns it."""
    return sub(src, """void *mdk_alloc_atomic(long long n) {
  mdk_gc_stress_tick();
  return GC_malloc_atomic((size_t)n);
}""", MUT_ATOMIC)


def registry():
    return {k[len("patch_"):]: v for k, v in globals().items() if k.startswith("patch_")}


def build(wt, out, arm, patch, jobs):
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
    jobs_ = [(wt / COMPILER_ENTRY, out / arm / "medaka"), (wt / EMITTER_ENTRY, out / arm / "medaka_emitter")]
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
    ap.add_argument("arms", nargs="*", default=["base", "nopad"])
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
        build(wt, out, arm, reg[arm], a.jobs)


main()
