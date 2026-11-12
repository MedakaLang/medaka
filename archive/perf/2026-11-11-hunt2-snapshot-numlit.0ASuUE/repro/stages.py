import subprocess, sys, os, re
W = "/root/medaka/.claude/worktrees/jaunty-wobbling-peach"
B = "/var/tmp/medaka-scratch/b"
env = dict(os.environ, MEDAKA_PERF="1", GC_INITIAL_HEAP_SIZE="2147483648")
def prof(path):
    out = subprocess.run([f"{W}/test/bin/profile_main", f"{W}/stdlib/runtime.mdk", f"{W}/stdlib/core.mdk", path],
                         capture_output=True, text=True, env=env, timeout=600)
    res = {}
    for l in (out.stdout + out.stderr).splitlines():
        m = re.match(r"\[perf\] (\S+)\t([\d.e-]+)s\t([\d.]+)MB", l)
        if m: res[m.group(1)] = (float(m.group(2)), float(m.group(3)))
    return res
for d in sys.argv[1:]:
    a = prof(f"{B}/{d}_1/m.mdk"); b = prof(f"{B}/{d}_4/m.mdk")
    for st in a:
        if st in b and b[st][1] > 40:
            ra = b[st][1] / max(a[st][1], 0.5)
            rt = b[st][0] / max(a[st][0], 0.002)
            flag = "  <<<" if ra > 5.0 or rt > 7 else ""
            print(f"{d:14s} {st:14s} alloc {a[st][1]:8.1f} -> {b[st][1]:8.1f}MB x{ra:4.1f}   time {a[st][0]:.3f} -> {b[st][0]:.3f}s x{rt:4.1f}{flag}")
