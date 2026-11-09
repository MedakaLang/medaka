"""Replay the archived experiment in an explicitly prepared worktree.

Apply experiment.patch at 1365f981bb12488ace6a62dd7659a8cb5f0390e6 first,
then perform the two forced emitter rebuilds described in PERF-RESULTS.md.
This script never applies patches, changes branches, or edits compiler source.
Requires Clang 21, Boehm development files, and Valgrind with development headers.
"""
import argparse
import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import sys

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('--root', required=True, type=pathlib.Path)
p.add_argument('--work', required=True, type=pathlib.Path)
p.add_argument('--emitter', type=pathlib.Path, help='reuse an already rebuilt typed probe')
args = p.parse_args()
root, work = args.root.resolve(), args.work.resolve()
here = pathlib.Path(__file__).resolve().parent
work.mkdir(parents=True, exist_ok=True)
if work == here or any(work.iterdir()):
    p.error('--work must be an empty scratch directory outside the evidence directory')
env = dict(os.environ, MEDAKA_PILOT_ROOT=str(root), MEDAKA_PILOT_WORK=str(work),
           PYTHONDONTWRITEBYTECODE='1')
env.pop('MEDAKA_GC_PILOT', None)
clang = os.environ.get('CC', 'clang')
for tool in [clang, 'valgrind']:
    if not shutil.which(tool):
        p.error('required tool unavailable: ' + tool)

def run(command, **kwargs):
    result = subprocess.run(list(map(str, command)), cwd=root, env=env,
                            capture_output=True, text=True, timeout=900, **kwargs)
    if result.returncode:
        raise RuntimeError(f'{command}: exit {result.returncode}\n{result.stdout}{result.stderr}')
    return result

run(['git', 'apply', '--reverse', '--check', here / 'experiment.patch'])
versions = {tool: run([tool, '--version']).stdout for tool in [clang, 'valgrind']}
if 'version 21.' not in versions[clang]:
    p.error('the recorded comparison requires Clang 21')
if args.emitter:
    shutil.copy2(args.emitter.resolve(), work / 'emitter')
else:
    build = run([root / 'medaka', 'build', '--allow-internal', '-o', work / 'emitter',
                 root / 'compiler/entries/llvm_emit_typed_main.mdk'])
    (work / 'build.log').write_text(build.stdout + build.stderr)
for fixture in ['records', 'graph', 'bench']:
    shutil.copy2(here / (fixture + '.mdk'), work / (fixture + '.mdk'))
    modes = [True, False] if fixture == 'bench' else [True]
    for pilot in modes:
        env['MEDAKA_GC_PILOT'] = '1' if pilot else '0'
        emitted = run([work / 'emitter', root / 'stdlib/runtime.mdk', work / (fixture + '.mdk')])
        assert not emitted.stderr, emitted.stderr
        name = fixture + ('-rooted' if pilot else '-normal') if fixture == 'bench' else fixture
        (work / (name + '.ll')).write_text(emitted.stdout)
env.pop('MEDAKA_GC_PILOT', None)
for script in ['controls.py', 'refusals.py', 'bench.py', 'alloc_control.py']:
    print('running ' + script, flush=True)
    result = run([sys.executable, here / script])
    (work / (script + '.log')).write_text(result.stdout + result.stderr)
env.update(GC_PILOT_STRESS='1', GC_PILOT_PROTECT='1', GC_PILOT_HEAP='4096',
           GC_PILOT_STATS=str(work / 'loop-stress.json'))
stress = run([work / 'rooted-copy', '1000'])
assert stress.stdout == '251432\n' and not stress.stderr
stats = json.loads((work / 'loop-stress.json').read_text())
assert stats['allocations'] == stats['collections'] == 7000
memcheck = run(['valgrind', '--tool=memcheck', '--error-exitcode=91', '--leak-check=full',
               '--log-file=' + str(work / 'memcheck.log'), work / 'graph-none-O2'])
assert memcheck.stdout == '42\n' and not memcheck.stderr
del env['GC_PILOT_STATS']
env.update(GC_PRINT_STATS='1', GC_INITIAL_HEAP_SIZE='2147483648')
boehm = run([work / 'normal-boehm-noinline', '200000'])
assert boehm.stdout == '51387712\n'
(work / 'boehm-control.err').write_text(boehm.stderr)
manifest = {'base': run(['git', 'rev-parse', 'HEAD']).stdout.strip(), 'versions': versions,
            'sha256': {f.name: hashlib.sha256(f.read_bytes()).hexdigest()
                       for f in work.iterdir() if f.is_file()}}
(work / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
print('passed; evidence in ' + str(work))
