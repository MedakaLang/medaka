"""Replay the bounded LLVM 21 generic-value representation experiment.

Requires Linux x86-64, LLVM 21, Valgrind headers and Boehm development files.
No compiler edits or rebuilds are involved: these are hand-authored LLVM probes.
"""
import argparse,hashlib,json,os,pathlib,platform,shutil,subprocess,sys
p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--root',type=pathlib.Path,required=True)
p.add_argument('--work',type=pathlib.Path,required=True)
p.add_argument('--llvm',type=pathlib.Path,default=pathlib.Path('/usr/lib/llvm-21/bin'))
args=p.parse_args()
if platform.system()!='Linux' or platform.machine()!='x86_64':
    p.error('the stack-walking and tagged-value ABI probe is Linux x86-64 only')
root,work,llvm=args.root.resolve(),args.work.resolve(),args.llvm.resolve()
runtime=root/'runtime/medaka_rt.c'
expected='3091ecfe2b0ee1820f7dc7718ad465d1f6fa59218e60550e4e1d79b8d6f102d9'
if hashlib.sha256(runtime.read_bytes()).hexdigest()!=expected:
    p.error('runtime differs from recorded base 262dc8f7470267e29b15a89fa8ffe763518e2844')
work.mkdir(parents=True,exist_ok=True)
if any(work.iterdir()):p.error('--work must be empty')
here=pathlib.Path(__file__).resolve().parent
env=dict(os.environ,GENERIC_ROOT=str(root),GENERIC_WORK=str(work),GENERIC_LLVM=str(llvm),PYTHONDONTWRITEBYTECODE='1')
def run(command):
    result=subprocess.run(list(map(str,command)),env=env,capture_output=True,text=True,timeout=600)
    if result.returncode:raise RuntimeError(f'{command}: exit {result.returncode}\n{result.stdout}{result.stderr}')
    return result
versions={}
for name in ['clang','opt','llc','llvm-link','llvm-objcopy','llvm-readobj','llvm-objdump']:
    versions[name]=run([llvm/name,'--version']).stdout
    if 'version 21.' not in versions[name]:p.error(name+' must be LLVM 21')
versions['valgrind']=run(['valgrind','--version']).stdout
for name in ['probe.ll','callee.ll']:shutil.copy2(here/name,work/name)
for script in ['run.py','controls.py','bench.py']:
    print('running '+script,flush=True)
    result=run([sys.executable,here/script])
    (work/(script+'.log')).write_text(result.stdout+result.stderr)
for mode in ['ordinary','late']:
    result=run([llvm/'llvm-objdump','-d','--disassemble-symbols=scalar,immediate,generic_id,scalar_id',work/f'inline-{mode}.o'])
    (work/(mode+'-assembly.txt')).write_text('\n'.join(l.rstrip() for l in result.stdout.splitlines())+'\n')
manifest={'base':'262dc8f7470267e29b15a89fa8ffe763518e2844','runtime_sha256':expected,'versions':versions,
          'source_sha256':{f.name:hashlib.sha256(f.read_bytes()).hexdigest() for f in here.iterdir() if f.suffix in ['.py','.ll']},
          'artifact_sha256':{f.name:hashlib.sha256(f.read_bytes()).hexdigest() for f in work.iterdir() if f.is_file()}}
(work/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
print('passed; evidence in '+str(work))
