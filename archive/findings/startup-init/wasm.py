#!/usr/bin/env python3
import hashlib,json,os,subprocess,sys
from pathlib import Path

runner, wasm, emitter, dest = (Path(v).resolve() for v in sys.argv[1:5])
dest.mkdir(parents=True,exist_ok=False)
tools=[Path('/usr/bin/node'),Path('/usr/bin/perf'),Path('/usr/local/bin/wasm-tools')]
sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
env={k:v for k,v in os.environ.items() if not k.startswith('MEDAKA_') and not k.startswith('GC_') and k not in ('MDK_ARGS','NODE_OPTIONS','NODE_V8_COVERAGE')}
env.update({'PATH':'/usr/lib/llvm-21/bin:/usr/local/bin:/usr/bin:/bin'})
expected='usage: playground_main <compile|analyze|hover|complete> <runtime.mdk> <core.mdk> <entry.mdk> [root ... | line col]\n'
result={'runner':str(runner),'runner_sha256':sha(runner),'wasm':str(wasm),'wasm_sha256':sha(wasm),'wasm_bytes':wasm.stat().st_size,'emitter_sha256':sha(emitter),'tools':{str(p):sha(p) for p in tools},'node_version':subprocess.check_output(['/usr/bin/node','--version'],text=True).strip(),'wasm_tools_version':subprocess.check_output(['/usr/local/bin/wasm-tools','--version'],text=True).strip(),'cases':[]}
for i in range(5):
 stat=dest/f'sample-{i+1}.stat'; cmd=['setarch','-R','/usr/bin/perf','stat','-x,','-e','instructions:u,task-clock','-o',str(stat),'/usr/bin/node',str(runner),str(wasm)]
 p=subprocess.run(cmd,env=env,capture_output=True,text=True)
 (dest/f'sample-{i+1}.stdout').write_text(p.stdout); (dest/f'sample-{i+1}.stderr').write_text(p.stderr)
 if p.returncode!=0 or p.stdout!='' or p.stderr!=expected: raise RuntimeError(f'run {i+1}: rc={p.returncode} out={p.stdout!r} err={p.stderr!r}')
 rows=[s.split(',') for s in stat.read_text().splitlines() if not s.startswith('#')]; entries={row[2]:row[0] for row in rows if len(row)>2}
 if 'instructions:u' not in entries or not entries['instructions:u'].isdigit(): raise RuntimeError(f'bad perf data: {entries}')
 result['cases'].append({'instructions':int(entries['instructions:u']),'task_clock_ms':float(entries['task-clock']),'exit':p.returncode})
 print(f'{i+1}: {result["cases"][-1]}',flush=True)
if any(sha(p)!=digest for p,digest in ((Path(k),v) for k,v in result['tools'].items())): raise RuntimeError('tool changed while measuring')
result['minimum_instructions']=min(c['instructions'] for c in result['cases'])
(dest/'result.json').write_text(json.dumps(result,indent=2)+'\n')
