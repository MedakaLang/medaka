#!/usr/bin/env python3
import hashlib, json, os, re, subprocess, sys
from pathlib import Path

medaka, fixture, dest = (Path(v).resolve() for v in sys.argv[1:4])
dest.mkdir(parents=True, exist_ok=False)
env = {k:v for k,v in os.environ.items() if not k.startswith('MEDAKA_') and not k.startswith('GC_')}
env.update({'PATH':'/usr/lib/llvm-21/bin:/usr/bin:/bin', 'MEDAKA_ROOT':str(medaka.parent), 'MEDAKA_STRICT':'1', 'GC_MARKERS':'1'})
sha=lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
result={'medaka':str(medaka),'medaka_sha256':sha(medaka),'emitter_sha256':sha(medaka.parent/'medaka_emitter'),'fixture':str(fixture),'fixture_sha256':sha(fixture),'environment':{k:env[k] for k in ('PATH','MEDAKA_ROOT','MEDAKA_STRICT','GC_MARKERS')},'cases':{}}
for heap in ('default','fixed'):
    e=dict(env)
    if heap=='fixed': e['GC_INITIAL_HEAP_SIZE']='2147483648'
    for case,args in (('version',['--version']),('hello',['run',str(fixture)])):
        name=f'{case}-{heap}'; raw=dest/f'{name}.callgrind'; out=dest/f'{name}.stdout'; err=dest/f'{name}.stderr'
        p=subprocess.run(['valgrind','--tool=callgrind','--quiet',f'--callgrind-out-file={raw}',str(medaka),*args],env=e,capture_output=True,text=True)
        out.write_text(p.stdout); err.write_text(p.stderr)
        if p.returncode!=0 or p.stderr or (case=='hello' and p.stdout!='hello, medaka\n') or (case=='version' and not p.stdout.startswith('medaka ')):
            raise RuntimeError(f'{name} rc={p.returncode} stdout={p.stdout!r} stderr={p.stderr!r}')
        m=re.search(r'^summary: (\d+)$',raw.read_text(),re.M)
        if not m: raise RuntimeError(f'{name}: no Callgrind summary')
        for mode in ('yes','no'):
            a=subprocess.run(['callgrind_annotate',f'--inclusive={mode}','--threshold=100',str(raw)],env=e,capture_output=True,text=True,check=True)
            (dest/f'{name}.{"inclusive" if mode=="yes" else "exclusive"}').write_text(a.stdout)
        result['cases'][name]={'instructions':int(m[1]),'stdout':p.stdout,'stderr':p.stderr,'exit':p.returncode,'profile_sha256':sha(raw)}
        print(name,result['cases'][name]['instructions'],flush=True)
(dest/'result.json').write_text(json.dumps(result,indent=2)+'\n')
