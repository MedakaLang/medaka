# incl.py ANNOTATE_FILE TOTAL [name...]: inclusive cost of the named functions (exact suffix after the module prefix)
import re, sys
def unhex(m):
    try: return bytes.fromhex(m.group(0)).decode('utf-8','replace')
    except ValueError: return m.group(0)
def name(s):
    s=re.sub(r'(?:[0-9a-f]{2}){3,}', unhex, s); return re.sub(r'(?:[0-9a-f]{2}){3,}', unhex, s)
def load(f):
    rows={}
    for line in open(f, errors='replace'):
        m=re.match(r'\s*([\d,]+)\s+\(\s*[\d.]+%\)\s+\S*?:(.*?)(?: \[.*)?$', line)
        if m:
            n=name(m.group(2)).replace('mdk.user.','')
            if "'2" in n: continue
            rows[n]=max(rows.get(n,0), int(m.group(1).replace(',','')))
    return rows
if __name__=='__main__':
    r=load(sys.argv[1]); T=float(sys.argv[2]); div=float(sys.argv[3])
    for k in sys.argv[4:]:
        hits=[(v,n) for n,v in r.items() if n.endswith(k)]
        for v,n in sorted(hits, reverse=True)[:1]:
            print(f'{100*v/T:6.2f}%  {v/1e9:7.3f} G  {v/div/1e6:7.2f} M/module  {n[:80]}')
