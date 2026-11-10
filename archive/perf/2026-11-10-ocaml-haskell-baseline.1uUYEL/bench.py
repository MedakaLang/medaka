#!/usr/bin/env python3
"""Build and measure the Medaka / OCaml / Haskell benchmark twins.

    python3 bench.py --root /abs/medaka --work /abs/empty/scratch [--only fib,mandel] [--jobs 4]

Writes results.json beside this script. Nothing is built inside the repository:
sources are copied into --work first, because ocamlopt and ghc drop object files
beside their input.

Per program and language it records
  * stdout (the three languages must agree),
  * instructions executed (callgrind, deterministic),
  * the share of those instructions spent in runtime memory-management symbols,
  * bytes allocated, as reported by each runtime,
  * CPU seconds (user + sys, minimum of --repeats native runs) and peak RSS.
"""
import argparse
import concurrent.futures
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import time

HERE = pathlib.Path(__file__).resolve().parent
LANGS = {"medaka": ("mdk", ".mdk"), "ocaml": ("ocaml", ".ml"), "haskell": ("haskell", ".hs")}
# The Medaka sources are filed as <name>.mdk.txt so the repository's own lint and
# format gates, which are written for compiler source, do not claim them. They are
# copied to <name>.mdk in the scratch directory before building.
FILED_EXT = {"medaka": ".mdk.txt", "ocaml": ".ml", "haskell": ".hs"}

# Runtime memory-management symbols, by language. The inlined allocation fast
# path (Medaka's free-list pop, OCaml's and GHC's bump) is mutator code and is
# not counted; these buckets are the out-of-line allocator plus the collector.
MM = {
    "medaka": re.compile(r"\bGC_|\bmdk_alloc|\bmdk_gc"),
    "ocaml": re.compile(
        r"\bcaml_(alloc|call_gc|garbage|minor|major|empty_minor|oldify|darken|mark|sweep|shared_|"
        r"gc_|collect|scan_roots|do_roots|final|ephe|memprof|stw|process_pending|poll|"
        r"try_run_on_all|domain_|plat_|ev_|adjust_|update_|reset_|cycle_|opportunistic|compact|"
        r"scanobject|intern|free_|stat_|mem_|global_barrier|handle_|orphan|check_urgent)"
        r"|\boldify_|\bpool_|\bmark_|\bsweep|\bscan_stack|\bephe_|\bintern_|\bverify_|\blarge_alloc"
    ),
    "haskell": re.compile(
        r"\b(evacuate|scavenge|scav_|GarbageCollect|gc_|copy|alloc|sweep|mark|nonmoving|resurrect|"
        r"tidy|traverse|compact|resizeNurser|clearNurser|countNurser|freeChain|freeGroup|free_|"
        r"splitFree|returnMemory|calcNeeded|updateNursery|initGc|scheduleDoGC|stg_gc|stg_ap_.*gc|"
        r"heapCensus|stat_|getNewNursery|rts_clearMemory|zeroSlop|checkTagged|update_|waitForGc|"
        r"shutdown_gc|collect|releaseSpace|move|eval_thunk|prepare_|thread_|new_gc)"
    ),
}


def run(cmd, env=None, timeout=3600, cwd=None):
    e = dict(os.environ)
    if env:
        e.update(env)
    return subprocess.run(cmd, env=e, cwd=cwd, capture_output=True, text=True, timeout=timeout)


def runtime_env(lang):
    # One marker thread: valgrind serialises threads anyway, and CPU seconds
    # then count one mutator rather than idle marker spinning.
    return {"GC_MARKERS": "1"} if lang == "medaka" else {}


def runtime_args(lang):
    # -V0 turns the RTS tick timer off so instruction counts are repeatable.
    return ["+RTS", "-V0", "-RTS"] if lang == "haskell" else []


def alloc_variant(src_text):
    """Medaka only: same program, printing allocBytes() to stderr after the result."""
    head, sep, _ = src_text.partition("main : <IO> Unit\n")
    assert sep, "benchmark must end with the uniform main"
    tail = (
        "main =\n"
        "  let r = workload ()\n"
        "  putStrLn (intToString r)\n"
        "  eprintln (floatToString (allocBytes ()))\n"
    )
    return "import io.{eprintln}\n" + head + tail


def build(root, work, lang, name):
    sub, ext = LANGS[lang]
    src = HERE / sub / (name + FILED_EXT[lang])
    if not src.exists():
        return None
    sdir = work / "src" / lang
    bdir = work / "bin" / lang
    sdir.mkdir(parents=True, exist_ok=True)
    bdir.mkdir(parents=True, exist_ok=True)
    copy = sdir / (name + ext)
    shutil.copyfile(src, copy)
    out = bdir / name
    if lang == "medaka":
        r = run([str(root / "medaka"), "build", str(copy), "-o", str(out), "--keep-ir"],
                env={"MEDAKA_STRICT": "1"})
        if r.returncode == 0:
            acopy = sdir / (name + "_alloc" + ext)
            acopy.write_text(alloc_variant(src.read_text()))
            r2 = run([str(root / "medaka"), "build", str(acopy), "-o", str(bdir / (name + "_alloc"))],
                     env={"MEDAKA_STRICT": "1"})
            if r2.returncode != 0:
                return {"error": "alloc variant: " + (r2.stdout + r2.stderr)[-2000:]}
    elif lang == "ocaml":
        r = run(["ocamlopt", "-O3", "-o", str(out), str(copy)], cwd=str(sdir))
    else:
        odir = work / "obj" / "haskell" / name
        odir.mkdir(parents=True, exist_ok=True)
        r = run(["ghc", "-O2", "-rtsopts", "-outputdir", str(odir), "-o", str(out), str(copy)])
    if r.returncode != 0:
        return {"error": (r.stdout + r.stderr)[-2000:]}
    return {"bin": str(out)}


def native(lang, binary, repeats):
    best_cpu, best_wall, rss, out = None, None, 0, None
    for _ in range(repeats):
        e = dict(os.environ)
        e.update(runtime_env(lang))
        t0 = time.monotonic()
        p = subprocess.Popen([binary] + runtime_args(lang), env=e,
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        out = p.stdout.read()
        _, status, ru = os.wait4(p.pid, 0)
        wall = time.monotonic() - t0
        p.returncode = os.waitstatus_to_exitcode(status)
        if p.returncode != 0:
            return {"error": "exit %d" % p.returncode}
        cpu = ru.ru_utime + ru.ru_stime
        best_cpu = cpu if best_cpu is None else min(best_cpu, cpu)
        best_wall = wall if best_wall is None else min(best_wall, wall)
        rss = max(rss, ru.ru_maxrss)
    return {"stdout": out.strip(), "cpu_s": round(best_cpu, 4), "wall_s": round(best_wall, 4),
            "rss_kib": rss}


def alloc(lang, binary):
    if lang == "medaka":
        r = run([binary + "_alloc"], env=runtime_env(lang))
        return {"alloc_bytes": int(float(r.stderr.strip().split()[-1]))}
    if lang == "ocaml":
        r = run([binary], env={"OCAMLRUNPARAM": "v=0x400"})
        st = dict(re.findall(r"^(\w+):\s+([\d.]+)$", r.stderr, re.M))
        words = float(st["minor_words"]) + float(st["major_words"]) - float(st["promoted_words"])
        return {"alloc_bytes": int(words * 8),
                "minor_collections": int(float(st["minor_collections"])),
                "major_collections": int(float(st["major_collections"])),
                "promoted_bytes": int(float(st["promoted_words"]) * 8)}
    r = run([binary, "+RTS", "-V0", "-s", "-RTS"])
    num = lambda pat: int(re.search(pat, r.stderr).group(1).replace(",", ""))
    return {"alloc_bytes": num(r"([\d,]+) bytes allocated in the heap"),
            "copied_bytes": num(r"([\d,]+) bytes copied during GC"),
            "max_residency_bytes": num(r"([\d,]+) bytes maximum residency")}


def callgrind(work, lang, name, binary):
    cdir = work / "callgrind"
    cdir.mkdir(parents=True, exist_ok=True)
    outf = cdir / ("%s.%s.out" % (name, lang))
    if outf.exists():
        outf.unlink()
    r = run(["valgrind", "--tool=callgrind", "--callgrind-out-file=" + str(outf), binary]
            + runtime_args(lang), env=runtime_env(lang))
    if r.returncode != 0:
        return {"error": r.stderr[-1500:]}
    total = None
    for line in outf.read_text(errors="replace").splitlines():
        if line.startswith("totals:"):
            total = int(line.split()[1])
    a = run(["callgrind_annotate", "--threshold=100", str(outf)])
    mm, top = 0, []
    for line in a.stdout.splitlines():
        m = re.match(r"\s*([\d,]+)\s+\(\s*[\d.]+%\)\s+(\S.*)$", line)
        if not m:
            continue
        ir = int(m.group(1).replace(",", ""))
        sym = m.group(2)
        if "PROGRAM TOTALS" in sym:
            continue
        fn = sym.split(":", 1)[-1].split(" [")[0]
        if MM[lang].search(fn):
            mm += ir
        if len(top) < 12:
            top.append([fn[:100], ir])
    return {"stdout": r.stdout.strip(), "ir": total, "mm_ir": mm, "top": top}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--only", default="")
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--repeats", type=int, default=5)
    ap.add_argument("--skip-callgrind", action="store_true")
    args = ap.parse_args()
    root, work = pathlib.Path(args.root), pathlib.Path(args.work)
    work.mkdir(parents=True, exist_ok=True)
    names = sorted(p.name[:-len(".mdk.txt")] for p in (HERE / "mdk").glob("*.mdk.txt"))
    if args.only:
        names = [n for n in names if n in args.only.split(",")]

    results = {n: {} for n in names}
    pairs = [(n, l) for n in names for l in LANGS]
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as ex:
        for (n, l), b in zip(pairs, ex.map(lambda p: build(root, work, p[1], p[0]), pairs)):
            if b is not None:
                results[n][l] = b
                if "error" in b:
                    print("BUILD FAILED", n, l, b["error"], file=sys.stderr)

    live = [(n, l) for n in names for l in results[n] if "bin" in results[n][l]]
    for n, l in live:  # native timing is serial: it is the noisy measurement
        r = results[n][l]
        r.update(native(l, r["bin"], args.repeats))
        r.update(alloc(l, r["bin"]))
    if not args.skip_callgrind:
        with concurrent.futures.ThreadPoolExecutor(args.jobs) as ex:
            cg = ex.map(lambda p: callgrind(work, p[1], p[0], results[p[0]][p[1]]["bin"]), live)
            for (n, l), c in zip(live, cg):
                if c.get("stdout") is not None and c["stdout"] != results[n][l].get("stdout"):
                    c["error"] = "callgrind stdout differs from native"
                c.pop("stdout", None)
                results[n][l].update(c)

    ok = True
    for n in names:
        outs = {l: results[n][l].get("stdout") for l in results[n]}
        agree = len(set(outs.values())) == 1 and None not in outs.values()
        results[n]["agree"] = agree
        ok = ok and agree
        if not agree:
            print("OUTPUT MISMATCH", n, outs, file=sys.stderr)
    for n in names:
        for l in LANGS:
            results[n].get(l, {}).pop("bin", None)
    target = HERE / ("results.json" if not args.only else "results.partial.json")
    target.write_text(json.dumps(results, indent=1, sort_keys=True) + "\n")
    print("wrote", target, "agree" if ok else "MISMATCH")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
