import json, subprocess, sys, os, time, resource
medaka, cwd = sys.argv[1], sys.argv[2]
calls = json.loads(open(sys.argv[3]).read())
def lim(): resource.setrlimit(resource.RLIMIT_AS, (14<<30, 14<<30))
env=dict(os.environ)
p = subprocess.Popen([medaka,"mcp"], cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(os.environ.get("ERR","/dev/null"),"w"), text=True, bufsize=1, preexec_fn=lim, env=env)
def rpc(m):
    p.stdin.write(json.dumps(m)+"\n"); p.stdin.flush()
    return json.loads(p.stdout.readline())
rpc({"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"probe","version":"0"}}})
def cpu():
    try:
        f=open(f"/proc/{p.pid}/stat").read().split(); return (int(f[13])+int(f[14]))/100
    except Exception: return 0
for n,c in enumerate(calls,1):
    if c[0]=="!sh":
        subprocess.run(c[1], shell=True, cwd=cwd, check=True, env=dict(os.environ, PROBE_PID=str(p.pid))); print("-- sh:", c[1][:120]); continue
    t0=time.monotonic(); c0=cpu()
    r = rpc({"jsonrpc":"2.0","id":n,"method":"tools/call","params":{"name":c[0],"arguments":c[1]}})
    res = r.get("result", r.get("error"))
    print(f"== {c[0]} {json.dumps(c[1])[:90]} wall={time.monotonic()-t0:6.1f}s cpu={cpu()-c0:6.1f}s", flush=True)
    text = "\n".join(x.get("text","") for x in res.get("content",[])) if isinstance(res,dict) else str(res)
    for line in text.split("\n")[:int(os.environ.get("SHOW","3"))]:
        print("  |", line[:300])
p.stdin.close(); p.wait()
