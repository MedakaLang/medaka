import argparse
import hashlib
import json
import os
from pathlib import Path
import resource
import subprocess
import sys
import time

parser = argparse.ArgumentParser(description='Compare two oracle build directories on identical fixtures.')
parser.add_argument('root', type=Path)
parser.add_argument('baseline', type=Path)
parser.add_argument('candidate', type=Path)
parser.add_argument('output', type=Path)
options = parser.parse_args()
root = options.root.resolve()
fixtures = ['adt_nested', 'arrays_ranges', 'list_ops', 'where_dict_forward',
            'debug_dispatch', 'overapplied_lambda', 'or_pattern_match',
            'where_value_shadows_prelude']
env = dict(os.environ, MEDAKA_ROOT=str(root), GC_MARKERS='1',
           GC_INITIAL_HEAP_SIZE='2147483648')
arms = [options.baseline.resolve(), options.candidate.resolve()]
names = ['eval_autoprint_main', 'check_all_main']
for arm in arms:
    for name in names:
        path = arm / name
        if not path.exists():
            os.link(arm / 'oracle_multicall', path)
rows = []
outputs = {}
for repeat in range(3):
    for arm in (arms if repeat % 2 == 0 else list(reversed(arms))):
        for fixture in fixtures:
            name = 'eval_autoprint_main'
            source = root / 'test/engine_fixtures' / (fixture + '.mdk')
            argv = [str(arm / name), str(root / 'stdlib/runtime.mdk'),
                    str(root / 'stdlib/core.mdk'), str(source), str(source.parent),
                    str(root / 'stdlib')]
            before = resource.getrusage(resource.RUSAGE_CHILDREN)
            start = time.monotonic()
            p = subprocess.run(argv, env=env, capture_output=True, timeout=120)
            elapsed = time.monotonic() - start
            after = resource.getrusage(resource.RUSAGE_CHILDREN)
            output = (p.returncode, p.stdout, p.stderr)
            if fixture in outputs:
                assert outputs[fixture] == output, (arm, fixture, output)
            outputs[fixture] = output
            rows.append(dict(arm=str(arm), repeat=repeat, fixture=fixture,
                             elapsed=elapsed, cpu=after.ru_utime+after.ru_stime-
                             before.ru_utime-before.ru_stime, exit=p.returncode,
                             stdout_sha256=hashlib.sha256(p.stdout).hexdigest()))
options.output.write_text(json.dumps(rows, indent=2))
for arm in arms:
    selected = [r for r in rows if r['arm'] == str(arm)]
    print(arm, 'runs', len(selected), 'cpu', sum(r['cpu'] for r in selected),
          'elapsed', sum(r['elapsed'] for r in selected), flush=True)
