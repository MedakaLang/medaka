import re, sys
for line in sys.stdin:
    m = re.match(r'\s*([\d,]+) \(\s*([\d.]+)%\)\s+\S*?:(\S+)', line)
    if not m:
        continue
    n = m.group(3).split("'")[0]

    def dec(mm):
        h = mm.group(0)
        try:
            return bytes.fromhex(h).decode()
        except Exception:
            return h
    n = re.sub(r'(?:[0-9a-f]{2}){6,}', dec, n)
    print(m.group(1).rjust(14), m.group(2).rjust(6), n[:150])
