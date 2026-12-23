import json, subprocess, sys, os, time, resource
medaka, cwd = sys.argv[1], sys.argv[2]
calls = json.load(open(sys.argv[3]))
env = dict(os.environ)
prefix = sys.argv[4:]  # e.g. perf record ...
def lim(): resource.setrlimit(resource.RLIMIT_AS, (12<<30, 12<<30))
p = subprocess.Popen(prefix+[medaka,"mcp"], cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1, env=env, preexec_fn=lim)
tick = os.sysconf("SC_CLK_TCK")
def cpu():
    try:
        f = open(f"/proc/{p.pid}/stat").read().rsplit(")",1)[1].split()
        return (int(f[11])+int(f[12]))/tick
    except Exception: return float('nan')
def mem():
    try:
        d = dict(l.split(":",1) for l in open(f"/proc/{p.pid}/status"))
        return f"rss={int(d['VmRSS'].split()[0])//1024}MB peak={int(d['VmHWM'].split()[0])//1024}MB"
    except Exception: return ""
def rpc(m):
    p.stdin.write(json.dumps(m)+"\n"); p.stdin.flush()
    return json.loads(p.stdout.readline())
rpc({"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"probe","version":"0"}}})
for n,c in enumerate(calls,1):
    if c[0] == "SLEEP":
        time.sleep(c[1]); continue
    if c[0] == "EDIT":
        open(c[1],"a").write(c[2]); print("-- edited", c[1]); continue
    t0=time.monotonic(); c0=cpu()
    r = rpc({"jsonrpc":"2.0","id":n,"method":"tools/call","params":{"name":c[0],"arguments":c[1]}})
    t1=time.monotonic(); c1=cpu()
    res = r.get("result", r.get("error"))
    text = "\n".join(x.get("text","") for x in res.get("content",[]))
    print(f"wall={t1-t0:7.3f}s cpu={c1-c0:6.2f}s err={res.get('isError')} chars={len(text)} {mem()} {json.dumps(c[1])[:90]}")
    if os.environ.get("SHOW"): print(text[:int(os.environ["SHOW"])])
p.stdin.close(); p.wait()
