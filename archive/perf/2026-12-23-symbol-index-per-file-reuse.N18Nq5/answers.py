"""Run one `medaka mcp` over a tree and write each answer's text to <out>/<n>.txt.
usage: arm.py <medaka> <tree> <calls.json> <out> ; a call is [tool, args], ["EDIT", path, text] or ["WRITE", path, text]."""
import json, subprocess, sys, os, resource, time
medaka, tree, calls, out = sys.argv[1], sys.argv[2], json.load(open(sys.argv[3])), sys.argv[4]
os.makedirs(out, exist_ok=True)
def lim(): resource.setrlimit(resource.RLIMIT_AS, (12 << 30, 12 << 30))
p = subprocess.Popen([medaka, "mcp"], cwd=tree, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1, preexec_fn=lim)
def rpc(m):
    p.stdin.write(json.dumps(m) + "\n"); p.stdin.flush()
    return json.loads(p.stdout.readline())
rpc({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "probe", "version": "0"}}})
slow = []
for n, c in enumerate(calls, 1):
    if c[0] == "EDIT":
        open(os.path.join(tree, c[1]), "a").write(c[2]); continue
    if c[0] == "WRITE":
        open(os.path.join(tree, c[1]), "w").write(c[2]); continue
    t = time.monotonic()
    r = rpc({"jsonrpc": "2.0", "id": n, "method": "tools/call", "params": {"name": c[0], "arguments": c[1]}})
    dt = time.monotonic() - t
    if dt > 0.5: slow.append((n, round(dt, 2)))
    res = r.get("result", r.get("error"))
    text = "\n".join(x.get("text", "") for x in res.get("content", []))
    open(f"{out}/{n:04d}.txt", "w").write(json.dumps(c[1]) + "\n" + str(res.get("isError")) + "\n" + text + "\n")
p.stdin.close(); p.wait()
print("calls", len(calls), "slow", slow)
