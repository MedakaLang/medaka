import re, sys, collections
# usage: callees.py cgfile callerRegex [topN]
path = sys.argv[1]
pat = re.compile(sys.argv[2])
top = int(sys.argv[3]) if len(sys.argv) > 3 else 25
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


cur = callee = pending = None
rows = collections.defaultdict(lambda: [0, 0])
for line in open(path):
    line = line.rstrip("\n")
    if line.startswith("fn="):
        cur = nm(line[3:])
    elif line.startswith("cfn="):
        callee = nm(line[4:])
    elif line.startswith("calls="):
        n = int(line.split()[0][6:])
        pending = (callee, n) if cur and pat.search(dec(cur)) else None
    elif pending is not None and line and (line[0].isdigit() or line[0] in "+-*"):
        parts = line.split()
        key = dec(pending[0].split("'")[0])[:120]
        rows[key][0] += pending[1]
        rows[key][1] += int(parts[1])
        pending = None
for k, (n, ir) in sorted(rows.items(), key=lambda kv: -kv[1][1])[:top]:
    print(f"{n:>9,} calls {ir:>14,} Ir  {k}")
