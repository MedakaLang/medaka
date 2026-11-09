"""Replay the LLVM 21 managed-reference ABI experiment; no compiler edits.

This deliberately bounded native probe requires Linux x86-64 SysV, Clang/LLVM
21, Valgrind with its headers, and Boehm development files. Other platforms
are rejected explicitly; this is not a portable production stack walker.
"""
import argparse,hashlib,json,os,pathlib,platform,shutil,subprocess,sys

p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--root',type=pathlib.Path,required=True)
p.add_argument('--work',type=pathlib.Path,required=True)
p.add_argument('--llvm',type=pathlib.Path,default=pathlib.Path('/usr/lib/llvm-21/bin'))
args=p.parse_args()
if platform.system()!='Linux' or platform.machine()!='x86_64':
    p.error('the recorded stack-walking ABI is Linux x86-64 SysV only')
root,work,llvm=args.root.resolve(),args.work.resolve(),args.llvm.resolve()
runtime=root/'runtime/medaka_rt.c'
runtime_hash='3091ecfe2b0ee1820f7dc7718ad465d1f6fa59218e60550e4e1d79b8d6f102d9'
if hashlib.sha256(runtime.read_bytes()).hexdigest()!=runtime_hash:
    p.error('Boehm runtime differs from the recorded base; use d9b163c050df141e2c944e89d94a946293553df1')
work.mkdir(parents=True,exist_ok=True)
if any(work.iterdir()): p.error('--work must be empty')
here=pathlib.Path(__file__).resolve().parent
env=dict(os.environ,STATEPOINT_ROOT=str(root),STATEPOINT_WORK=str(work),STATEPOINT_LLVM=str(llvm),PYTHONDONTWRITEBYTECODE='1')
def run(command,extra_env=None):
    r=subprocess.run(list(map(str,command)),env=dict(env,**(extra_env or {})),capture_output=True,text=True,timeout=600)
    if r.returncode: raise RuntimeError(f'{command}: exit {r.returncode}\n{r.stdout}{r.stderr}')
    return r
versions={}
for tool in ['clang','opt','llc','llvm-objcopy','llvm-readobj']:
    versions[tool]=run([llvm/tool,'--version']).stdout
    if 'version 21.' not in versions[tool]: p.error(tool+' must be LLVM 21')
versions['valgrind']=run(['valgrind','--version']).stdout
for name in ['probe.ll','bridge.S','stackmap.c','copy.c','boehm.c','driver.c']:
    shutil.copy2(here/name,work/name)
for script in ['run.py','controls.py']:
    print('running '+script,flush=True)
    result=run([sys.executable,here/script])
    (work/(script+'.log')).write_text(result.stdout+result.stderr)
stress={'GC_PILOT_STRESS':'1','GC_PILOT_PROTECT':'1','GC_PILOT_HEAP':'4096'}
result=run(['valgrind','--tool=memcheck','--error-exitcode=91','--log-file='+str(work/'memcheck.log'),work/'inline-late-copy','1000','graph'],stress)
assert result.stdout=='126716\n',result.stdout
memcheck=work/'memcheck.log'
memcheck.write_text('\n'.join(line.rstrip() for line in memcheck.read_text().splitlines())+'\n')
ordinary=run([work/'noinline-late-boehm','1000','erased'],{'GC_INITIAL_HEAP_SIZE':'2147483648'})
assert ordinary.stdout=='124716\n',ordinary.stdout
(work/'erased-nonmoving-control.json').write_text(json.dumps({'exit':0,'stdout':ordinary.stdout,'stderr':ordinary.stderr},indent=2)+'\n')
boehm=run([work/'noinline-ordinary-boehm','200000'],{'GC_INITIAL_HEAP_SIZE':'2147483648','GC_PRINT_STATS':'1'})
assert boehm.stdout=='51387712\n'
(work/'boehm-control.log').write_text(boehm.stderr)
metrics=[]
for mode in ['ordinary','early','late']:
    stem='noinline-'+mode
    row={'mode':mode,'ir_bytes':(work/(stem+'.ll')).stat().st_size,'object_bytes':(work/(stem+'.o')).stat().st_size}
    if mode!='ordinary':
        section=work/(stem+'.stackmap-bytes')
        run([llvm/'llvm-objcopy','--dump-section=.llvm_stackmaps='+str(section),work/(stem+'.o')])
        row['stackmap_bytes']=section.stat().st_size
    metrics.append(row)
(work/'code-size.json').write_text(json.dumps(metrics,indent=2)+'\n')
manifest={'base':'d9b163c050df141e2c944e89d94a946293553df1','runtime_sha256':runtime_hash,'versions':versions,
          'source_sha256':{f.name:hashlib.sha256(f.read_bytes()).hexdigest() for f in here.iterdir() if f.suffix in ['.ll','.c','.S','.py']},
          'artifact_sha256':{f.name:hashlib.sha256(f.read_bytes()).hexdigest() for f in work.iterdir() if f.is_file()}}
(work/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
print('passed; evidence in '+str(work))
