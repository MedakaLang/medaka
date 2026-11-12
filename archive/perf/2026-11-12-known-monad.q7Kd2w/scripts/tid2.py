import re, sys, collections
ll = sys.argv[1]
fns = sys.argv[2:]


def unhex(h):
    try:
        return bytes.fromhex(h).decode('utf-8', 'replace')
    except ValueError:
        return h


def dem(s):
    for _ in range(3):
        n = re.sub(r'(?<![0-9a-f])((?:[0-9a-f]{2}){3,})(?![0-9a-f])', lambda m: unhex(m.group(1)), s)
        if n == s:
            break
        s = n
    return s


cur = None
ok = False
out = collections.defaultdict(collections.Counter)
for line in open(ll, errors='replace'):
    if line.startswith('define '):
        m = re.search(r'@"?([^\s("]+)', line)
        cur = dem(m.group(1)) if m else None
        ok = bool(cur) and any(f in cur for f in fns)
    elif ok and line.startswith('  store i64 '):
        v = line.split()[2].rstrip(',')
        try:
            iv = int(v)
        except ValueError:
            continue
        if (1 << 32) <= iv < (1 << 45):
            out[cur][(iv >> 32, iv & 0xFFFFFFFF)] += 1
for f, c in out.items():
    print(f[-90:], dict(c))
