#!/usr/bin/env python3
"""Two-or-more-arm measurement of the micro-benchmarks: instructions, bytes allocated, CPU seconds.

    bench_arms.py --work /abs/empty/scratch --bench /abs/dir-of-.mdk.txt \
        --arm base=/abs/tree-at-commit-A --arm head=/abs/tree-at-commit-B \
        [--names bintrees,exprsimp,startup] [--repeats 5]

Each arm is a built checkout (its own ./medaka, its own stdlib). A benchmark is built once per arm
with `medaka build`, then run `--repeats` times with the arms ALTERNATING (arm order rotates per
repeat). Per arm it prints
  * instructions:u from `perf stat` (the primary metric; min and max over the repeats),
  * bytes allocated (the `_alloc` variant prints allocBytes() to stderr, as the baseline's bench.py),
  * CPU seconds, user+sys, min / median / max over the repeats,
  * md5 of stdout (arms must agree).
Output: a JSON file in --work and a Markdown table on stdout.
"""
import argparse
import hashlib
import json
import os
import pathlib
import re
import resource
import shutil
import statistics
import subprocess
import sys


def alloc_variant(text):
    head, sep, _ = text.partition("main : <IO> Unit\n")
    assert sep, "benchmark must end with the uniform main"
    return ("import io.{eprintln}\n" + head + "main =\n  let r = workload ()\n"
            "  putStrLn (intToString r)\n  eprintln (floatToString (allocBytes ()))\n")


def build(tree, src, out):
    env = dict(os.environ, MEDAKA_STRICT="1", MEDAKA_CODEGEN_JOBS="4")
    r = subprocess.run(["nice", "-n", "10", str(tree / "medaka"), "build", str(src), "-o", str(out)],
                       env=env, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit("build failed: %s\n%s" % (src, (r.stdout + r.stderr)[-1500:]))


def perf_instr(binary):
    env = dict(os.environ, GC_MARKERS="1")
    r = subprocess.run(["perf", "stat", "-x,", "-e", "instructions:u", str(binary)],
                       env=env, capture_output=True, text=True)
    m = re.search(r"^([\d,]+),,instructions:u", r.stderr, re.M)
    return int(m.group(1)), r.stdout


def cpu_run(binary):
    env = dict(os.environ, GC_MARKERS="1")
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    r = subprocess.run([str(binary)], env=env, capture_output=True, text=True)
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    return (after.ru_utime - before.ru_utime) + (after.ru_stime - before.ru_stime), r.stdout


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", required=True)
    ap.add_argument("--bench", required=True)
    ap.add_argument("--arm", action="append", required=True)
    ap.add_argument("--names", default="bintrees,exprsimp,startup")
    ap.add_argument("--repeats", type=int, default=5)
    a = ap.parse_args()
    work = pathlib.Path(a.work).resolve()
    arms = [(x.split("=", 1)[0], pathlib.Path(x.split("=", 1)[1]).resolve()) for x in a.arm]
    res = {}
    for name in a.names.split(","):
        text = (pathlib.Path(a.bench) / (name + ".mdk.txt")).read_text()
        bins = {}
        for arm, tree in arms:
            d = work / name / arm
            d.mkdir(parents=True, exist_ok=True)
            (d / (name + ".mdk")).write_text(text)
            (d / (name + "_alloc.mdk")).write_text(alloc_variant(text))
            build(tree, d / (name + ".mdk"), d / name)
            build(tree, d / (name + "_alloc.mdk"), d / (name + "_alloc"))
            bins[arm] = d
        r = {arm: {"instr": [], "cpu": [], "md5": set(), "alloc": None} for arm, _ in arms}
        for i in range(a.repeats):
            order = arms[i % len(arms):] + arms[:i % len(arms)]
            for arm, _ in order:
                ins, out = perf_instr(bins[arm] / name)
                r[arm]["instr"].append(ins)
                r[arm]["md5"].add(hashlib.md5(out.encode()).hexdigest())
                t, out2 = cpu_run(bins[arm] / name)
                r[arm]["cpu"].append(t)
                r[arm]["md5"].add(hashlib.md5(out2.encode()).hexdigest())
        for arm, _ in arms:
            p = subprocess.run([str(bins[arm] / (name + "_alloc"))], env=dict(os.environ, GC_MARKERS="1"),
                               capture_output=True, text=True)
            r[arm]["alloc"] = float(p.stderr.strip().splitlines()[-1])
            r[arm]["md5"] = sorted(r[arm]["md5"])
        res[name] = r
    (work / "bench_arms.json").write_text(json.dumps(res, indent=1))
    base = arms[0][0]
    for name, r in res.items():
        print("\n### %s (stdout md5: %s)" % (name, "; ".join("%s %s" % (k, ",".join(v["md5"])) for k, v in r.items())))
        print("| arm | instructions:u (min) | vs %s | spread | bytes allocated | CPU s min / median / max |" % base)
        print("|---|---:|---:|---:|---:|---|")
        b = min(r[base]["instr"])
        for arm, _ in arms:
            v = r[arm]
            m = min(v["instr"])
            print("| %s | %s | %+.2f%% | %s | %s | %.3f / %.3f / %.3f |" % (
                arm, format(m, ","), 100.0 * (m - b) / b, format(max(v["instr"]) - m, ","),
                format(int(v["alloc"]), ","), min(v["cpu"]), statistics.median(v["cpu"]), max(v["cpu"])))


main()
