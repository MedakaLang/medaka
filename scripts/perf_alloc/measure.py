#!/usr/bin/env python3
"""Measure the arms built by arms.py: workloads x arms x rounds, interleaved.

    python3 measure.py --root /abs/medaka --work /abs/scratch [--rounds 3] [--reps 5]
                       [--workloads build,check,emit,listsum] [arm ...]

The first arm named is the reference the table is compared against. Within each
workload the arms alternate every round (a, b, a, b, ...), so drift in box load
hits every arm alike. Every run is `perf stat -e instructions:u,cycles:u`, so the
metrics are user-space event counts plus kernel-accounted CPU time; wall time is
never recorded. measure.json also records `link`, the link mode `medaka build` picks on
this box ("ThinLTO" or "plain", the decision of `detectLto` in build_cmd.mdk, replayed
here). Per arm per workload, measure.json holds:

  instr_median / instr_spread   median and max-min of user instructions
  cycles_min                    minimum user cycles
  cpu_s_min                     minimum user+sys CPU seconds
  rss_mib                       maximum peak RSS over the runs
  digest                        sha256[:12] of exit code, stdout and stderr (first run)
  digest_equal                  every run of the arm printed that same digest

`build` adds binary_bytes (size of the built binary), clang_cpu_s and emitter_cpu_s
(of the run with the least total CPU; see below). Its digest is the sha256[:12] of the
built binary plus the exit code. Each run builds with a fresh private
MEDAKA_CACHE_DIR, so the runtime object and every other cached artifact is rebuilt.

A digest that differs from the reference arm's, or an arm whose runs differ among
themselves, makes the run exit 3 after writing the file: an arm that changes a
program's output is a bug, not a speed-up. Programs of a tenth of a second get
`--reps` runs per round; the compiler workloads get one.

build CPU attribution: CC points at a shim that runs the real clang and appends the
CPU seconds (user+sys, descendants included, so lld and the LTO backend threads count)
of each invocation to a log. clang_cpu_s is that sum; emitter_cpu_s is the total
process-tree CPU (wait4 rusage of the `perf stat` tree) minus clang_cpu_s, i.e. the
emitter plus the driver itself. The two sum to the total by construction; the shim's own
interpreter start-up is counted in the total and is a few milliseconds per invocation.

Workloads (fixed): build = a cache-cold `medaka build` of compiler/driver/medaka_cli.mdk by
the arm's compiler; check = `medaka check` of compiler/driver/medaka_cli.mdk;
emit = the emitter binary alone on that entry; listsum, mandel, wordfreq = the
programs arms.py built, run to completion.
"""
import argparse
import hashlib
import json
import os
import pathlib
import shutil
import statistics
import subprocess
import sys
import tempfile

CLI = "compiler/driver/medaka_cli.mdk"
PROGRAMS = ["listsum", "mandel", "wordfreq"]
ALL = ["check", "emit"] + PROGRAMS
HEAVY = ("build", "check", "emit")
SHIM = """#!/usr/bin/env python3
import os, sys, subprocess
p = subprocess.Popen([%r] + sys.argv[1:])
_, st, ru = os.wait4(p.pid, 0)
p.returncode = 0
with open(os.environ["CCSHIM_LOG"], "a") as f:
    f.write("%%.6f\\n" %% (ru.ru_utime + ru.ru_stime))
sys.exit(os.waitstatus_to_exitcode(st))
"""


def link_mode():
    """The decision of `detectLto` (compiler/driver/build_cmd.mdk) for CC=clang."""
    if os.environ.get("MEDAKA_NO_LTO"):
        return "plain"
    v = subprocess.run(["clang", "--version"], capture_output=True, text=True)
    if v.returncode != 0 or "clang" not in v.stdout:
        return "plain"
    if os.uname().sysname == "Darwin":
        return "ThinLTO"
    p = subprocess.run(["clang", "-print-prog-name=ld.lld"], capture_output=True, text=True).stdout.strip()
    return "ThinLTO" if p.startswith("/") and os.path.exists(p) else "plain"


def command(wt, out, arm, workload):
    a = out / arm
    if workload == "build":
        return [str(a / "medaka"), "build", str(wt / CLI), "-o", str(out / "measure.tmp" / ("built." + arm))]
    if workload == "check":
        return [str(a / "medaka"), "check", str(wt / CLI)]
    if workload == "emit":
        return [str(a / "medaka_emitter"), str(wt / "stdlib/runtime.mdk"), str(wt / "stdlib/core.mdk"),
                str(wt / CLI), str(wt / "compiler/driver"), str(wt / "compiler"), str(wt / "compiler"),
                str(wt / "stdlib")]
    return [str(a / "progs" / workload)]


def file_digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()[:12]


def perf_run(cmd, env, tmp, built=None):
    pf, so, se = tmp / "perf.csv", tmp / "stdout", tmp / "stderr"
    shim_log = tmp / "ccshim.log"
    if built is not None:
        shim_log.write_text("")
        built.unlink(missing_ok=True)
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
    extra = {}
    if built is None:
        for part in (so, se):
            h.update(file_digest(part).encode())
    else:
        h.update(file_digest(built).encode() if built.exists() else b"missing")
        extra["binary_bytes"] = built.stat().st_size if built.exists() else 0
        clang = sum(float(l) for l in shim_log.read_text().split())
        extra["clang_cpu_s"] = clang
        extra["emitter_cpu_s"] = ru.ru_utime + ru.ru_stime - clang
    return dict({"exit": code, "cpu_s": ru.ru_utime + ru.ru_stime, "rss_kib": ru.ru_maxrss,
                 "instr": vals.get("instructions:u"), "cycles": vals.get("cycles:u"),
                 "digest": h.hexdigest()[:12] + ":exit%d" % code}, **extra)


def summarise(runs):
    best = min(runs, key=lambda r: r["cpu_s"])
    extra = {}
    if "binary_bytes" in best:
        extra = {"binary_bytes": best["binary_bytes"], "clang_cpu_s": round(best["clang_cpu_s"], 3),
                 "emitter_cpu_s": round(best["emitter_cpu_s"], 3)}
    return dict(extra, **{"runs": len(runs),
            "instr_median": int(statistics.median(r["instr"] for r in runs)),
            "instr_spread": max(r["instr"] for r in runs) - min(r["instr"] for r in runs),
            "cycles_min": min(r["cycles"] for r in runs),
            "cpu_s_min": round(min(r["cpu_s"] for r in runs), 3),
            "rss_mib": round(max(r["rss_kib"] for r in runs) / 1024, 1),
            "digest": runs[0]["digest"],
            "digest_equal": all(r["digest"] == runs[0]["digest"] for r in runs)})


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
    tmp = out / "measure.tmp"
    tmp.mkdir(exist_ok=True)
    shim = tmp / "cc"
    real_clang = subprocess.run(["which", "clang"], capture_output=True, text=True, check=True).stdout.strip()
    shim.write_text(SHIM % real_clang)
    shim.chmod(0o755)
    link = link_mode()
    print("link mode:", link, flush=True)

    def build_root(arm):
        """The MEDAKA_ROOT for `build`: the live tree's compiler/ and stdlib/ as real
        copies (the compiler bakes a fingerprint of them into every binary it builds,
        and a symlinked or patched copy would make arms' binaries differ for that
        reason alone) over the arm's runtime/. One directory serves every arm, since
        the compiler also bakes in the root's path; only the runtime/ link and the
        prelude interface files are re-pointed per arm."""
        root = out / "buildroot"
        if not root.exists():
            root.mkdir()
            for e in wt.iterdir():
                if e.name not in ("runtime", ".git", "compiler", "stdlib"):
                    (root / e.name).symlink_to(e)
            shutil.copytree(wt / "compiler", root / "compiler", symlinks=True)
            shutil.copytree(wt / "stdlib", root / "stdlib", symlinks=True)
        rt = root / "runtime"
        rt.unlink(missing_ok=True)
        rt.symlink_to(out / arm / "root" / "runtime")
        r = subprocess.run([str(out / arm / "medaka"), "interface", "write", str(root / "stdlib" / "core.mdk")],
                           env=dict(os.environ, MEDAKA_ROOT=str(root)), capture_output=True, text=True)
        # A compiler built by plain `medaka build` carries no build stamp and refuses; it
        # also never reports the interface stale, so there is nothing to refresh.
        if r.returncode != 0 and "no build fingerprint" not in r.stderr:
            sys.exit("interface write failed: " + r.stderr)
        return root

    def arm_env(arm, w):
        # A compiler-patch arm carries its own tree; its baked source fingerprint is that tree's.
        root = out / arm / "root"
        own = (root / "compiler").is_dir() and not (root / "compiler").is_symlink()
        env = dict(os.environ, MEDAKA_ROOT=str(root if own else wt), GC_MARKERS="1")
        if w == "build":
            env.update(MEDAKA_ROOT=str(build_root(arm)), CC=str(shim), CCSHIM_LOG=str(tmp / "ccshim.log"))
        return env
    res, bad = {}, []
    for w in workloads:
        per = 1 if w in HEAVY else a.reps
        runs = {arm: [] for arm in arms}
        for _ in range(a.rounds):
            for arm in arms:
                for _ in range(per):
                    cmd = command(wt, out, arm, w)
                    if w == "build":
                        env = arm_env(arm, w)
                        env["MEDAKA_CACHE_DIR"] = tempfile.mkdtemp(prefix="cold.", dir=str(tmp))
                        try:
                            runs[arm].append(perf_run(cmd, env, tmp, pathlib.Path(cmd[-1])))
                        finally:
                            shutil.rmtree(env["MEDAKA_CACHE_DIR"], ignore_errors=True)
                    else:
                        runs[arm].append(perf_run(cmd, arm_env(arm, w), tmp))
        res[w] = {arm: summarise(runs[arm]) for arm in arms}
        ref = res[w][arms[0]]
        for arm in arms:
            r = res[w][arm]
            if not r["digest_equal"] or r["digest"] != ref["digest"]:
                bad.append("%s/%s digest %s (ref %s) equal-among-runs=%s" % (w, arm, r["digest"], ref["digest"], r["digest_equal"]))
            if w == "build":
                print("   build %s: binary %d bytes, clang %.1f of %.1f CPU s (%.0f%%), emitter+driver %.1f s" % (
                    arm, r["binary_bytes"], r["clang_cpu_s"], r["clang_cpu_s"] + r["emitter_cpu_s"],
                    100.0 * r["clang_cpu_s"] / (r["clang_cpu_s"] + r["emitter_cpu_s"]), r["emitter_cpu_s"]))
            print("%-8s %-24s instr %14d (%s, spread %.1f%%)  cycles %14d (%s)  cpu_s %8.3f (%s)  rss %7.1f MiB (%s)  %s" % (
                w, arm, r["instr_median"], pct(r["instr_median"], ref["instr_median"]),
                100.0 * r["instr_spread"] / r["instr_median"], r["cycles_min"], pct(r["cycles_min"], ref["cycles_min"]),
                r["cpu_s_min"], pct(r["cpu_s_min"], ref["cpu_s_min"]), r["rss_mib"], pct(r["rss_mib"], ref["rss_mib"]),
                r["digest"]), flush=True)
    doc = {"schema": 2, "link": link, "reference": arms[0], "arms": arms, "rounds": a.rounds, "reps": a.reps, "results": res}
    (out / "measure.json").write_text(json.dumps(doc, indent=1) + "\n")
    if bad:
        print("DIGEST MISMATCH:\n  " + "\n  ".join(bad), file=sys.stderr)
        sys.exit(3)


main()
