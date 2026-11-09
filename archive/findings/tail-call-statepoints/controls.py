"""Failure controls for moving roots, returning callers and constant bases."""
import json
import os
from pathlib import Path
import re
import resource
import subprocess

root, work, llvm = (Path(os.environ[key]) for key in ['TAIL_ROOT', 'TAIL_WORK', 'TAIL_LLVM'])
env = dict(os.environ, GC_PILOT_HEAP='4096', GC_PILOT_PROTECT='1')
env.pop('GC_PILOT_STRESS', None)


def limits():
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))


def run(args, check=True):
    result = subprocess.run(list(map(str, args)), env=env, capture_output=True,
                            text=True, timeout=120, preexec_fn=limits)
    if check and result.returncode:
        raise RuntimeError(f'{args}: {result.returncode}\n{result.stdout}{result.stderr}')
    return result


rows = []
for shape in ['self', 'mutual', 'indirect']:
    directory = work / (shape + '-generic-auto-O2')
    for mutation in ['roots', 'caller', 'reloads']:
        walker = (work / 'stackmap.c').read_text()
        obj = directory / 'late.o'
        if mutation == 'roots':
            walker = walker.replace('uint64_t moved=r->old_base ? forward(r->old_base) : 0;',
                                    'uint64_t moved=r->old_base;')
        elif mutation == 'caller':
            needle = 'for (int i=3;i<s->count;i+=2) {'
            assert walker.count(needle) == 1
            walker = walker.replace(needle, needle + '\n            if (frames > 1) continue;')
        else:
            source = (directory / 'late.ll').read_text()
            source, count = re.subn(
                r'^(\s*)(%[\w.]+) = call coldcc ptr addrspace\(1\) @llvm.experimental.gc.relocate.p1\(.*\) ; \(([^,]+), ([^)]+)\)',
                r'\1\2 = getelementptr i8, ptr addrspace(1) \4, i64 0', source, flags=re.M)
            assert count >= 3, count
            path, obj = directory / 'old-reloads.ll', directory / 'old-reloads.o'
            path.write_text(source)
            run([llvm / 'opt', '-passes=verify', '-disable-output', path])
            run([llvm / 'llc', '-O2', '-filetype=obj', path, '-o', obj])
            run([llvm / 'llvm-objcopy', '--globalize-symbol=__LLVM_StackMaps', obj])
        path = directory / (mutation + '-stackmap.c')
        path.write_text(walker)
        exe = directory / ('broken-' + mutation)
        run([llvm / 'clang', '-O2', '-no-pie', obj, work / 'copy.c', path,
             work / 'driver.c', work / 'bridge.S', '-o', exe])
        result = run([exe, 8, 1, 1], check=False)
        assert result.returncode != 0, (shape, mutation, result.stdout)
        rows.append(dict(shape=shape, mutation=mutation, exit=result.returncode,
                         stdout=result.stdout, stderr=result.stderr))

# Without the adapter, a constant immediate in the outer join has a null base.
directory = work / 'self-generic-auto-O2'
exe = directory / 'old-constant-base'
run([llvm / 'clang', '-O2', '-no-pie', directory / 'late.o', work / 'copy.c',
     root / 'archive/findings/gc-statepoints/stackmap.c', work / 'driver.c',
     work / 'bridge.S', '-o', exe])
result = run([exe, 0, 1, 0], check=False)
assert result.returncode == 97 and 'not a managed record base' in result.stderr
rows.append(dict(shape='self', mutation='old-constant-base', exit=result.returncode,
                 stdout=result.stdout, stderr=result.stderr))

# Null synthetic bases are allowed only in stack maps, not in heap fields.
source = (directory / 'late.ll').read_text()
assert source.count('store i64 17,') == 1
source = source.replace('store i64 17,', 'store i64 0,')
path, obj = directory / 'null-field.ll', directory / 'null-field.o'
path.write_text(source)
run([llvm / 'opt', '-passes=verify', '-disable-output', path])
run([llvm / 'llc', '-O2', '-filetype=obj', path, '-o', obj])
run([llvm / 'llvm-objcopy', '--globalize-symbol=__LLVM_StackMaps', obj])
exe = directory / 'null-field'
run([llvm / 'clang', '-O2', '-no-pie', obj, work / 'copy.c', work / 'stackmap.c',
     work / 'driver.c', work / 'bridge.S', '-o', exe])
result = run([exe, 0, 1, 0], check=False)
assert result.returncode == 97 and 'not a managed record base' in result.stderr
rows.append(dict(shape='self', mutation='null-field', exit=result.returncode,
                 stdout=result.stdout, stderr=result.stderr))
(work / 'controls.json').write_text(json.dumps(rows, indent=2) + '\n')
print('11 failure controls passed')
