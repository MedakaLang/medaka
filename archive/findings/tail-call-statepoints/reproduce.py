"""Replay the Linux x86-64 LLVM 21 tail-call/statepoint evidence.

Requires LLVM 21, Valgrind with headers and Boehm development files.
No Medaka compiler patch or rebuild is required.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import resource
import shutil
import subprocess
import sys

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--root', type=Path, required=True)
parser.add_argument('--work', type=Path, required=True)
parser.add_argument('--llvm', type=Path, default=Path('/usr/lib/llvm-21/bin'))
args = parser.parse_args()
root, work, llvm = args.root.resolve(), args.work.resolve(), args.llvm.resolve()
here = Path(__file__).resolve().parent
if platform.system() != 'Linux' or platform.machine() != 'x86_64':
    parser.error('the bridge and stack walker require Linux x86-64')
expected = '3091ecfe2b0ee1820f7dc7718ad465d1f6fa59218e60550e4e1d79b8d6f102d9'
runtime = root / 'runtime/medaka_rt.c'
if hashlib.sha256(runtime.read_bytes()).hexdigest() != expected:
    parser.error('runtime differs from recorded base faa486a75511050b68fad434cd2713a4ac94d458')
work.mkdir(parents=True, exist_ok=True)
if any(work.iterdir()):
    parser.error('--work must be empty')
resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
env = dict(os.environ, TAIL_ROOT=str(root), TAIL_WORK=str(work),
           TAIL_LLVM=str(llvm), PYTHONDONTWRITEBYTECODE='1')


def run(command, check=True):
    result = subprocess.run(list(map(str, command)), capture_output=True, text=True,
                            env=env, timeout=900)
    if check and result.returncode:
        raise RuntimeError(f'{command}: {result.returncode}\n{result.stdout}{result.stderr}')
    return result


versions = {}
for tool in ['clang', 'opt', 'llc', 'llvm-link', 'llvm-objcopy', 'llvm-objdump', 'llvm-readobj']:
    versions[tool] = run([llvm / tool, '--version']).stdout
    if 'version 21.' not in versions[tool]:
        parser.error(tool + ' must be LLVM 21')
versions['valgrind'] = run(['valgrind', '--version']).stdout
for script in ['run.py', 'controls.py', 'bench.py']:
    print('running ' + script, flush=True)
    result = run([sys.executable, here / script])
    (work / (script + '.log')).write_text(result.stdout + result.stderr)

shutil.copy2(here / 'musttail.ll', work / 'musttail.ll')
run([llvm / 'opt', '-S', '-passes=default<O2>,verify', work / 'musttail.ll',
     '-o', work / 'musttail-ordinary.ll'])
run([llvm / 'llc', '-O2', '-filetype=obj', work / 'musttail-ordinary.ll',
     '-o', work / 'musttail-ordinary.o'])
assembly = run([llvm / 'llvm-objdump', '-d', work / 'musttail-ordinary.o']).stdout
(work / 'musttail-ordinary-assembly.txt').write_text(
    '\n'.join(line.rstrip() for line in assembly.splitlines()) + '\n')
result = run([llvm / 'opt', '-S', '-passes=default<O2>,rewrite-statepoints-for-gc,verify',
              work / 'musttail.ll', '-o', work / 'musttail-late.ll'], check=False)
assert result.returncode != 0 and 'cannot guarantee tail call due to mismatched varargs' in result.stderr
(work / 'musttail-rejection.txt').write_text('\n'.join(result.stderr.splitlines()[:3]) + '\n')

manifest = {
    'base': 'faa486a75511050b68fad434cd2713a4ac94d458',
    'runtime_sha256': expected,
    'versions': versions,
    'source_sha256': {f.name: hashlib.sha256(f.read_bytes()).hexdigest()
                      for f in here.iterdir() if f.suffix in ['.py', '.c', '.h', '.ll']},
    'inherited_sha256': {name: hashlib.sha256((root / 'archive/findings/gc-statepoints' / name).read_bytes()).hexdigest()
                         for name in ['copy.c', 'boehm.c', 'stackmap.c', 'bridge.S']},
    'artifact_sha256': {str(f.relative_to(work)): hashlib.sha256(f.read_bytes()).hexdigest()
                        for f in sorted(work.rglob('*')) if f.is_file()},
}
(work / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
print('passed; evidence in ' + str(work))
