"""Fresh-process wall-clock bench. usage: bench.py N -- cmd args...   (repeat `-- cmd` for more arms)
Prints min/median ms per arm; arms are interleaved. Optional env BENCH_CPU pins with taskset."""
import os, subprocess, sys, time, statistics

argv = sys.argv[1:]
n = int(argv[0])
arms, cur = [], None
for a in argv[1:]:
    if a == "--":
        cur = []
        arms.append(cur)
    else:
        cur.append(a)
cpu = os.environ.get("BENCH_CPU")
pre = ["taskset", "-c", cpu] if cpu else []
times = [[] for _ in arms]
outs = [None] * len(arms)
for i, arm in enumerate(arms):  # warmup
    r = subprocess.run(pre + arm, capture_output=True)
    outs[i] = (r.returncode, r.stdout[-200:], r.stderr[-300:])
for _ in range(n):
    for i, arm in enumerate(arms):
        t = time.perf_counter()
        subprocess.run(pre + arm, capture_output=True)
        times[i].append((time.perf_counter() - t) * 1000)
for i, arm in enumerate(arms):
    rc, so, se = outs[i]
    label = " ".join(os.path.basename(x) for x in arm)[:70]
    print(f"min {min(times[i]):8.1f}  med {statistics.median(times[i]):8.1f} ms  rc={rc} out={so!r} err={se[:120]!r}  :: {label}")
