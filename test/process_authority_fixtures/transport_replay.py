"""Independently grade current compiled transport observations and artifacts."""
import copy
import difflib
import hashlib
import json
import os
import stat
from pathlib import Path
import subprocess
import sys


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def grade(root, out, rows):
    by = {r['name']: r for r in rows}
    require(len(by) == len(rows), 'duplicate row')
    endpoints = ('blocking-input', 'blocking-output', 'wrong-input-direction', 'wrong-output-direction',
                 'regular-input', 'directory-input', 'socket-input', 'named-fifo-input', 'shared-stderr', 'shared-endpoints')
    expected = {'compiled_bytes', 'replaced_pin', 'identity_disabled', 'bytes_disabled', 'reader_exclusion_disabled'} | {'reject_' + x for x in endpoints}
    names = [r['name'] for r in rows if r.get('case') is True]
    require(len(names) == len(set(names)) and set(names) == expected, 'case matrix')
    q = by['qualification']
    require(q['status'] == 'TRANSPORT_DOOR_ONLY' and q['exit_code'] == 0 and q['transport_qualified'] is True and q['lease_qualified'] is False and q['production_boundary_qualified'] is False and set(q['cases']) == expected and len(q['cases']) == len(expected), 'qualification')
    require(any('EINTR is injected' in s for s in q['limitations']), 'EINTR limitation')
    for r in rows:
        require(r.get('status') != 'FAIL', 'observer failure')
    builds = ['bridge-bootstrap', 'scratch-build', 'target-build', 'target-link', 'progress-build', 'progress-link']
    builds += [name + suffix for name in ('offset_replay', 'stop_disabled', 'missing_yield') for suffix in ('-build', '-link')]
    builds += ['scratch-' + verb + '-' + str(i) for i in range(9) for verb in ('fmt', 'lint')]
    for name in builds:
        r = by[name]
        require(r['status'] == 'PASS' and r['rc'] == 0 and digest(out / (name + '.stdout')) == r['stdout_sha256'] and (out / (name + '.stderr')).read_bytes().hex() == r['stderr_hex'], name + ' execution')
    pins = by['source_pins']['sha256']
    tracked = subprocess.check_output(['git', '-C', str(root), 'ls-files', '-z']).decode().split('\0')
    prefix = 'scripts/mcp_bench/prototypes/'
    experiments = [prefix + x for x in ('stdio_lease_fixture.c', 'stdio_lease_probe.py', 'stdio_transport_fixture.c', 'stdio_transport_probe.py')]
    experiments += [str(p.relative_to(root)) for p in sorted((root / (prefix + 'stdio_transport_cases')).glob('*.mdk'))]
    expected_pins = {p for p in tracked if p and p.startswith(('compiler/', 'stdlib/', 'runtime/')) and (root / p).is_file()} | set(experiments)
    require(set(pins) == expected_pins and all(digest(root / p) == v for p, v in pins.items()), 'current source pins')
    summary = json.loads((root / 'docs/findings/mcp-runtime-stdio-transport/summary.json').read_text())
    require(pins == summary['candidate_source_pins'], 'unmapped candidate drift')
    require(by['source_pins']['compiler_sha256'] == digest(root / 'medaka'), 'compiler binary pin')
    patches = by['scratch_patches']['files']
    expected_patch = {'stdlib/runtime.mdk', 'compiler/backend/extern_catalog.mdk', 'compiler/types/runtime_abi_data.mdk', 'compiler/backend/llvm_emit.mdk', 'runtime/medaka_rt.c', 'compiler/backend/llvm_preamble.mdk'}
    require(len(patches) == len(expected_patch) and {p['source'] for p in patches} == expected_patch, 'patch identities')
    for p in patches:
        require(p['before'] == digest(root / p['source']) and p['after'] == digest(out / p['transformed']) and p['patch_sha256'] == digest(out / p['patch']), 'patch bytes')
        before = (root / p['source']).read_text().splitlines(True)
        after = (out / p['transformed']).read_text().splitlines(True)
        expected_diff = ''.join(difflib.unified_diff(before, after, fromfile=p['source'], tofile='scratch/' + p['source']))
        require((out / p['patch']).read_text() == expected_diff, 'patch mapping')
    for p, h in by['formatted_scratch_pins']['sha256'].items():
        require(digest(out / 'toolchain' / p) == h, 'formatted scratch bytes')
    for p, h in by['scratch_toolchain_pins']['sha256'].items():
        require(digest(out / 'toolchain' / p) == h, 'toolchain bytes')
    target = by['compiled_target_pins']
    for p, key in [('reference.ll', 'ir_sha256'), ('reference', 'reference_sha256'), ('compiled-transport', 'binary_sha256')]:
        require(digest(out / p) == target[key], 'compiled artifact bytes')
    for name in expected:
        row = by[name]
        require((out / (name + '.wire')).read_bytes().hex() == row['wire_hex'] and (out / (name + '.remaining')).read_bytes().hex() == row['remaining_hex'] and json.loads((out / (name + '.events.json')).read_text()) == row['events'] and row['waited'], name + ' artifacts')
        if name != 'reader_exclusion_disabled':
            values = lambda n: [e['value'] for e in row['events'] if e['name'] == n]
            require(row['rc'] == 0 and row['stderr_hex'] == '' and row['borrowed_flags_unchanged'] and row['borrowed_identity_unchanged'] and row['borrowed_descriptor_observations'] and all(x['unchanged'] for x in row['borrowed_descriptor_observations']) and values('live_handles') == [0] and values('fd_delta') == [0] and values('owner_thread_joined') == [1], name + ' lifecycle')
    event_values = lambda n: [e['value'] for e in by['compiled_bytes']['events'] if e['name'] == n]
    require(event_values('transport_read') == [3, 4, 0] and event_values('transport_write') == [1, 2, 1, 3] and event_values('legacy_read_denied') == [1] and event_values('acquired') == [1, 2] and event_values('released') == [1, 2], 'compiled events')
    require(by['compiled_bytes']['wire_hex'] == '00ff41c328805a' and by['compiled_bytes']['remaining_hex'] == '' and by['compiled_bytes']['stages'] == [1, 2, 3, 4, 5], 'exact bytes')
    require(by['replaced_pin']['wire_hex'] == '00ff41' and by['replaced_pin']['remaining_hex'] == 'c328805a', 'replacement')
    require(by['identity_disabled']['wire_hex'] == '00ff414556494c' and by['identity_disabled']['remaining_hex'] == 'c328805a', 'identity control')
    require(by['bytes_disabled']['wire_hex'] == '01ff41c228805a', 'byte control')
    for endpoint in endpoints:
        row = by['reject_' + endpoint]
        require(row['endpoint'] == endpoint and row['stages'] == [9] and row['wire_hex'] == '' and row['remaining_hex'] == '', 'endpoint rejection')
        observations = row['borrowed_descriptor_observations']
        require(len(observations) == 1 and observations[0]['stage'] == 9, 'endpoint observation')
        facts = observations[0]['endpoint_facts']
        require(len(facts) == 3, 'endpoint descriptors')
        inp, output, err = facts
        same = lambda a, b: (a['dev'], a['ino']) == (b['dev'], b['ino'])
        profile = (inp['mode'], inp['flags'] & (os.O_ACCMODE | os.O_NONBLOCK),
                   output['mode'], output['flags'] & (os.O_ACCMODE | os.O_NONBLOCK),
                   inp['link'].startswith('pipe:['), same(inp, output), same(output, err))
        read = os.O_RDONLY | os.O_NONBLOCK
        write = os.O_WRONLY | os.O_NONBLOCK
        pipe = stat.S_IFIFO
        profiles = {
            'blocking-input': (pipe, os.O_RDONLY, pipe, write, True, False, False),
            'blocking-output': (pipe, read, pipe, os.O_WRONLY, True, False, False),
            'wrong-input-direction': (pipe, write, pipe, write, True, False, False),
            'wrong-output-direction': (pipe, read, pipe, read, True, False, False),
            'regular-input': (stat.S_IFREG, read, pipe, write, False, False, False),
            'directory-input': (stat.S_IFDIR, read, pipe, write, False, False, False),
            'socket-input': (stat.S_IFSOCK, os.O_RDWR | os.O_NONBLOCK, pipe, write, False, False, False),
            'named-fifo-input': (pipe, read, pipe, write, False, False, False),
            'shared-stderr': (pipe, read, pipe, write, True, False, True),
            'shared-endpoints': (pipe, read, pipe, write, True, True, False),
        }
        require(profile == profiles[endpoint], 'endpoint properties: ' + endpoint)
        if endpoint == 'named-fifo-input':
            require(inp['link'] == str(out / 'named-fifo'), 'named fifo identity')
    row = by['reader_exclusion_disabled']
    require(row['rc'] == 1 and '[E-PANIC]: legacy reader consumed input' in bytes.fromhex(row['stderr_hex']).decode() and row['wire_hex'] == '' and row['remaining_hex'] == '', 'reader control')
    payload = bytes(x % 251 for x in range(200000))
    progress = by['progress_observed']
    events = json.loads((out / 'progress.events.json').read_text())
    require(events == progress['events'] and (out / 'progress-input-echo.wire').read_bytes() == payload and (out / 'progress.wire').read_bytes() == payload * 3, 'progress artifacts')
    values = lambda n: [e['value'] for e in events if e['name'] == n]
    require(progress['rc'] == 0 and progress['stderr_hex'] == '' and progress['waited'] and progress['sustained_fairness'] and progress['committed_prefix'] == progress['capacity'] and progress['cancelled_prefix'] == progress['capacity'] and progress['error_prefix'] > 0 and 0.06 <= progress['deadline_seconds'] < 1 and values('injected_eintr') == [1] and values('live_handles') == [0] and values('fd_delta') == [0] and values('owner_thread_joined') == [1] and all(0 <= n <= 4096 for n in values('transport_read') + values('transport_write')), 'progress semantics')
    for name in ('progress', 'offset_replay', 'stop_disabled', 'missing_yield'):
        for path, h in by[name + '_artifact_pins']['sha256'].items():
            require(digest(out / path) == h, name + ' binary artifacts')
    for name in ('offset_replay', 'stop_disabled', 'missing_yield'):
        r = by[name + '_observed']
        require(r['waited'] and json.loads((out / (name + '.events.json')).read_text()) == r['events'] and digest(out / (name + '.wire')) == r['wire_sha256'] and by[name + '_detected']['status'] == 'PASS', name + ' control')
    require(by['offset_replay_observed']['committed_prefix'] != by['offset_replay_observed']['capacity'] and by['stop_disabled_observed']['rc'] == 1 and by['missing_yield_observed']['timed_out'] and not by['missing_yield_observed']['sustained_fairness'], 'negative controls')


def verify_transport(root, out):
    root, out = Path(root), Path(out)
    observer = root / 'scripts/mcp_bench/prototypes/stdio_transport_probe.py'
    script = "import runpy,sys; sys.platform='darwin'; runpy.run_path(sys.argv.pop(1),run_name='__main__')"
    unavailable = out / 'transport-nonlinux'
    r = subprocess.run([sys.executable, '-c', script, str(observer), '--root', str(root), '--out', str(unavailable)], cwd=root, capture_output=True, timeout=240)
    rows = json.loads((unavailable / 'results.json').read_text())
    require(r.returncode == 77 and not r.stderr and len(rows) == 1 and rows[0]['status'] == 'UNAVAILABLE' and all(rows[0][k] is False for k in ('transport_qualified', 'lease_qualified', 'production_boundary_qualified')), 'unsupported refusal')
    if sys.platform != 'linux':
        return
    dest = out / 'transport'
    r = subprocess.run([sys.executable, str(observer), '--root', str(root), '--out', str(dest)], cwd=root, capture_output=True, timeout=1200, env=dict(os.environ, MEDAKA_STRICT='1'))
    if r.returncode != 0 or r.stderr:
        failures = json.loads((dest / 'results.json').read_text())
        failed = next((x['name'] for x in failures if x.get('status') == 'FAIL'), '')
        detail = ''.join((dest / (failed + suffix)).read_text(errors='replace') if (dest / (failed + suffix)).exists() else '' for suffix in ('.stdout', '.stderr'))
        raise RuntimeError('transport observer: ' + r.stderr.decode(errors='replace') + detail[-5000:])
    rows = json.loads((dest / 'results.json').read_text())
    grade(root, dest, rows)
    cases = [x for x in rows if x.get('case') is True]
    for label, replacement in [('zero', []), ('missing', cases[1:]), ('duplicate', cases + cases[:1]), ('substituted', cases[1:] + [dict(cases[0], name='substitute')])]:
        altered = [x for x in rows if not x.get('case')] + replacement
        try:
            grade(root, dest, altered)
        except RuntimeError:
            print('transport ' + label + ' rejected')
        else:
            raise RuntimeError(label + ' escaped')
    altered = copy.deepcopy(rows)
    source = next(x for x in altered if x['name'] == 'reject_blocking-input')
    originals = {}
    try:
        for index, row in enumerate(altered):
            if row['name'].startswith('reject_'):
                name = row['name']
                altered[index] = dict(copy.deepcopy(source), name=name, endpoint=name[len('reject_'):])
                path = dest / (name + '.events.json')
                originals[path] = path.read_bytes()
                path.write_bytes((dest / 'reject_blocking-input.events.json').read_bytes())
        try:
            grade(root, dest, altered)
        except RuntimeError:
            print('transport valid-name endpoint substitution rejected')
        else:
            raise RuntimeError('valid-name endpoint substitution escaped')
    finally:
        for path, content in originals.items():
            path.write_bytes(content)
    altered = copy.deepcopy(rows)
    source_pins = next(x for x in altered if x['name'] == 'source_pins')['sha256']
    source_pins[next(iter(source_pins))] = '0' * 64
    try:
        grade(root, dest, altered)
    except RuntimeError:
        print('transport source pin mutation rejected')
    else:
        raise RuntimeError('source pin mutation escaped')
    summary = json.loads((root / 'docs/findings/mcp-runtime-stdio-transport/summary.json').read_text())
    for field in ('transport_qualified', 'lease_qualified', 'production_boundary_qualified'):
        require(summary[field] is next(x for x in rows if x['name'] == 'qualification')[field], 'summary qualification')
    for field in ('transport_qualified', 'lease_qualified', 'production_boundary_qualified'):
        altered = copy.deepcopy(rows)
        q = next(x for x in altered if x['name'] == 'qualification')
        q[field] = not q[field]
        try:
            grade(root, dest, altered)
        except RuntimeError:
            print('transport ' + field + ' mutation rejected')
        else:
            raise RuntimeError(field + ' escaped')
    for name in ('compiled_bytes.wire', 'compiled_bytes.remaining', 'compiled_bytes.events.json', 'progress-input-echo.wire', 'progress.wire', 'progress.events.json', 'compiled-transport', 'stdlib__runtime.mdk.patch', 'stdlib__runtime.mdk.transformed'):
        path = dest / name
        original = path.read_bytes()
        try:
            path.write_bytes(b'forged')
            try:
                grade(root, dest, rows)
            except (RuntimeError, ValueError):
                print('transport ' + name + ' mutation rejected')
            else:
                raise RuntimeError(name + ' escaped')
        finally:
            path.write_bytes(original)
    print('transport independent grading passed')
