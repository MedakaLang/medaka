"""allocsites.py CGFILE BINARY : how many dynamic allocation calls follow another
allocation call in straight-line code (same basic block, no other call between).

CGFILE is a callgrind profile taken with --dump-instr=yes on BINARY (non-relocated
addresses match objdump's, as for this PIE whose text callgrind reports unbiased).
"""
import re, subprocess, sys
from collections import defaultdict

cg, binary = sys.argv[1], sys.argv[2]
ALLOC = {'mdk_alloc', 'mdk_alloc_atomic'}

names = {}
def nm(tok):
    m = re.match(r'\((\d+)\)(?: (.*))?', tok)
    if not m:
        return tok
    i, n = m.group(1), m.group(2)
    if n:
        names[i] = n
    return names.get(i, i)

site = defaultdict(int)      # call-site address -> calls into an allocator
pos = 0
cfn = None
pending = None
for line in open(cg, errors='replace'):
    line = line.rstrip('\n')
    if not line:
        continue
    c = line[0]
    if line.startswith('fn='):
        cfn = None
        continue
    if line.startswith('cfn='):
        cfn = nm(line[4:])
        continue
    if line.startswith('calls='):
        pending = int(line[6:].split()[0]) if cfn in ALLOC else 0
        continue
    if c in '0123456789+-*':
        tok = line.split()[0]
        if tok.startswith('0x'):
            pos = int(tok, 16)
        elif tok[0] == '+':
            pos += int(tok[1:], 16) if tok[1:].startswith('0x') else int(tok[1:])
        elif tok[0] == '-':
            pos -= int(tok[1:], 16) if tok[1:].startswith('0x') else int(tok[1:])
        if pending is not None:
            if pending:
                site[pos] += pending
            pending = None
        continue
    if not line.startswith(('ob=', 'fl=', 'fi=', 'fe=', 'cob=', 'cfi=', 'cfl=')):
        pending = None

total = sum(site.values())
print('allocation calls', total, 'sites hit', len(site))

# straight-line scan of the disassembly
dis = subprocess.run(['objdump', '-d', '--no-show-raw-insn', binary],
                     capture_output=True, text=True).stdout
insn = re.compile(r'^\s+([0-9a-f]+):\s+(\S+)\s*(.*)$')
func = re.compile(r'^([0-9a-f]+) <(.*)>:$')
alloc_addr = set()
for l in dis.splitlines():
    m = func.match(l)
    if m and m.group(2) in ALLOC:
        alloc_addr.add(int(m.group(1), 16))

combinable = 0
by_fn = defaultdict(lambda: [0, 0])
cur = None
body = []

def flush(fname, body):
    global combinable
    if not body:
        return
    targets = set()
    for a, op, args in body:
        if op.startswith('j'):
            t = re.match(r'([0-9a-f]+)', args)
            if t:
                targets.add(int(t.group(1), 16))
    prev_alloc = False
    for a, op, args in body:
        if a in targets:
            prev_alloc = False
        if op.startswith('call'):
            t = re.match(r'([0-9a-f]+)', args)
            is_alloc = bool(t) and int(t.group(1), 16) in alloc_addr
            n = site.get(a, 0)
            if is_alloc:
                by_fn[fname][0] += n
                if prev_alloc:
                    combinable += n
                    by_fn[fname][1] += n
            prev_alloc = is_alloc
        elif op.startswith('j') or op.startswith('ret') or op == 'ud2':
            prev_alloc = False

for l in dis.splitlines():
    m = func.match(l)
    if m:
        flush(cur, body)
        cur, body = m.group(2), []
        continue
    m = insn.match(l)
    if m:
        body.append((int(m.group(1), 16), m.group(2), m.group(3)))
flush(cur, body)

print('combinable with the previous allocation', combinable,
      '%.1f%%' % (100.0 * combinable / max(total, 1)))
dec = lambda s: re.sub(r'(?:[0-9a-f]{2}){6,}',
                       lambda m: bytes.fromhex(m.group(0)).decode('utf8', 'replace'), s or '')
for f, (a, c) in sorted(by_fn.items(), key=lambda x: -x[1][1])[:25]:
    print(f'{c:>9} of {a:>9}  {dec(dec(f))[:100]}')
