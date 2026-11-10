import os,pathlib,subprocess,re,json,hashlib
d=pathlib.Path(os.environ["GENERIC_WORK"])
def run(args,**kw):
    p=subprocess.run(list(map(str,args)),capture_output=True,text=True,timeout=180,**kw)
    if p.returncode: raise RuntimeError(f'{args}: exit {p.returncode}\n{p.stdout}{p.stderr}')
    return p
env=dict(os.environ,GC_INITIAL_HEAP_SIZE='2147483648')
for k in ['GC_PILOT_STRESS','GC_PILOT_PROTECT']:env.pop(k,None)
rows=[]
for variant in ['inline','noinline']:
    for mode in ['ordinary','late']:
        arm=variant+'-'+mode+'-boehm'
        for case in ['scalar','immediate','mixed','field','eliminate']:
            for n in [20000,200000]:
                path=d/f'{arm}-{case}-{n}.callgrind'
                p=run(['valgrind','--tool=callgrind','--instr-atstart=no','--collect-atstart=no','--callgrind-out-file='+str(path),d/arm,str(n),case],env=env)
                assert int(p.stdout)==sum(2*(i%256)+1 for i in range(n))
                ir=int(re.search(r'^totals: (\d+)',path.read_text(),re.M)[1])
                allocations=int(re.search(r'allocations=(\d+)',p.stderr)[1])
                rows.append(dict(arm=arm,case=case,iterations=n,instructions=ir,allocations=allocations,sha256=hashlib.sha256((d/arm).read_bytes()).hexdigest()))
                print(arm,case,n,ir,allocations,flush=True)
(d/'benchmark.json').write_text(json.dumps(rows,indent=2)+'\n')
env.update(GC_PILOT_STRESS='1',GC_PILOT_PROTECT='1',GC_PILOT_HEAP='4096')
for case in ['immediate','field']:
    path=d/(case+'-memcheck.log')
    run(['valgrind','--tool=memcheck','--leak-check=full','--error-exitcode=91','--log-file='+str(path),d/'inline-late-copy','1000',case,'edge'],env=env)
    path.write_text('\n'.join(l.rstrip() for l in path.read_text().splitlines())+'\n')
