import os,pathlib,subprocess,re,json,hashlib
d=pathlib.Path(os.environ["MANAGED_WORK"])
def run(args,**kw):
    p=subprocess.run(list(map(str,args)),capture_output=True,text=True,timeout=300,**kw)
    if p.returncode: raise RuntimeError(f'{args}: {p.returncode}\n{p.stdout}{p.stderr}')
    return p
env=dict(os.environ,GC_INITIAL_HEAP_SIZE='2147483648',GC_PILOT_HEAP='1048576')
for key in ['GC_PILOT_STRESS','GC_PILOT_PROTECT','GC_PRINT_STATS']:
    env.pop(key,None)
rows=[]
for fixture in ['bench','branch']:
    for arm in ['ordinary-inline-boehm','managed-inline-boehm','managed-inline-copy','ordinary-noinline-boehm','managed-noinline-boehm','managed-noinline-copy']:
        name=fixture+'-'+arm
        for n in [20000,200000]:
            path=d/f'{name}-{n}.callgrind'
            p=run(['valgrind','--tool=callgrind','--instr-atstart=no','--collect-atstart=no','--callgrind-out-file='+str(path),d/name,str(n)],env=env)
            expected=sum(2*(i%256)+2 if fixture=='bench' else (i%256)+int(i%256>=128)+3 for i in range(n))
            assert p.stdout==str(expected)+'\n'
            instructions=int(re.search(r'^totals: (\d+)',path.read_text(),re.M)[1])
            line=next(l for l in p.stderr.splitlines() if l.startswith('allocations='))
            stats={k:int(v) for k,v in re.findall(r'(\w+)=(\d+)',line)}
            allocations=(0 if 'inline-' in arm and 'noinline' not in arm else 7) if fixture=='bench' else (4 if 'noinline' in arm else 2)
            assert stats['allocations']==n*allocations,(name,stats)
            rows.append(dict(arm=name,iterations=n,instructions=instructions,stats=stats,checksum=expected,sha256=hashlib.sha256((d/name).read_bytes()).hexdigest()))
            (d/f'{name}-{n}.stderr').write_text(p.stderr)
            print(name,n,instructions,flush=True)
(d/'benchmark.json').write_text(json.dumps(rows,indent=2)+'\n')
for fixture,variant,expected in [('graph','noinline',146716),('branch','inline',128204)]:
    env.update(GC_PILOT_STRESS='1',GC_PILOT_PROTECT='1',GC_PILOT_HEAP='4096')
    log=d/f'{fixture}-memcheck.log'
    p=run(['valgrind','--tool=memcheck','--leak-check=full','--error-exitcode=91','--log-file='+str(log),d/f'{fixture}-managed-{variant}-copy','1000'],env=env)
    assert p.stdout==str(expected)+'\n'
    log.write_text('\n'.join(line.rstrip() for line in log.read_text().splitlines())+'\n')
