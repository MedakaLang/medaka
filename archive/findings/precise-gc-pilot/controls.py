import json, os, pathlib, re, subprocess

root = pathlib.Path(os.environ["MEDAKA_PILOT_ROOT"])
d = pathlib.Path(os.environ["MEDAKA_PILOT_WORK"])
clang = os.environ.get("CC", "clang")
runtime = (root / 'runtime/medaka_gc_pilot.c').read_text()
env = dict(os.environ, GC_PILOT_STRESS='1', GC_PILOT_PROTECT='1')
results = []
for fixture in ['records', 'graph']:
    original = (d / (fixture + '.ll')).read_text()
    for mutation in ['none', 'roots', 'reloads', 'layout']:
        ir, rt = original, runtime
        if mutation == 'roots':
            ir, count = re.subn(r'store i64 %[^,]+, ptr (%gc.slot\d+)', r'store i64 1, ptr \1', original)
            assert count > 0
        elif mutation == 'reloads':
            sources = {}
            lines = []
            count = 0
            for line in ir.splitlines():
                if line.startswith('define '):
                    sources = {}
                store = re.search(r'store i64 (%[^,]+), ptr (%gc.slot\d+)', line)
                if store:
                    sources[store[2]] = store[1]
                load = re.search(r'(%\w+) = load i64, ptr (%gc.slot\d+)', line)
                if load and load[2] in sources:
                    line = f'  {load[1]} = add i64 {sources[load[2]]}, 0'
                    count += 1
                lines.append(line)
            assert count > 0
            ir = '\n'.join(lines) + '\n'
        elif mutation == 'layout':
            assert 'i = 0; i < o->fields' in rt
            rt = rt.replace('i = 0; i < o->fields', 'i = 1; i < o->fields')
        stem = fixture + '-' + mutation
        (d / (stem + '.ll')).write_text(ir)
        (d / (stem + '.c')).write_text(rt)
        for opt in ['0', '2']:
            binary = d / (stem + '-O' + opt)
            subprocess.run([clang, '-Wno-override-module', '-O' + opt,
                            str(d / (stem + '.ll')), str(d / (stem + '.c')), '-o', str(binary)], check=True, timeout=60)
            p = subprocess.run([str(binary)], env=env, text=True, capture_output=True, timeout=30)
            results.append(dict(fixture=fixture, mutation=mutation, opt=opt,
                                exit=p.returncode, stdout=p.stdout, stderr=p.stderr))
            if mutation == 'none':
                assert (p.returncode, p.stdout, p.stderr) == (0, '42\n', ''), results[-1]
            elif mutation != 'layout' or fixture == 'graph':
                assert p.returncode != 0, results[-1]
(d / 'controls.json').write_text(json.dumps(results, indent=2) + '\n')
print(json.dumps(results, indent=2))
