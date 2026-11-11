import re, sys, collections
# usage: callers.py cgfile calleeRegex   -> caller, calls, inclusive Ir
path = sys.argv[1]
pat = re.compile(sys.argv[2])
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
        pending = (cur, callee, n) if callee and pat.search(dec(callee)) else None
    elif pending is not None and line and (line[0].isdigit() or line[0] in "+-*"):
        parts = line.split()
        c, ce, n = pending
        key = (dec(c.split("'")[0])[:90], dec(ce.split("'")[0])[:70])
        rows[key][0] += n
        rows[key][1] += int(parts[1])
        pending = None
for (c, ce), (n, ir) in sorted(rows.items(), key=lambda kv: -kv[1][1])[:25]:
    print(f"{n:>9,} calls {ir:>14,} Ir  {c}  ->  {ce}")
