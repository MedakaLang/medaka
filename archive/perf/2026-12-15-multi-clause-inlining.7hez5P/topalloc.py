import re,sys
# usage: topalloc.py CALLERS_FILE FUNC [N] : callers of FUNC from callgrind_annotate --tree=caller, by call count, names decoded
path,func=sys.argv[1],sys.argv[2]; N=int(sys.argv[3]) if len(sys.argv)>3 else 40
lines=open(path).read().split('\n')
idx=[i for i,l in enumerate(lines) if re.search(r'\*\s+\?\?\?:'+re.escape(func)+r' ',l)][0]
rows=[]
i=idx-1
while i>=0 and lines[i].strip():
    m=re.search(r'<\s+\?\?\?:(\S+) \(([\d,]+)x\)',lines[i])
    if m: rows.append((int(m.group(2).replace(',','')),m.group(1)))
    i-=1
def dec(h):
    try: return bytes.fromhex(h).decode()
    except Exception: return h
def decode(name):
    out=[]
    for part in re.split(r'(\.)',name):
        if re.fullmatch(r'[0-9a-f]{8,}',part) and len(part)%2==0:
            d=dec(part)
            if re.fullmatch(r'[0-9a-f]+',d) and len(d)%2==0: d=dec(d)
            out.append(d)
        else: out.append(part)
    return ''.join(out)
tot=sum(r[0] for r in rows)
print('total calls',tot)
for n,name in sorted(rows,reverse=True)[:N]:
    print(f'{n:>10} {100*n/tot:5.1f}% {decode(name)[:110]}')
