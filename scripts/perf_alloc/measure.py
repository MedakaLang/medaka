#!/usr/bin/env python3
"""Measure the arms built by arms.py: workloads x arms x rounds, interleaved.

    python3 measure.py --root /abs/medaka --work /abs/scratch [--rounds 3] [--reps 5]
                       [--workloads check,emit,listsum] [arm ...]

The first arm named is the reference the table is compared against. Within each
workload the arms alternate every round (a, b, a, b, ...), so drift in box load
hits every arm alike. Every run is `perf stat -e instructions:u,cycles:u`, so the
metrics are user-space event counts plus kernel-accounted CPU time; wall time is
never recorded. Per arm per workload, measure.json holds:

  instr_median / instr_spread   median and max-min of user instructions
  cycles_min                    minimum user cycles
  cpu_s_min                     minimum user+sys CPU seconds
  rss_mib                       maximum peak RSS over the runs
  digest                        sha256[:12] of exit code, stdout and stderr (first run)
  digest_equal                  every run of the arm printed that same digest

A digest that differs from the reference arm's, or an arm whose runs differ among
themselves, makes the run exit 3 after writing the file: an arm that changes a
program's output is a bug, not a speed-up. Programs of a tenth of a second get
`--reps` runs per round; the compiler workloads get one.

Workloads (fixed): check = `medaka check` of compiler/driver/medaka_cli.mdk;
emit = the emitter binary alone on that entry; listsum, mandel, wordfreq = the
programs arms.py built, run to completion.
"""
import argparse
import hashlib
import json
import os
import pathlib
import statistics
import subprocess
import sys

CLI = "compiler/driver/medaka_cli.mdk"
PROGRAMS = ["listsum", "mandel", "wordfreq"]
ALL = ["check", "emit"] + PROGRAMS


def command(wt, out, arm, workload):
    a = out / arm
    if workload == "check":
        return [str(a / "medaka"), "check", str(wt / CLI)]
    if workload == "emit":
        return [str(a / "medaka_emitter"), str(wt / "stdlib/runtime.mdk"), str(wt / "stdlib/core.mdk"),
                str(wt / CLI), str(wt / "compiler/driver"), str(wt / "compiler"), str(wt / "compiler"),
                str(wt / "stdlib")]
    return [str(a / "progs" / workload)]


def file_digest(path, exit_code):
    h = hashlib.sha256(str(exit_code).encode())
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()[:12]


def perf_run(cmd, env, tmp):
    pf, so, se = tmp / "perf.csv", tmp / "stdout", tmp / "stderr"
    pid = os.fork()
    if pid == 0:
        os.dup2(os.open(so, os.O_WRONLY | os.O_CREAT | os.O_TRUNC), 1)
        os.dup2(os.open(se, os.O_WRONLY | os.O_CREAT | os.O_TRUNC), 2)
        os.execvpe("perf", ["perf", "stat", "-x,", "-o", str(pf), "-e", "instructions:u,cycles:u", "--"] + cmd, env)
    _, status, ru = os.wait4(pid, 0)
    code = os.waitstatus_to_exitcode(status)
    vals = {}
    for line in pf.read_text().splitlines():
        f = line.split(",")
        if len(f) > 2 and f[0].isdigit():
            vals[f[2]] = int(f[0])
    h = hashlib.sha256()
    for part in (so, se):
        h.update(file_digest(part, "").encode())
    return {"exit": code, "cpu_s": ru.ru_utime + ru.ru_stime, "rss_kib": ru.ru_maxrss,
            "instr": vals.get("instructions:u"), "cycles": vals.get("cycles:u"),
            "digest": h.hexdigest()[:12] + ":exit%d" % code}


def summarise(runs):
    return {"runs": len(runs),
            "instr_median": int(statistics.median(r["instr"] for r in runs)),
            "instr_spread": max(r["instr"] for r in runs) - min(r["instr"] for r in runs),
            "cycles_min": min(r["cycles"] for r in runs),
            "cpu_s_min": round(min(r["cpu_s"] for r in runs), 3),
            "rss_mib": round(max(r["rss_kib"] for r in runs) / 1024, 1),
            "digest": runs[0]["digest"],
            "digest_equal": all(r["digest"] == runs[0]["digest"] for r in runs)}


def pct(x, ref):
    return "%+.1f%%" % (100.0 * (x - ref) / ref)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--rounds", type=int, default=3)
    ap.add_argument("--reps", type=int, default=5)
    ap.add_argument("--workloads", default=",".join(ALL))
    ap.add_argument("arms", nargs="*", default=["preflip", "base"])
    a = ap.parse_args()
    wt, out, arms = pathlib.Path(a.root).resolve(), pathlib.Path(a.work).resolve(), a.arms
    workloads = a.workloads.split(",")
    env = dict(os.environ, MEDAKA_ROOT=str(wt), GC_MARKERS="1")
    tmp = out / "measure.tmp"
    tmp.mkdir(exist_ok=True)
    res, bad = {}, []
    for w in workloads:
        per = 1 if w in ("check", "emit") else a.reps
        runs = {arm: [] for arm in arms}
        for _ in range(a.rounds):
            for arm in arms:
                for _ in range(per):
                    runs[arm].append(perf_run(command(wt, out, arm, w), env, tmp))
        res[w] = {arm: summarise(runs[arm]) for arm in arms}
        ref = res[w][arms[0]]
        for arm in arms:
            r = res[w][arm]
            if not r["digest_equal"] or r["digest"] != ref["digest"]:
                bad.append("%s/%s digest %s (ref %s) equal-among-runs=%s" % (w, arm, r["digest"], ref["digest"], r["digest_equal"]))
            print("%-8s %-24s instr %14d (%s, spread %.1f%%)  cycles %14d (%s)  cpu_s %8.3f (%s)  rss %7.1f MiB (%s)  %s" % (
                w, arm, r["instr_median"], pct(r["instr_median"], ref["instr_median"]),
                100.0 * r["instr_spread"] / r["instr_median"], r["cycles_min"], pct(r["cycles_min"], ref["cycles_min"]),
                r["cpu_s_min"], pct(r["cpu_s_min"], ref["cpu_s_min"]), r["rss_mib"], pct(r["rss_mib"], ref["rss_mib"]),
                r["digest"]), flush=True)
    doc = {"schema": 1, "reference": arms[0], "arms": arms, "rounds": a.rounds, "reps": a.reps, "results": res}
    (out / "measure.json").write_text(json.dumps(doc, indent=1) + "\n")
    if bad:
        print("DIGEST MISMATCH:\n  " + "\n  ".join(bad), file=sys.stderr)
        sys.exit(3)


main()
