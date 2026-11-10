#!/usr/bin/env python3
"""Build the compiler against three variants of runtime/medaka_rt.c.

    python3 arms.py --root /abs/medaka --work /abs/empty/scratch [--base db4b756c0] [arm ...]

  base      the runtime at --base
  nostub    mdk_alloc's hit path without the GC_end_stubborn_change call
  nopad     nostub + GC_set_all_interior_pointers(0), so sizes are not padded by a byte

Each arm gets its own root under --work: a symlink farm over --root with a private
copy of runtime/. The compiler is built from the same sources with `medaka build`,
so the arms differ only in the runtime object. Nothing in --root is written.

`nopad` is a measurement arm only. It also stops the collector from honouring
heap-stored pointers into the middle of an object, and is not known to be sound.
"""
import argparse
import os
import pathlib
import shutil
import subprocess

ARMS = ["base", "nostub", "nopad"]


def sub(s, old, new):
    assert s.count(old) == 1, (old, s.count(old))
    return s.replace(old, new)


def patch(src, arm):
    if arm == "base":
        return src
    src = sub(src, "      GC_end_stubborn_change(slot);\n", "")
    if arm == "nostub":
        return src
    src = sub(src, "  GC_INIT();\n  mdk_gc_prev_warn",
              "  GC_set_all_interior_pointers(0);\n  GC_INIT();\n  mdk_gc_prev_warn")
    src = sub(src, "  size_t granules = (size + GC_GRANULE_BYTES) / GC_GRANULE_BYTES;",
              "  size_t granules = (size + GC_GRANULE_BYTES - 1) / GC_GRANULE_BYTES + (size == 0);")
    src = sub(src, "    void **slot = fl + (size + GC_GRANULE_BYTES) / GC_GRANULE_BYTES;",
              "    void **slot = fl + (size + GC_GRANULE_BYTES - 1) / GC_GRANULE_BYTES + (size == 0);")
    return src


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--base", default="db4b756c0a7eaed02a003cb16dfdf27a948858f3")
    ap.add_argument("arms", nargs="*", default=ARMS)
    a = ap.parse_args()
    wt, out = pathlib.Path(a.root), pathlib.Path(a.work)
    base_rt = subprocess.run(["git", "-C", str(wt), "show", a.base + ":runtime/medaka_rt.c"],
                             capture_output=True, text=True, check=True).stdout
    for arm in a.arms:
        root = out / arm / "root"
        if root.exists():
            shutil.rmtree(root)
        root.mkdir(parents=True)
        for e in wt.iterdir():
            if e.name not in ("runtime", ".git"):
                (root / e.name).symlink_to(e)
        shutil.copytree(wt / "runtime", root / "runtime")
        (root / "runtime" / "medaka_rt.c").write_text(patch(base_rt, arm))
        env = dict(os.environ, MEDAKA_ROOT=str(root), MEDAKA_CACHE_DIR=str(out / arm / "cache"),
                   MEDAKA_CODEGEN_JOBS="4", GC_MARKERS="1")
        r = subprocess.run([str(wt / "medaka"), "build", str(wt / "compiler/driver/medaka_cli.mdk"),
                            "-o", str(out / arm / "medaka")], env=env, capture_output=True, text=True)
        print(arm, "exit", r.returncode, (r.stdout + r.stderr)[-400:])


main()
