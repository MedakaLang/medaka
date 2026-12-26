# callees.py OUTFILE PATTERN [MIN%]: direct callees of the functions whose name contains PATTERN,
# with the inclusive cost of the calls, from a callgrind out file.
import re, sys
from collections import Counter
def unhex(m):
    try: return bytes.fromhex(m.group(0)).decode('utf-8','replace')
    except ValueError: return m.group(0)
def name(s):
    s=re.sub(r'(?:[0-9a-f]{2}){3,}', unhex, s); return re.sub(r'(?:[0-9a-f]{2}){3,}', unhex, s)
names={}
def res(tok):
    m=re.match(r'\((\d+)\)(?: (.*))?$', tok)
    if m:
        if m.group(2) is not None: names[m.group(1)]=name(m.group(2))
        return names.get(m.group(1), m.group(1))
    return name(tok)
pat=sys.argv[2]; minp=float(sys.argv[3]) if len(sys.argv)>3 else 0.3
cost=Counter(); calls=Counter(); selfc=0; cur=None; callee=None; take=False; total=0
for line in open(sys.argv[1], errors='replace'):
    if line.startswith('fn='): cur=res(line[3:].strip()); take=False; continue
    if line.startswith('cfn='): callee=res(line[4:].strip()); continue
    if line.startswith('calls='): take=True; ncalls=int(line[6:].split()[0]); continue
    if line.startswith('totals:') or line.startswith('summary:'): total=int(line.split()[1]); continue
    if line[:1].isdigit() or line[:1] in '+-*':
        p=line.split()
        if len(p)>=2 and cur and pat in cur:
            if take: cost[callee.replace("'2",'')]+=int(p[1]); calls[callee.replace("'2",'')]+=ncalls
            else: selfc+=int(p[1])
        take=False
print(f'total {total/1e9:.2f} G; self of *{pat}*: {100*selfc/total:.2f}%')
for k,v in cost.most_common(40):
    if 100*v/total<minp: break
    print(f'{100*v/total:6.2f}%  {calls[k]:>9} calls  {k.replace("mdk.user.","")[:100]}')
