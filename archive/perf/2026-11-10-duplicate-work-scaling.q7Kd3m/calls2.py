import re, sys, collections
# usage: calls.py cgfile [regex]
path = sys.argv[1]
pat = re.compile(sys.argv[2]) if len(sys.argv) > 2 else None
names = {}


def dec(s):
    def f(m):
        try:
            return bytes.fromhex(m.group(0)).decode()
        except Exception:
            return m.group(0)
    return re.sub(r'(?:[0-9a-f]{2}){6,}', f, s)


def nm(tok):
    m = re.match(r'\((\d+)\)(?: (.*))?$', tok)
    if m:
        if m.group(2):
            names[m.group(1)] = m.group(2)
        return names.get(m.group(1), tok)
    return tok


calls = collections.Counter()
incl = collections.Counter()
cur = None
callee = None
pending = None
for line in open(path):
    line = line.rstrip("\n")
    if line.startswith("fn="):
        cur = nm(line[3:])
    elif line.startswith("cfn="):
        callee = nm(line[4:])
    elif line.startswith("calls="):
        n = int(line.split()[0][6:])
        if cur is not None and callee is not None and cur.split("'")[0] == callee.split("'")[0]:
            pending = None
            continue
        calls[callee] += n
        pending = (callee, n)
    elif pending is not None and line and (line[0].isdigit() or line[0] in "+-*"):
        parts = line.split()
        if len(parts) >= 2:
            incl[pending[0]] += int(parts[1])
        pending = None
rows = sorted(calls.items(), key=lambda kv: -incl[kv[0]])
for k, n in rows:
    d = dec(k.split("'")[0])
    if pat and not pat.search(d):
        continue
    print(f"{n:>11,} calls {incl[k]:>15,} Ir  {incl[k]//max(n,1):>10,}/call  {d[:110]}")
