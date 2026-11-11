#!/usr/bin/env python3
"""tuplesites.py IR.ll CALLGRIND HEADER[,HEADER...] : classify allocation sites of the given
header(s) by what happens to the cell in its function (returned / only read / passed on), and weight
each function's sites by its allocation calls in the profile (the function's calls split evenly
over its allocation sites: an estimate, not a count)."""
import collections
import re
import subprocess
import sys


def demangle(sym):
    def unhex(h):
        try:
            return bytes.fromhex(h).decode("utf-8", "replace")
        except ValueError:
            return h
    out = sym
    for _ in range(3):
        new = re.sub(r"(?<![0-9a-f])((?:[0-9a-f]{2}){3,})(?![0-9a-f])", lambda m: unhex(m.group(1)), out)
        if new == out:
            break
        out = new
    return out


def profile_calls(path):
    out = subprocess.run(["callgrind_annotate", "--tree=caller", "--inclusive=yes", "--threshold=100", path],
                         capture_output=True, text=True).stdout
    calls = collections.Counter()
    pending = []
    for line in out.splitlines():
        m = re.match(r"\s*([\d,]+)\s+\(\s*[\d.]+%\)\s+([<*>])\s+(\S.*)$", line)
        if not m:
            pending = []
            continue
        kind, rest = m.group(2), m.group(3)
        fn = rest.split(":", 1)[-1].split(" [")[0]
        if kind == "<":
            pending.append(fn)
        elif kind == "*":
            if re.sub(r"'\d+$", "", fn) == "mdk_alloc":
                for c in pending:
                    k = re.search(r" \(([\d,]+)x\)$", c)
                    c2 = re.sub(r"'\d+$", "", re.sub(r" \(([\d,]+)x\)$", "", c))
                    calls[c2] += int(k.group(1).replace(",", "")) if k else 0
            pending = []
        else:
            pending = []
    return calls


headers = set(sys.argv[3].split(","))
calls = profile_calls(sys.argv[2])
alloc_re = re.compile(r"^\s+(%\S+) = (?:notail |tail |musttail )?call ptr @mdk_alloc\(i64 (\d+)\)")
static = collections.Counter()
dyn = collections.Counter()
top = collections.Counter()
body, name = [], None


def finish():
    if name is None:
        return
    sites = []
    nalloc = 0
    for i, l in enumerate(body):
        m = alloc_re.match(l)
        if not m:
            continue
        nalloc += 1
        p = m.group(1)
        if i + 1 < len(body) and re.match(r"^\s+store i64 (\S+), ptr %s$" % re.escape(p), body[i + 1]) \
                and body[i + 1].split()[2].rstrip(",") in headers:
            w = None
            for l2 in body[i + 2:i + 40]:
                k = re.match(r"^\s+(%\S+) = ptrtoint ptr " + re.escape(p) + " to i64$", l2)
                if k:
                    w = k.group(1)
                    break
            sites.append(w)
    if not sites:
        return
    per = calls.get(name, 0) / nalloc
    for w in sites:
        kind = "unknown"
        if w:
            pat = re.compile(re.escape(w) + r"(?![\w.])")
            uses = [l for l in body if pat.search(l) and not l.lstrip().startswith(w + " =")]
            if any(l.lstrip().startswith("ret ") for l in uses) or any(
                    re.match(r"^\s+store i64 " + re.escape(w) + r", ptr %t0$", l) for l in uses):
                kind = "returned"
            elif uses and all("inttoptr" in l for l in uses):
                kind = "only read here"
            elif any("call" in l for l in uses):
                kind = "passed to a call"
            elif any(l.lstrip().startswith("store ") for l in uses):
                kind = "stored in another cell"
            else:
                kind = "other (phi/branch result)"
        static[kind] += 1
        dyn[kind] += per
        top[(kind, demangle(name))] += per


for line in open(sys.argv[1], errors="replace"):
    if line.startswith("define "):
        m = re.search(r"@\"?([^\s(\"]+)", line)
        name, body = (m.group(1) if m else None), []
    elif name is not None:
        if line.startswith("}"):
            finish()
            name = None
        else:
            body.append(line.rstrip("\n"))
tot = sum(dyn.values())
print("sites %d, estimated dynamic cells %.0f (profile has %d allocation calls)" % (
    sum(static.values()), tot, sum(calls.values())))
for k, c in static.most_common():
    print("%6d sites  %5.1f%% of estimated dynamic  %s" % (c, 100 * dyn[k] / max(tot, 1), k))
print("-- top functions")
for (k, n), c in top.most_common(30):
    print("%8.0f  %-22s %s" % (c, k, n[-70:]))
