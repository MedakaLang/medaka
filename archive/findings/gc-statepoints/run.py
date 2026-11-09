import os, pathlib, subprocess, json, re, hashlib
d=pathlib.Path(os.environ["STATEPOINT_WORK"])
llvm=pathlib.Path(os.environ["STATEPOINT_LLVM"])
def run(args, **kw):
    p=subprocess.run(list(map(str,args)),capture_output=True,text=True,timeout=180,**kw)
    if p.returncode:
        raise RuntimeError(f'{args}: {p.returncode}\n{p.stdout}{p.stderr}')
    return p
source=(d/'probe.ll').read_text()
run([llvm/'clang','-O2','-Dmain=medaka_unused_main','-c',
     pathlib.Path(os.environ["STATEPOINT_ROOT"])/"runtime/medaka_rt.c",'-o',d/'medaka_rt.o'])
noinline='\n'.join(l.replace(' gc "', ' noinline gc "') if l.startswith('define ') and 'noinline' not in l else l for l in source.splitlines())+'\n'
(d/'probe-noinline.ll').write_text(noinline)
for variant,src in [('inline','probe.ll'),('noinline','probe-noinline.ll')]:
    for mode,passes in [('ordinary','default<O2>'),('late','default<O2>,rewrite-statepoints-for-gc'),('early','rewrite-statepoints-for-gc,default<O2>')]:
        name=f'{variant}-{mode}'
        run([llvm/'opt','-S','-passes='+passes+',verify',d/src,'-o',d/(name+'.ll')])
        run([llvm/'llc','-O2','-filetype=obj',d/(name+'.ll'),'-o',d/(name+'.o')])
        if mode != 'ordinary':
            run([llvm/'llvm-objcopy','--globalize-symbol=__LLVM_StackMaps',d/(name+'.o')])
            maps=run([llvm/'llvm-readobj','--stackmap',d/(name+'.o')])
            (d/(name+'.stackmaps')).write_text(maps.stdout)
        for runtime in (['boehm'] if mode=='ordinary' else ['boehm','copy']):
            files=[d/(name+'.o'),d/(runtime+'.c'),d/'bridge.S',d/'driver.c']
            if runtime=='copy': files.append(d/'stackmap.c')
            else: files.append(d/'medaka_rt.o')
            run([llvm/'clang','-O2','-Wall','-Wextra','-Werror','-no-pie',*files,'-lgc','-lm','-lpthread','-ldl','-o',d/(name+'-'+runtime)])
results=[]
stress=dict(os.environ,GC_PILOT_STRESS='1',GC_PILOT_PROTECT='1',GC_PILOT_HEAP='4096')
for mode in ['late','early','inline-late']:
    binary='inline-late-copy' if mode=='inline-late' else 'noinline-'+mode+'-copy'
    for case in ['kernel','live','graph','branch','reference']:
        p=run([d/binary,'1000',case],env=stress)
        expected=sum((2*(i%256)+2 if case=='kernel' else (i%256)+2 if case=='graph' else (i%256)+int(i%256>=128) if case=='branch' else i%256) for i in range(1000))
        assert p.stdout==str(expected)+'\n',(case,p.stdout,expected)
        if case!='kernel' or mode!='inline-late':
            assert int(re.search(r'roots=(\d+)',p.stderr)[1])>0,p.stderr
        results.append(dict(mode=mode,case=case,stdout=p.stdout,stats=p.stderr))
    p=subprocess.run([str(d/binary),'1','erased'],env=stress,text=True,capture_output=True,timeout=30)
    assert p.returncode!=0,('erased boundary did not fail',p.stdout)
    results.append(dict(mode=mode,case='erased',exit=p.returncode,stdout=p.stdout,stderr=p.stderr))
(d/'correctness.json').write_text(json.dumps(results,indent=2)+'\n')
print(json.dumps(results,indent=2),flush=True)
results=[]
env=dict(os.environ,GC_INITIAL_HEAP_SIZE='2147483648',GC_PILOT_HEAP='1048576')
for key in ['GC_PILOT_STRESS','GC_PILOT_PROTECT','GC_PRINT_STATS']:
    env.pop(key,None)
for name in ['inline-ordinary-boehm','inline-late-boehm','inline-late-copy','inline-early-boehm','noinline-ordinary-boehm','noinline-late-boehm','noinline-late-copy','noinline-early-boehm']:
    for n in [20000,200000]:
        output=d/f'{name}-{n}.callgrind'
        p=run(['valgrind','--tool=callgrind','--instr-atstart=no','--collect-atstart=no','--callgrind-out-file='+str(output),d/name,str(n)],env=env)
        expected=sum(2*(i%256)+2 for i in range(n))
        assert p.stdout==str(expected)+'\n'
        ir=int(re.search(r'^totals: (\d+)',output.read_text(),re.M)[1])
        assert ir>n
        stats_line=next(l for l in p.stderr.splitlines() if l.startswith('allocations='))
        stats={k:int(v) for k,v in re.findall(r'(\w+)=(\d+)',stats_line)}
        if name.startswith('inline-') and '-early-' not in name:
            assert stats['allocations']==0,stats
        else:
            assert stats['allocations']==7*n,stats
        (d/f'{name}-{n}.stderr').write_text(p.stderr)
        row=dict(arm=name,iterations=n,instructions=ir,checksum=expected,stats=stats,sha256=hashlib.sha256((d/name).read_bytes()).hexdigest())
        results.append(row)
        print(name,n,ir,flush=True)
(d/'benchmark.json').write_text(json.dumps(results,indent=2)+'\n')
