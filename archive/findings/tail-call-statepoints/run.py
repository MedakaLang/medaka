"""Build and test the stock LLVM tail-call/statepoint compatibility matrix."""
import hashlib
import json
import os
from pathlib import Path
import re
import resource
import shutil
import signal
import subprocess

from generate import modules

ROOT = Path(os.environ['TAIL_ROOT'])
WORK = Path(os.environ['TAIL_WORK'])
LLVM = Path(os.environ['TAIL_LLVM'])
HERE = Path(__file__).resolve().parent
ENV = dict(os.environ, GC_INITIAL_HEAP_SIZE='2147483648', GC_MARKERS='1',
           GC_PILOT_HEAP='4096', GC_PILOT_PROTECT='1')
ENV.pop('GC_PILOT_STRESS', None)  # Collection happens at worker polls, not construction.


def limits(stack=None):
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    if stack:
        resource.setrlimit(resource.RLIMIT_STACK, (stack, stack))


def run(command, *, check=True, stack=None, env=ENV, timeout=180):
    result = subprocess.run(list(map(str, command)), capture_output=True, text=True,
                            env=env, timeout=timeout, preexec_fn=lambda: limits(stack))
    if check and result.returncode:
        raise RuntimeError(f'{command}: {result.returncode}\n{result.stdout}{result.stderr}')
    return result


def stats(result):
    return {key: int(value) for key, value in re.findall(r'(\w+)=(\d+)', result.stderr)}


for name in ['bridge.S', 'stackmap.c']:
    shutil.copy2(ROOT / 'archive/findings/gc-statepoints' / name, WORK / name)
walker = WORK / 'stackmap.c'
source = walker.read_text()
old = 'uint64_t moved=forward(r->old_base);'
assert source.count(old) == 1
# LLVM uses null bases for constant-derived roots. Heap-field tracing stays strict.
walker.write_text(source.replace(old, 'uint64_t moved=r->old_base ? forward(r->old_base) : 0;'))
for runtime in ['boehm', 'copy']:
    source = (ROOT / 'archive/findings/gc-statepoints' / (runtime + '.c')).read_text()
    old = 'void poll_c(uintptr_t sp, uintptr_t pc) {'
    assert source.count(old) == 1
    source = '#include "metrics.h"\n' + source.replace(old, old + ' note_poll(sp);')
    (WORK / (runtime + '.c')).write_text(source)
for name in ['driver.c', 'metrics.h']:
    shutil.copy2(HERE / name, WORK / name)
run([LLVM / 'clang', '-O2', '-Dmain=medaka_unused_main', '-c',
     ROOT / 'runtime/medaka_rt.c', '-o', WORK / 'medaka_rt.o'])

configs = [(shape, kind, marker, 'O2')
           for shape in ['self', 'mutual', 'indirect']
           for kind in ['scalar', 'generic']
           for marker in ['auto', 'musttail']]
configs += [('self', kind, 'non-tail', 'O2') for kind in ['scalar', 'generic']]
configs += [('self', 'generic', 'musttail', 'verify-only')]
builds, correctness, deep = [], [], []
executables = []
for shape, kind, marker, optimization in configs:
    name = '-'.join([shape, kind, marker, optimization])
    directory = WORK / name
    directory.mkdir()
    inputs = []
    for part, source in modules(shape, kind, marker).items():
        raw, optimized = directory / (part + '.ll'), directory / (part + '-opt.ll')
        raw.write_text(source)
        passes = 'default<O2>,verify' if optimization == 'O2' else 'verify'
        run([LLVM / 'opt', '-S', '-passes=' + passes, raw, '-o', optimized])
        inputs.append(optimized)
    linked = directory / 'linked.ll'
    run([LLVM / 'llvm-link', '-S', *inputs, '-o', linked])
    for mode in ['ordinary', 'late']:
        path = directory / (mode + '.ll')
        passes = ('rewrite-statepoints-for-gc,' if mode == 'late' else '') + 'verify'
        result = run([LLVM / 'opt', '-S', '-passes=' + passes, linked, '-o', path], check=False)
        (directory / (mode + '-opt.stderr')).write_text(result.stderr)
        refused = mode == 'late' and marker == 'musttail' and (
            shape != 'self' or optimization == 'verify-only')
        assert bool(result.returncode) == refused, (name, mode, result.stderr)
        if refused:
            assert 'cannot guarantee tail call due to mismatched varargs' in result.stderr
        builds.append(dict(name=name, mode=mode, exit=result.returncode,
                           diagnostic=result.stderr.splitlines()[:3]))
        if refused:
            continue
        obj = directory / (mode + '.o')
        run([LLVM / 'llc', '-O2', '-filetype=obj', path, '-o', obj])
        if mode == 'late':
            run([LLVM / 'llvm-objcopy', '--globalize-symbol=__LLVM_StackMaps', obj])
            maps = run([LLVM / 'llvm-readobj', '--stackmap', obj]).stdout
            (directory / 'stackmaps.txt').write_text(maps)
        assembly = run([LLVM / 'llvm-objdump', '-d', obj]).stdout
        (directory / (mode + '-assembly.txt')).write_text(
            '\n'.join(line.rstrip() for line in assembly.splitlines()) + '\n')
        for runtime in (['boehm', 'copy'] if mode == 'late' else ['boehm']):
            exe = directory / (mode + '-' + runtime)
            files = [obj, WORK / (runtime + '.c'), WORK / 'bridge.S', WORK / 'driver.c']
            files.append(WORK / ('stackmap.c' if runtime == 'copy' else 'medaka_rt.o'))
            run([LLVM / 'clang', '-O2', '-no-pie', *files, '-lgc', '-lm', '-lpthread', '-ldl', '-o', exe])
            executables.append(dict(name=name, mode=mode, runtime=runtime, kind=kind,
                                    shape=shape, marker=marker, optimization=optimization,
                                    exe=str(exe), sha256=hashlib.sha256(exe.read_bytes()).hexdigest()))
            for heap in ([0, 1] if kind == 'generic' else [0]):
                for depth in [0, 8, 32]:
                    result = run([exe, depth, 1, heap], stack=262144)
                    counters = stats(result)
                    assert result.stdout == '20\n', (exe, result.stdout)
                    assert counters['polls'] == depth + 1, (exe, counters)
                    assert counters['allocations'] == 1 + heap, (exe, counters)
                    assert counters['continuations'] == (depth if marker == 'non-tail' else 0)
                    if runtime == 'copy':
                        assert counters['collections'] == depth + 1 and counters['roots'] > 0
                    correctness.append(dict(name=name, mode=mode, runtime=runtime,
                                            heap=heap, depth=depth, stats=counters))
                if runtime == 'boehm':
                    result = run([exe, 500000, 1, heap], check=False, stack=262144)
                    grows = marker == 'non-tail' or mode == 'late' and shape != 'self'
                    if grows:
                        assert result.returncode in [-signal.SIGSEGV, -signal.SIGBUS], (exe, result)
                    else:
                        assert result.returncode == 0 and result.stdout == '20\n', (exe, result)
                        assert stats(result)['polls'] == 500001
                    deep.append(dict(name=name, mode=mode, runtime=runtime, heap=heap,
                                     depth=500000, stack_limit=262144, exit=result.returncode,
                                     stats=stats(result)))
                elif shape == 'self' and marker == 'auto':
                    result = run([exe, 50000, 1, heap], stack=262144)
                    counters = stats(result)
                    assert counters['collections'] == 50001 and result.stdout == '20\n'
                    deep.append(dict(name=name, mode=mode, runtime=runtime, heap=heap,
                                     depth=50000, stack_limit=262144, exit=0, stats=counters))
    print(name, 'passed', flush=True)

for filename, rows in [('builds.json', builds), ('correctness.json', correctness),
                       ('deep.json', deep), ('executables.json', executables)]:
    (WORK / filename).write_text(json.dumps(rows, indent=2) + '\n')
