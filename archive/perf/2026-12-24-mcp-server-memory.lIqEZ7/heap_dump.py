"""Start `medaka mcp`, make some calls, let it sit idle, and dump its heap.

usage: python3 heap_dump.py <medaka> <project directory> <calls.json> <out prefix>

calls.json is a list of [tool, arguments].  The collector's dump goes to
<out prefix>.gclog (GC_LOG_FILE), since its default is the server's standard
output, which is the protocol's channel.  Needs gdb and leave to trace the child.
"""
import json
import os
import subprocess
import sys
import time

medaka, cwd, calls_file, out = sys.argv[1:5]
server = subprocess.Popen(
    [medaka, "mcp"],
    cwd=cwd,
    env=dict(os.environ, GC_LOG_FILE=out + ".gclog"),
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=open(out + ".stderr", "w"),
    text=True,
)


def send(message):
    server.stdin.write(json.dumps(message) + "\n")
    server.stdin.flush()


def resident():
    for line in open(f"/proc/{server.pid}/status"):
        if line.startswith(("VmRSS", "VmHWM")):
            yield line.split()[0] + " " + line.split()[1] + " kB"


send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
    "protocolVersion": "2025-06-18", "capabilities": {},
    "clientInfo": {"name": "heap_dump", "version": "0"}}})
server.stdout.readline()
send({"jsonrpc": "2.0", "method": "notifications/initialized"})
for number, (tool, arguments) in enumerate(json.load(open(calls_file))):
    started = time.time()
    send({"jsonrpc": "2.0", "id": 10 + number, "method": "tools/call",
          "params": {"name": tool, "arguments": arguments}})
    server.stdout.readline()
    print(f"{tool} {json.dumps(arguments)[:60]}: {time.time() - started:.1f} s,", ", ".join(resident()))
# The server gives memory back once a second passes without a request.
time.sleep(8)
print("after 8 s idle:", ", ".join(resident()))
subprocess.run(
    ["gdb", "-p", str(server.pid), "-batch", "-ex", "call (void)GC_dump()"],
    capture_output=True, text=True, timeout=120)
server.stdin.close()
server.wait(timeout=20)
