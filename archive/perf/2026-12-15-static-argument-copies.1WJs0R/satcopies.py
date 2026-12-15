import re,sys,collections
# satcopies.py CORE_DUMP : copies the static-argument pass made, by function, with node counts.
text=open(sys.argv[1]).read()
names=re.findall(r'\(CBind "\$static\$[0-9a-f]{16}\$([^"]*)"',text)
c=collections.Counter(names)
print('copies',len(names),'distinct functions',len(c))
def dec(n):
    m=re.match(r'm([0-9a-f]+)__(.*)',n)
    if m:
        try: return bytes.fromhex(m.group(1)).decode()+'.'+m.group(2)
        except Exception: pass
    return n
for n,k in c.most_common(40): print(f'{k:4} {dec(n)}')
