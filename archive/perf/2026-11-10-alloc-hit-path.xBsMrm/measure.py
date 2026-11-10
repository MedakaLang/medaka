#!/usr/bin/env python3
"""Measure the arms built by arms.py on compiler `check` workloads.

    python3 measure.py --root /abs/medaka --work /abs/scratch [arm ...]

Writes measure.json into --work. Shared-box discipline: the primary metrics are
user-space instruction counts (callgrind for the lexer closure, the hardware
counter for the full check), which do not move with load. CPU seconds and cycles
are taken over interleaved rounds (base, nostub, nopad, base, ...) so that drift
in box load hits every arm alike; the minimum is reported. Every arm must print
the same stdout and stderr; their digests are recorded.
"""
import argparse
import concurrent.futures
import hashlib
import json
import os
import pathlib
import statistics
import subprocess

ROUNDS = 3


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("arms", nargs="*", default=["base", "nostub", "nopad"])
    a = ap.parse_args()
    wt, out, arms = pathlib.Path(a.root), pathlib.Path(a.work), a.arms
    lexer = str(wt / "compiler/frontend/lexer.mdk")
    full = str(wt / "compiler/driver/medaka_cli.mdk")
    env = dict(os.environ, MEDAKA_ROOT=str(wt), GC_MARKERS="1")

    def digest(arm, target):
        p = subprocess.run([str(out / arm / "medaka"), "check", target], env=env, capture_output=True)
        return p.returncode, hashlib.sha256(p.stdout).hexdigest()[:12], hashlib.sha256(p.stderr).hexdigest()[:12]

    def perf_run(arm, target, tag):
        pf = out / arm / ("perf.%s.csv" % tag)
        pid = os.fork()
        if pid == 0:
            devnull = os.open(os.devnull, os.O_WRONLY)
            os.dup2(devnull, 1)
            os.dup2(devnull, 2)
            os.execvpe("perf", ["perf", "stat", "-x,", "-o", str(pf), "-e", "instructions:u,cycles:u", "--",
                                str(out / arm / "medaka"), "check", target], env)
        _, status, ru = os.wait4(pid, 0)
        vals = {}
        for line in pf.read_text().splitlines():
            f = line.split(",")
            if len(f) > 2 and f[0].isdigit():
                vals[f[2]] = int(f[0])
        return {"exit": os.waitstatus_to_exitcode(status), "cpu_s": ru.ru_utime + ru.ru_stime,
                "rss_kib": ru.ru_maxrss, "instr": vals.get("instructions:u"), "cycles": vals.get("cycles:u")}

    def summarise(runs):
        return {"exit": max(r["exit"] for r in runs),
                "instr_median": int(statistics.median(r["instr"] for r in runs)),
                "instr_spread": max(r["instr"] for r in runs) - min(r["instr"] for r in runs),
                "cycles_min": min(r["cycles"] for r in runs),
                "cpu_s_min": round(min(r["cpu_s"] for r in runs), 2),
                "cpu_s_all": [round(r["cpu_s"], 2) for r in runs],
                "rss_mib": round(max(r["rss_kib"] for r in runs) / 1024)}

    def cg(arm):
        f = out / arm / "lexer.callgrind.out"
        subprocess.run(["valgrind", "--tool=callgrind", "--callgrind-out-file=" + str(f),
                        str(out / arm / "medaka"), "check", lexer], env=env, capture_output=True)
        for line in open(f, errors="replace"):
            if line.startswith("totals:"):
                return int(line.split()[1])

    res = {arm: {} for arm in arms}
    for arm in arms:
        res[arm]["lexer_digest"] = digest(arm, lexer)
    for name, target in (("lexer", lexer), ("full", full)):
        runs = {arm: [] for arm in arms}
        for rnd in range(ROUNDS):
            for arm in arms:
                runs[arm].append(perf_run(arm, target, "%s.%d" % (name, rnd)))
        for arm in arms:
            res[arm][name] = summarise(runs[arm])
            print(arm, name, res[arm][name], flush=True)
    for arm in arms:
        res[arm]["full_digest"] = digest(arm, full)
    with concurrent.futures.ThreadPoolExecutor(3) as ex:
        for arm, ir in zip(arms, ex.map(cg, arms)):
            res[arm]["lexer_callgrind_ir"] = ir
    (out / "measure.json").write_text(json.dumps(res, indent=1) + "\n")


main()
