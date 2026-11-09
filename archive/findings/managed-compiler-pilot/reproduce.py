"""Replay the compiler-integrated managed-reference experiment.

Apply experiment.patch to bc63204fa8875efe90a82b93a5f1cb28098df229,
then run FORCE_EMITTER_REBUILD=1 make medaka twice in that worktree.
This driver neither edits compiler source nor switches branches.
Requires Linux x86-64, LLVM 21, Valgrind headers and Boehm development files.
"""
import argparse,hashlib,json,os,pathlib,platform,shutil,subprocess,sys

p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--root',type=pathlib.Path,required=True)
p.add_argument('--work',type=pathlib.Path,required=True)
p.add_argument('--llvm',type=pathlib.Path,default=pathlib.Path('/usr/lib/llvm-21/bin'))
p.add_argument('--emitter',type=pathlib.Path,help='reuse a probe built after both forced rebuilds')
args=p.parse_args()
if platform.system()!='Linux' or platform.machine()!='x86_64':
    p.error('the recorded stack walker is Linux x86-64 SysV only')
root,work,llvm=args.root.resolve(),args.work.resolve(),args.llvm.resolve()
work.mkdir(parents=True,exist_ok=True)
if any(work.iterdir()): p.error('--work must be empty')
here=pathlib.Path(__file__).resolve().parent
env=dict(os.environ,MANAGED_ROOT=str(root),MANAGED_WORK=str(work),MANAGED_LLVM=str(llvm),PYTHONDONTWRITEBYTECODE='1')
env.pop('MEDAKA_MANAGED_PILOT',None)
def run(command):
    result=subprocess.run(list(map(str,command)),env=env,cwd=root,capture_output=True,text=True,timeout=900)
    if result.returncode: raise RuntimeError(f'{command}: exit {result.returncode}\n{result.stdout}{result.stderr}')
    return result
run(['git','apply','--reverse','--check',here/'experiment.patch'])
versions={}
for tool in ['clang','opt','llc','llvm-objcopy','llvm-readobj']:
    versions[tool]=run([llvm/tool,'--version']).stdout
    if 'version 21.' not in versions[tool]: p.error(tool+' must be LLVM 21')
versions['valgrind']=run(['valgrind','--version']).stdout
if args.emitter:
    shutil.copy2(args.emitter.resolve(),work/'emitter')
else:
    build=run([root/'medaka','build','--allow-internal','-o',work/'emitter',root/'compiler/entries/llvm_emit_typed_main.mdk'])
    (work/'build.log').write_text(build.stdout+build.stderr)
for script in ['run.py','controls.py','bench.py']:
    print('running '+script,flush=True)
    result=run([sys.executable,here/script])
    (work/(script+'.log')).write_text(result.stdout+result.stderr)
manifest={'base':'bc63204fa8875efe90a82b93a5f1cb28098df229','versions':versions,
          'runtime_sha256':hashlib.sha256((root/'runtime/medaka_rt.c').read_bytes()).hexdigest(),
          'source_sha256':{f.name:hashlib.sha256(f.read_bytes()).hexdigest() for f in here.iterdir() if f.suffix in ['.py','.patch','.c']},
          'artifact_sha256':{f.name:hashlib.sha256(f.read_bytes()).hexdigest() for f in work.iterdir() if f.is_file()}}
(work/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
print('passed; evidence in '+str(work))
