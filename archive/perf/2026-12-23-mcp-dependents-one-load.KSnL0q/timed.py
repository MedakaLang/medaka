import json, subprocess, sys, os, time, resource
medaka, cwd = sys.argv[1], sys.argv[2]
calls = json.loads(open(sys.argv[3]).read())
def lim(): resource.setrlimit(resource.RLIMIT_AS, (14<<30, 14<<30))
env=dict(os.environ, MEDAKA_MCP_STRUCTURED="1")
p = subprocess.Popen([medaka,"mcp"], cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1, preexec_fn=lim, env=env)
def rpc(m):
    p.stdin.write(json.dumps(m)+"\n"); p.stdin.flush()
    return json.loads(p.stdout.readline())
rpc({"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"probe","version":"0"}}})
for n,c in enumerate(calls,1):
    t0=time.monotonic()
    r = rpc({"jsonrpc":"2.0","id":n,"method":"tools/call","params":{"name":c[0],"arguments":c[1]}})
    res = r.get("result", r.get("error"))
    ru = resource.getrusage(resource.RUSAGE_CHILDREN)
    print(f"== {c[0]} wall={time.monotonic()-t0:7.1f}s", flush=True)
    text = "\n".join(x.get("text","") for x in res.get("content",[])) if isinstance(res,dict) else str(res)
    for line in text.split("\n")[:int(os.environ.get("SHOW","12"))]:
        print("  |", line[:400])
    sc = res.get("structuredContent") or {}
    for pr in sc.get("projects", []):
        print("  ", {k:(v if not isinstance(v,list) else len(v)) for k,v in pr.items() if k!="files"})
p.stdin.close(); p.wait()
ru = resource.getrusage(resource.RUSAGE_CHILDREN)
print(f"cpu={ru.ru_utime+ru.ru_stime:.1f}s maxrss={ru.ru_maxrss/1e6:.2f}GB")
