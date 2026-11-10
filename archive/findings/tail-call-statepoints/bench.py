"""Measure stock lowering costs with Boehm; copying is a correctness arm."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

root, work, llvm = (Path(os.environ[key]) for key in ['TAIL_ROOT', 'TAIL_WORK', 'TAIL_LLVM'])
env = dict(os.environ, GC_INITIAL_HEAP_SIZE='2147483648', GC_MARKERS='1')
env.pop('GC_PILOT_STRESS', None)
# Keep the instruction arm free of stack-depth instrumentation. LLVM objects
# remain identical to the correctness arm; only the out-of-line C poll changes.
runtime = work / 'boehm-cost.c'
runtime.write_text((root / 'archive/findings/gc-statepoints/boehm.c').read_text() +
                   '\nvoid report_stack(void) {}\n')
rows = []
for executable in json.loads((work / 'executables.json').read_text()):
    if executable['runtime'] != 'boehm' or executable['marker'] != 'auto':
        continue
    checked_exe = Path(executable['exe'])
    exe = checked_exe.with_name(checked_exe.name + '-cost')
    subprocess.run(list(map(str, [llvm / 'clang', '-O2', '-no-pie',
                                 checked_exe.parent / (executable['mode'] + '.o'),
                                 runtime, work / 'medaka_rt.o', work / 'bridge.S', work / 'driver.c',
                                 '-lgc', '-lm', '-lpthread', '-ldl', '-o', exe])),
                   capture_output=True, text=True, timeout=180, check=True)
    heap = int(executable['kind'] == 'generic')
    for iterations in [20000, 200000]:
        output = exe.with_name(exe.name + '-' + str(iterations) + '.callgrind')
        result = subprocess.run(
            ['valgrind', '--tool=callgrind', '--instr-atstart=no', '--collect-atstart=no',
             '--callgrind-out-file=' + str(output), str(exe), '8', str(iterations), str(heap)],
            env=env, capture_output=True, text=True, timeout=180, check=True)
        assert result.stdout == str(20 * iterations) + '\n'
        stats = {k: int(v) for k, v in re.findall(r'(\w+)=(\d+)', result.stderr)}
        assert stats['allocations'] == (1 + heap) * iterations
        instructions = int(re.search(r'^totals: (\d+)', output.read_text(), re.M)[1])
        row = {k: executable[k] for k in ['name', 'kind', 'shape', 'mode']}
        row['sha256'] = hashlib.sha256(exe.read_bytes()).hexdigest()
        row.update(iterations=iterations, depth=8, heap=heap, Ir=instructions, stats=stats)
        rows.append(row)
        print(row['name'], row['mode'], iterations, instructions, flush=True)
(work / 'benchmark.json').write_text(json.dumps(rows, indent=2) + '\n')

for shape, depth in [('self', 128), ('mutual', 8)]:
    exe = work / (shape + '-generic-auto-O2') / 'late-copy'
    output = work / (shape + '-memcheck.log')
    subprocess.run(
        ['valgrind', '--tool=memcheck', '--leak-check=full', '--error-exitcode=99',
         '--log-file=' + str(output), str(exe), str(depth), '1', '1'],
        env=dict(env, GC_PILOT_HEAP='4096', GC_PILOT_PROTECT='1'),
        capture_output=True, text=True, timeout=180, check=True)
    log = output.read_text()
    assert 'ERROR SUMMARY: 0 errors' in log and 'in use at exit: 0 bytes in 0 blocks' in log
    output.write_text('\n'.join(line.rstrip() for line in log.splitlines()) + '\n')
