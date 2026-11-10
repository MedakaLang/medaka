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
