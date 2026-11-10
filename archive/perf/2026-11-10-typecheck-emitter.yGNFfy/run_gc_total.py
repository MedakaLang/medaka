#!/usr/bin/env python3
"""Run one Linux PIE emitter and report Boehm cumulative allocated bytes.

Usage: run_gc_total.py PROBE_SO OUTPUT_LL STDERR_LOG EMITTER [EMITTER_ARGS...]
Compile probe separately: cc -shared -fPIC -O2 -o gc_total_probe.so gc_total_probe.c -ldl
The value excludes libc allocation, retained heap, and peak RSS.
"""
import os
from pathlib import Path
import re
import subprocess
import sys

if sys.platform != 'linux' or len(sys.argv) < 5:
    raise SystemExit(__doc__)
probe, output, log, binary = (Path(x).resolve() for x in sys.argv[1:5])
if len({probe, output, log, binary}) != 4:
    raise SystemExit('probe, output, log and emitter must be distinct files')
header = subprocess.check_output(['readelf', '-hW', str(binary)], text=True)
for pattern in (r'Class:\s+ELF64\b', r'Type:\s+DYN\s+\(Position-Independent Executable file\)',
                r'Machine:\s+Advanced Micro Devices X86-64'):
    if not re.search(pattern, header):
        raise SystemExit('unsupported ELF header: expected ELF64 x86-64 PIE')
symbols = subprocess.check_output(['readelf', '-Ws', str(binary)], text=True)
offsets = {}
for name in ('GC_get_total_bytes', 'GC_is_init_called'):
    matches = re.findall(r'^\s*\d+:\s+([0-9a-fA-F]+)\s+\d+\s+FUNC\s+GLOBAL\s+\S+\s+\d+\s+' + name + r'\s*$', symbols, re.M)
    if len(matches) != 1 or int(matches[0], 16) == 0:
        raise SystemExit(f'{name}: expected one defined GLOBAL FUNC, found {len(matches)}')
    offsets[name] = matches[0]
if os.environ.get('LD_PRELOAD'):
    raise SystemExit('existing LD_PRELOAD would alter the measurement')
env = os.environ.copy()
env.update(LD_PRELOAD=str(probe), GC_INITIAL_HEAP_SIZE='2147483648', GC_MARKERS='1',
           MEDAKA_GC_PROBE_EXE=str(binary), MEDAKA_GC_PROBE_TOTAL=offsets['GC_get_total_bytes'],
           MEDAKA_GC_PROBE_INIT=offsets['GC_is_init_called'])
with output.open('wb') as out, log.open('wb') as err:
    proc = subprocess.Popen([str(binary), *sys.argv[5:]], stdout=out, stderr=err, env=env)
    status = proc.wait()
if status:
    raise SystemExit(f'emitter exited {status}; see {log}')
stderr = log.read_text(errors='replace')
records = re.findall(r'^\[gc-total\] (\d+) (\d+)$', stderr, re.M)
if '[gc-total-error]' in stderr or len(records) != 1 or int(records[0][0]) != proc.pid:
    raise SystemExit(f'missing, duplicate, wrong-PID, or invalid GC record; see {log}')
print(f'[gc-total] {proc.pid} {records[0][1]}')
