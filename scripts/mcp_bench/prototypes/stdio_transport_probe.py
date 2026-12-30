#!/usr/bin/env python3
"""Compile an external private byte ABI and observe its subprocess effects."""

import argparse
import difflib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import select
import shutil
import socket
import stat
import subprocess
import sys
import time


PREFIX = 'scripts/mcp_bench/prototypes/'
RAW = [
    ('transportAcquireRaw', 'acquire', ['unit'], 'Unit -> <Stdin, Stdout> Result Int Int'),
    ('transportReadRaw', 'read', ['token', 'limit'], 'Int -> Int -> <Stdin> Result Int (Option ByteBlock)'),
    ('transportWriteRaw', 'write', ['token', 'block', 'offset', 'count'],
     'Int -> ByteBlock -> Int -> Int -> <Stdout> Result Int (Option Int)'),
    ('transportDescriptorRaw', 'descriptor', ['token', 'direction'], 'Int -> Int -> <Stdin, Stdout> Result Int Int'),
    ('transportReadDescriptorRaw', 'read_descriptor', ['token'], 'Int -> <Stdin> Result Int Int'),
    ('transportWriteDescriptorRaw', 'write_descriptor', ['token'], 'Int -> <Stdout> Result Int Int'),
    ('transportReleaseRaw', 'release', ['token'], 'Int -> <Stdin, Stdout> Result Int Unit'),
    ('transportStageRaw', 'stage', ['number'], 'Int -> <Env, Stdin, Stdout> Unit'),
]
FIRST, SECOND, REPLACEMENT = b'\0\xffA', b'\xc3(\x80Z', b'EVIL'


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise RuntimeError('unmapped transformation: ' + old)
    return text.replace(old, new)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    root, out = args.root.resolve(), args.out.resolve()
    if not args.root.is_absolute() or not args.out.is_absolute() or out.exists() or out == root or root in out.parents:
        parser.error('absolute checkout and a new external output directory required')
    out.mkdir(parents=True)
    rows = []

    def save(name, **fields):
        row = dict(name=name, **fields)
        rows.append(row)
        (out / 'results.json').write_text(json.dumps(rows, indent=2) + '\n')
        printed = dict(row)
        if 'events' in printed:
            printed['events'] = str(len(printed['events'])) + ' events in results.json'
        if 'sha256' in printed and isinstance(printed['sha256'], dict):
            printed['sha256'] = str(len(printed['sha256'])) + ' pins in results.json'
        print(json.dumps(printed), flush=True)
        return row

    def require(name, condition, **fields):
        save(name, status='PASS' if condition else 'FAIL', **fields)
        if not condition:
            raise RuntimeError(name)

    if sys.platform != 'linux':
        save('qualification', status='UNAVAILABLE', exit_code=77, transport_qualified=False,
             lease_qualified=False, production_boundary_qualified=False,
             reason='Linux anonymous nonblocking pipe identity experiment only')
        return 77
    save('environment', platform=platform.platform(), python=sys.version, uid=os.getuid(),
         assumptions=['No hostile native code, external descriptor holders or privileged tracer.',
                      'Single scheduler thread owns the lease; no concurrent close/reuse during syscall.',
                      'Stage barriers block only external test equipment, not transport operations.'])
    source_paths = subprocess.check_output(['git', '-C', str(root), 'ls-files', '-z']).decode().split('\0')
    source_paths = [p for p in source_paths if p and (root / p).is_file()]
    experiments = [PREFIX + 'stdio_lease_fixture.c', PREFIX + 'stdio_lease_probe.py',
                   PREFIX + 'stdio_transport_fixture.c', PREFIX + 'stdio_transport_probe.py']
    experiments += [str(p.relative_to(root)) for p in sorted((root / (PREFIX + 'stdio_transport_cases')).glob('*.mdk'))]
    pinned = sorted(set(p for p in source_paths if p.startswith(('compiler/', 'stdlib/', 'runtime/'))) | set(experiments))
    save('source_pins', head=subprocess.check_output(['git', '-C', str(root), 'rev-parse', 'HEAD'], text=True).strip(),
         sha256={p: digest(root / p) for p in pinned}, compiler_sha256=digest(root / 'medaka'))
    scratch = out / 'toolchain'
    scratch.mkdir()
    for name in source_paths:
        target = scratch / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / name, target)
    for name in experiments:
        target = scratch / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / name, target)

    patches = []

    def patch(name, transformed):
        original = (root / name).read_text()
        (scratch / name).write_text(transformed)
        artifact = out / (name.replace('/', '__') + '.patch')
        artifact.write_text(''.join(difflib.unified_diff(original.splitlines(True), transformed.splitlines(True),
                                                       fromfile=name, tofile='scratch/' + name)))
        copy = out / (name.replace('/', '__') + '.transformed')
        shutil.copy2(scratch / name, copy)
        patches.append(dict(source=name, transformed=copy.name, before=digest(root / name), after=digest(scratch / name),
                            patch=artifact.name, patch_sha256=digest(artifact)))

    name = 'stdlib/runtime.mdk'
    patch(name, (root / name).read_text() + '\n' + '\n'.join('extern ' + raw + ' : ' + signature for raw, _, _, signature in RAW) + '\n')
    name = 'compiler/backend/extern_catalog.mdk'
    original = (root / name).read_text()
    added = ''.join('  ExternRow "' + raw + '" (CSymbol LlvmNet "mdk_transport_' + symbol + '") '
                    '(NotProvided GapPermanent "scratch Linux only") '
                    '(NotProvided GapPermanent "scratch native only"),\n' for raw, symbol, _, _ in RAW)
    patch(name, replace_once(original, 'catalogRows = [', 'catalogRows = [\n' + added))
    name = 'compiler/types/runtime_abi_data.mdk'
    original = (root / name).read_text()
    added = ''
    for raw, _, operands, signature in RAW:
        heads = ['Unit'] if raw == 'transportAcquireRaw' else ['Int'] * len(operands)
        if raw == 'transportWriteRaw':
            heads[1] = 'ByteBlock'
        added += ('  ("' + raw + '", CallableShape { writtenValueArity = ' + str(len(operands))
                  + ', loweredCoreArity = ' + str(len(operands)) + ', parameterHeads = ['
                  + ', '.join('"' + head + '"' for head in heads) + '], resultHead = "'
                  + ('Unit' if raw == 'transportStageRaw' else 'Result')
                  + '", canonicalSignature = "v1:' + signature + '" }),\n')
    patch(name, replace_once(original, 'runtimeAbiRows = [', 'runtimeAbiRows = [\n' + added))
    name = 'compiler/backend/llvm_emit_expr.mdk'
    added = ''
    for raw, symbol, operands, _ in RAW:
        values = ', '.join(operands)
        added += ('emitNetExtern e env "' + raw + '" args = match emitOperandWords e env args\n'
                  '  [' + values + '] =>\n'
                  '    let r = freshReg e\n'
                  '    emit e (rtLine e r "i64" "mdk_transport_' + symbol + '" (i64Ops [' + values + ']))\n'
                  '    (r, LTCon)\n'
                  '  _ => panic "scratch transport arity"\n')
    original = (root / name).read_text()
    anchor = 'emitNetExtern e env name args = emitPlannedNative e env name args'
    patch(name, replace_once(original, anchor, added + anchor))
    name = 'runtime/medaka_rt.c'
    original = (root / name).read_text()
    stubs = '\n'.join('long long mdk_transport_' + symbol + '(' + ', '.join('long long ' + operand for operand in operands)
                      + ') { abort(); }' for _, symbol, operands, _ in RAW)
    # The build compiles this file as two objects; a definition past this line is in both.
    anchor = '#endif /* !MDK_HOT_ONLY */'
    patch(name, replace_once(original, anchor,
          '/* Link-only reference stubs; the reference executable is never run. */\n' + stubs + '\n' + anchor))
    name = 'compiler/backend/llvm_preamble.mdk'
    original = (root / name).read_text()
    added = ''.join('  fn "i64" "mdk_transport_' + symbol + '" [' + ', '.join('"i64"' for _ in operands) + '],\n'
                    for _, symbol, operands, _ in RAW)
    anchor = '  fn "i64" "mdk_process_stream_fd" ["i64", "i64"],'
    patch(name, replace_once(original, anchor, added + anchor))
    save('scratch_patches', files=patches, raw_signatures={raw: signature for raw, _, _, signature in RAW})

    def run(command, cwd, label, timeout=240):
        result = subprocess.run(command, cwd=cwd, capture_output=True, timeout=timeout,
                                env=dict(os.environ, MEDAKA_STRICT='1', MEDAKA_ROOT=str(scratch if cwd == scratch else root),
                                         MEDAKA=str((scratch if cwd == scratch else root) / 'medaka'),
                                         MEDAKA_EMITTER=str((scratch if cwd == scratch else root) / 'medaka_emitter')))
        (out / (label + '.stdout')).write_bytes(result.stdout)
        (out / (label + '.stderr')).write_bytes(result.stderr)
        require(label, result.returncode == 0, argv=command, rc=result.returncode,
                stdout_sha256=hashlib.sha256(result.stdout).hexdigest(), stderr_hex=result.stderr.hex())
        return result

    # Format/lint the changed scratch declarations before baking their fingerprint.
    touched = [scratch / p for p in ('stdlib/runtime.mdk', 'compiler/backend/extern_catalog.mdk',
                                      'compiler/backend/llvm_emit_expr.mdk', 'compiler/backend/llvm_preamble.mdk',
                                      'compiler/types/runtime_abi_data.mdk')]
    touched += sorted((scratch / (PREFIX + 'stdio_transport_cases')).glob('*.mdk'))
    for index, path in enumerate(touched):
        for verb in ('fmt', 'lint'):
            command = [str(root / 'medaka'), verb] + (['--write'] if verb == 'fmt' else []) + [str(path)]
            # The source compiler stays fresh; scratch is deliberately different.
            run(command, root, 'scratch-' + verb + '-' + str(index))
    save('formatted_scratch_pins', sha256={str(p.relative_to(scratch)): digest(p) for p in touched})
    # The frozen seed does not know the extra catalog rows. Bootstrap a bridge
    # emitter against the original declarations before exposing the new externs.
    # The bridge CLI is never used, so building it would repeat a full compiler
    # build without contributing to the private emitter or its observations.
    runtime_declarations = scratch / 'stdlib/runtime.mdk'
    private_declarations = runtime_declarations.read_text()
    runtime_declarations.write_text((root / 'stdlib/runtime.mdk').read_text())
    run(['sh', str(scratch / 'test/bootstrap_from_seed.sh'),
         str(scratch / 'medaka_emitter'), 'tolerant'], scratch, 'bridge-bootstrap', timeout=600)
    runtime_declarations.write_text(private_declarations)
    # This CLI only drives the builds below; the emitter and observed target
    # binaries retain their normal optimization settings.
    run(['make', '-C', str(scratch), 'CLI_OPT=-O0', 'medaka'], scratch, 'scratch-build', timeout=600)
    save('scratch_toolchain_pins', sha256={p: digest(scratch / p) for p in (
        'medaka', 'medaka_emitter', '.medaka.srcstamp', '.medaka_emitter.srcstamp') if (scratch / p).exists()})

    # Reuse all fixed-site owner controls and the legacy reader's partial-read and UTF-8 controls.
    legacy_command = [sys.executable, str(root / (PREFIX + 'stdio_lease_probe.py')),
                      '--root', str(root), '--out', str(out / 'legacy')]
    legacy = subprocess.run(legacy_command, cwd=root, capture_output=True, timeout=240,
                            env=dict(os.environ, MEDAKA_STRICT='1'))
    (out / 'legacy.stdout').write_bytes(legacy.stdout)
    (out / 'legacy.stderr').write_bytes(legacy.stderr)
    require('legacy_controls', legacy.returncode == 77 and not legacy.stderr,
            argv=legacy_command, rc=legacy.returncode, stderr_hex=legacy.stderr.hex())

    # Runtime and owner transformation is shared with the legacy observer above.
    for name in ('stdio_lease_runtime.c', 'stdio_lease_process.c'):
        shutil.copy2(out / 'legacy' / name, out / name)
    target = scratch / (PREFIX + 'stdio_transport_cases/door.mdk')
    reference = out / 'reference'
    run([str(scratch / 'medaka'), 'build', '--no-confine', '--keep-ir', str(target), '-o', str(reference)], scratch, 'target-build')
    ir = Path(str(reference) + '.ll')
    compiled = out / 'compiled-transport'
    command = ['clang', '-O1', '-std=c11', '-DMDK_PROCESS_TESTING', '-ffunction-sections', '-fdata-sections',
               '-I' + str(out), '-I' + str(root / 'runtime'), str(root / (PREFIX + 'stdio_transport_fixture.c')),
               str(ir), '-Wl,--gc-sections', '-lgc', '-lm', '-pthread', '-o', str(compiled)]
    run(command, out, 'target-link')
    save('compiled_target_pins', ir_sha256=digest(ir), reference_sha256=digest(reference),
         binary_sha256=digest(compiled), clang_version=subprocess.check_output(['clang', '--version'], text=True),
         scope='Compiler-produced IR is linked byte-identically; the C wrapper has no target byte-transfer loop.')

    cases = []

    def case(name, endpoint='valid', mutation='none', swap=False):
        descriptors = []
        sockets = []

        def pipe():
            a, b = os.pipe()
            descriptors.extend((a, b))
            return a, b

        inp, writer = pipe()
        reader, output = pipe()
        report_read, report_write = pipe()
        control_read, control_write = pipe()
        replacement_read, replacement_write = pipe()
        os.set_blocking(inp, False)
        os.set_blocking(output, False)
        os.set_blocking(replacement_read, False)
        os.write(replacement_write, REPLACEMENT)
        child_in, child_out, child_err = inp, output, subprocess.PIPE
        if endpoint == 'blocking-input':
            os.set_blocking(inp, True)
        elif endpoint == 'blocking-output':
            os.set_blocking(output, True)
        elif endpoint == 'wrong-input-direction':
            child_in = writer
            os.set_blocking(writer, False)
        elif endpoint == 'wrong-output-direction':
            child_out = reader
            os.set_blocking(reader, False)
        elif endpoint in ('regular-input', 'directory-input'):
            path = out if endpoint == 'directory-input' else out / 'regular-input'
            if endpoint == 'regular-input':
                path.write_bytes(FIRST)
            child_in = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
            descriptors.append(child_in)
        elif endpoint == 'socket-input':
            sockets.extend(socket.socketpair())
            child_in = sockets[0].fileno()
            os.set_blocking(child_in, False)
        elif endpoint == 'shared-stderr':
            child_err = output
        elif endpoint == 'shared-endpoints':
            child_out = writer
            os.set_blocking(writer, False)
        elif endpoint == 'named-fifo-input':
            path = out / 'named-fifo'
            os.mkfifo(path)
            child_in = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
            descriptors.append(child_in)
        before_flags = [os.get_blocking(fd) for fd in (inp, output)]
        before_identity = [(os.fstat(fd).st_dev, os.fstat(fd).st_ino) for fd in (inp, output)]
        child_descriptors = [(os.fstat(fd).st_dev, os.fstat(fd).st_ino, fcntl.fcntl(fd, fcntl.F_GETFL))
                             for fd in (child_in, child_out)]
        environment = dict(os.environ, TRANSPORT_REPORT_FD=str(report_write), TRANSPORT_CONTROL_FD=str(control_read),
                           TRANSPORT_MUTATION=mutation, TRANSPORT_REPLACEMENT_FD=str(replacement_read),
                           LEASE_CONTROL_FD=str(control_read))
        if swap:
            environment['TRANSPORT_SWAP'] = '1'
        process = None
        events, stages, wire, pending, descriptor_observations = [], [], b'', b'', []
        started = time.monotonic()
        try:
            process = subprocess.Popen([str(compiled)], stdin=child_in, stdout=child_out, stderr=child_err,
                                       pass_fds=(report_write, control_read, replacement_read), env=environment)
            os.close(report_write)
            descriptors.remove(report_write)
            deadline = started + 15
            while process.poll() is None:
                if time.monotonic() > deadline:
                    raise RuntimeError('observer deadline: ' + name)
                readable, _, _ = select.select([report_read, reader], [], [], 0.1)
                if reader in readable:
                    wire += os.read(reader, 65536)
                if report_read not in readable:
                    continue
                pending += os.read(report_read, 65536)
                while b'\n' in pending:
                    line, pending = pending.split(b'\n', 1)
                    event = json.loads(line)
                    events.append(event)
                    if event['name'] == 'stage':
                        stage = event['value']
                        stages.append(stage)
                        observed = []
                        endpoint_facts = []
                        for fd in (0, 1, 2):
                            path = Path('/proc') / str(process.pid) / 'fd' / str(fd)
                            info = (path.parent.parent / 'fdinfo' / str(fd)).read_text()
                            flags = int(next(line.split()[1] for line in info.splitlines()
                                             if line.startswith('flags:')), 8) & ~os.O_CLOEXEC
                            st = path.stat()
                            if fd < 2:
                                observed.append((st.st_dev, st.st_ino, flags))
                            endpoint_facts.append(dict(dev=st.st_dev, ino=st.st_ino, mode=stat.S_IFMT(st.st_mode),
                                                       flags=flags, link=os.readlink(path)))
                        descriptor_observations.append(dict(stage=stage, actual=observed,
                                                            endpoint_facts=endpoint_facts,
                                                            unchanged=observed == child_descriptors))
                        if stage == 2:
                            os.write(writer, FIRST)
                        elif stage == 3:
                            os.write(writer, SECOND)
                        elif stage == 4:
                            os.close(writer)
                            descriptors.remove(writer)
                            os.close(replacement_write)
                            descriptors.remove(replacement_write)
                        os.write(control_write, b'R')
                    elif event['name'] == 'read_ready':
                        os.write(control_write, b'R')
            stdout, stderr = process.communicate(timeout=2)
            while select.select([report_read], [], [], 0)[0]:
                chunk = os.read(report_read, 65536)
                if not chunk:
                    break
                pending += chunk
            events.extend(json.loads(line) for line in pending.splitlines())
            os.set_blocking(reader, False)
            while True:
                try:
                    chunk = os.read(reader, 65536)
                except BlockingIOError:
                    break
                if not chunk:
                    break
                wire += chunk
            flags = [os.get_blocking(inp), os.get_blocking(output)]
            os.set_blocking(inp, False)
            remaining = b''
            while True:
                try:
                    chunk = os.read(inp, 65536)
                except BlockingIOError:
                    break
                if not chunk:
                    break
                remaining += chunk
            # Restore only the observer's temporary nonblocking inspection flag.
            os.set_blocking(inp, before_flags[0])
            identity = [(os.fstat(fd).st_dev, os.fstat(fd).st_ino) for fd in (inp, output)]
            row = save(name, case=True, endpoint=endpoint, mutation=mutation, swap=swap,
                       rc=process.returncode, stderr_hex=(stderr or b'').hex(), wire_hex=wire.hex(),
                       remaining_hex=remaining.hex(), stages=stages, events=events,
                       borrowed_flags_unchanged=flags == before_flags,
                       borrowed_identity_unchanged=identity == before_identity,
                       borrowed_descriptor_observations=descriptor_observations,
                       waited=True, seconds=time.monotonic() - started)
            (out / (name + '.wire')).write_bytes(wire)
            (out / (name + '.remaining')).write_bytes(remaining)
            (out / (name + '.events.json')).write_text(json.dumps(events, indent=2) + '\n')
            cases.append(name)
            return row
        finally:
            if process is not None and process.poll() is None:
                process.kill()
                process.communicate(timeout=2)
            for fd in descriptors:
                os.close(fd)
            for sock in sockets:
                sock.close()

    def values(row, name):
        return [event['value'] for event in row['events'] if event['name'] == name]

    def clean(row):
        return (row['rc'] == 0 and not row['stderr_hex'] and row['borrowed_flags_unchanged']
                and row['borrowed_identity_unchanged'] and values(row, 'live_handles') == [0]
                and values(row, 'fd_delta') == [0] and values(row, 'compiled_main_returned') == [0]
                and values(row, 'borrowed_flags') == [1, 1] and values(row, 'owner_thread_joined') == [1]
                and row['borrowed_descriptor_observations']
                and all(item['unchanged'] for item in row['borrowed_descriptor_observations']))

    row = case('compiled_bytes')
    require('compiled_bytes_exact', clean(row) and row['stages'] == [1, 2, 3, 4, 5]
            and row['wire_hex'] == (FIRST + SECOND).hex() and not row['remaining_hex']
            and values(row, 'transport_read') == [3, 4, 0]
            and values(row, 'transport_write') == [1, 2, 1, 3]
            and values(row, 'legacy_read_denied') == [1]
            and values(row, 'acquired') == [1, 2] and values(row, 'released') == [1, 2])
    row = case('replaced_pin', swap=True)
    require('replaced_pin_rejected', clean(row) and row['wire_hex'] == FIRST.hex()
            and row['remaining_hex'] == SECOND.hex() and len(values(row, 'pin_replaced')) == 1)
    for endpoint in ('blocking-input', 'blocking-output', 'wrong-input-direction', 'wrong-output-direction',
                     'regular-input', 'directory-input', 'socket-input', 'named-fifo-input', 'shared-stderr',
                     'shared-endpoints'):
        row = case('reject_' + endpoint, endpoint=endpoint)
        require('endpoint_rejected_' + endpoint, clean(row) and row['stages'] == [9]
                and not row['wire_hex'] and not row['remaining_hex'] and not values(row, 'acquired'))
    row = case('identity_disabled', mutation='identity', swap=True)
    require('identity_counterexample', clean(row) and row['wire_hex'] == (FIRST + REPLACEMENT).hex()
            and row['remaining_hex'] == SECOND.hex())
    row = case('bytes_disabled', mutation='bytes')
    corrupt = bytes([FIRST[0] ^ 1]) + FIRST[1:] + bytes([SECOND[0] ^ 1]) + SECOND[1:]
    require('byte_counterexample', clean(row) and row['wire_hex'] == corrupt.hex()
            and row['wire_hex'] != (FIRST + SECOND).hex())
    row = case('reader_exclusion_disabled', mutation='legacy-read')
    require('reader_exclusion_counterexample', row['rc'] == 1 and values(row, 'legacy_read_denied') == []
            and any(event['name'] == 'read_result' and event['some'] == 1 and event['hex'] == '00'
                    for event in row['events']) and row['remaining_hex'] == ''
            and b'[E-PANIC]: legacy reader consumed input' in bytes.fromhex(row['stderr_hex'])
            and not row['wire_hex'] and row['waited'],
            limitation='The legacy stdio reader prefetched all three pending bytes while returning only NUL.')
    progress_target = scratch / (PREFIX + 'stdio_transport_cases/progress.mdk')
    progress_reference = out / 'progress-reference'
    run([str(scratch / 'medaka'), 'build', '--keep-ir', str(progress_target), '-o', str(progress_reference)],
        scratch, 'progress-build')
    progress_binary = out / 'progress-compiled'
    command[-7] = str(Path(str(progress_reference) + '.ll'))
    command[-1] = str(progress_binary)
    run(command, out, 'progress-link')
    save('progress_artifact_pins', sha256={p.name: digest(p) for p in (progress_reference, Path(str(progress_reference) + '.ll'), progress_binary)})

    def progress_case(binary, label, should_pass):
        inp, writer = os.pipe()
        reader, output = os.pipe()
        report_read, report_write = os.pipe()
        control_read, control_write = os.pipe()
        replacement_read, replacement_write = os.pipe()
        next_reader, next_output = os.pipe()
        fds = [inp, writer, reader, output, report_read, report_write, control_read,
               control_write, replacement_read, replacement_write, next_reader, next_output]
        os.set_blocking(next_output, False)
        os.set_blocking(writer, False)
        os.set_blocking(inp, False)
        os.set_blocking(output, False)
        capacity = fcntl.fcntl(output, fcntl.F_GETPIPE_SZ)
        env = dict(os.environ, TRANSPORT_REPORT_FD=str(report_write),
                   TRANSPORT_CONTROL_FD=str(control_read), TRANSPORT_MUTATION='none',
                   TRANSPORT_REPLACEMENT_FD=str(replacement_read), LEASE_CONTROL_FD=str(control_read),
                   TRANSPORT_REPLACEMENT_OUT_FD=str(next_output), TRANSPORT_INJECT_EINTR='1')
        process = subprocess.Popen([str(binary)], stdin=inp, stdout=output,
                                   stderr=subprocess.PIPE, pass_fds=(report_write, control_read, replacement_read, next_output),
                                   env=env, restore_signals=False)
        os.close(report_write)
        fds.remove(report_write)
        os.close(output)
        fds.remove(output)
        events, pending, wire, prefix, cancelled_prefix, error_prefix = [], b'', b'', None, None, None
        drain = False
        sent, sending, input_wire = 0, False, b''
        stage_times = {}
        payload = bytes(x % 251 for x in range(200000))
        deadline = time.monotonic() + (15 if should_pass else 2)
        timed_out, over_limit = False, False
        try:
            while process.poll() is None:
                if time.monotonic() > deadline:
                    process.kill()
                    timed_out = True
                    break
                readable, writable, _ = select.select([report_read] + ([reader] if drain else []),
                                                        [writer] if sending else [], [], 0.1)
                if writer in writable:
                    sent += os.write(writer, payload[sent:sent + 4096])
                    sending = sent < len(payload)
                if reader in readable:
                    wire += os.read(reader, 65536)
                    if not should_pass and len(wire) > 1000000:
                        process.kill()
                        over_limit = True
                        break
                if report_read not in readable:
                    continue
                pending += os.read(report_read, 65536)
                while b'\n' in pending:
                    line, pending = pending.split(b'\n', 1)
                    item = json.loads(line)
                    events.append(item)
                    if item['name'] != 'stage':
                        continue
                    stage = item['value']
                    stage_times[stage] = time.monotonic()
                    if stage == 11:
                        sending = True
                        drain = True
                    elif stage == 19:
                        while select.select([reader], [], [], 0)[0]:
                            wire += os.read(reader, 65536)
                        input_wire, wire, drain = wire, b'', False
                    elif stage >= 300000:
                        error_prefix = stage - 300000
                    elif stage >= 200000:
                        wire += os.read(reader, 65536)
                        cancelled_prefix = stage - 200000
                        drain = True
                    elif stage >= 100000:
                        wire += os.read(reader, 65536)
                        prefix = stage - 100000
                        drain = True
                    elif stage == 14:
                        while select.select([reader], [], [], 0)[0]:
                            wire += os.read(reader, 65536)
                        drain = False
                    elif stage == 15:
                        while select.select([reader], [], [], 0)[0]:
                            wire += os.read(reader, 65536)
                        os.close(reader)
                        fds.remove(reader)
                        drain = False
                    elif stage == 12:
                        os.close(writer)
                        fds.remove(writer)
                    elif stage == 18:
                        reader = next_reader
                        drain = True
                    os.write(control_write, b'R')
            _, stderr = process.communicate(timeout=2)
            while select.select([report_read], [], [], 0)[0]:
                chunk = os.read(report_read, 65536)
                if not chunk:
                    break
                pending += chunk
            events.extend(json.loads(line) for line in pending.splitlines())
            if drain:
                os.set_blocking(reader, False)
                while True:
                    try:
                        chunk = os.read(reader, 65536)
                    except BlockingIOError:
                        break
                    if not chunk:
                        break
                    wire += chunk
            (out / (label + '.wire')).write_bytes(wire)
            (out / (label + '.events.json')).write_text(json.dumps(events, indent=2) + '\n')
            expected = payload
            (out / (label + '-input-echo.wire')).write_bytes(input_wire)
            fair_index = next((i for i, e in enumerate(events)
                               if e['name'] == 'stage' and e['value'] == 13), -1)
            fair = (fair_index > 0 and events[fair_index - 1]['name'] == 'transport_write' and
                    fair_index + 1 < len(events) and events[fair_index + 1]['name'] == 'transport_write')
            elapsed = stage_times.get(100000 + (prefix or 0), 0) - stage_times.get(19, 0)
            observed = dict(rc=process.returncode, stderr_hex=stderr.hex(), capacity=capacity,
                            deadline_seconds=elapsed, sustained_fairness=fair,
                            committed_prefix=prefix, cancelled_prefix=cancelled_prefix, error_prefix=error_prefix, wire_length=len(wire), wire_sha256=hashlib.sha256(wire).hexdigest(),
                            events=events, waited=True)
            observed['timed_out'] = timed_out
            observed['over_limit'] = over_limit
            save(label + '_observed', **observed)
            passed = (process.returncode == 0 and not stderr and
                    capacity < len(expected) and sent == len(expected) and input_wire == expected and
                    0.06 <= elapsed < 1.0 and fair and
                    all(0 <= e['value'] <= 4096 for e in events if e['name'] in ('transport_read', 'transport_write')) and
                    prefix == capacity and cancelled_prefix == capacity and error_prefix > 0 and wire == expected * 3 and
                    [e['value'] for e in events if e['name'] == 'stage'] == [10, 11, 19, 100000 + prefix, 13, 14, 200000 + cancelled_prefix, 16, 15, 300000 + error_prefix, 12, 18] and
                    [e['value'] for e in events if e['name'] == 'injected_eintr'] == [1] and
                    [e['value'] for e in events if e['name'] == 'live_handles'] == [0] and
                    [e['value'] for e in events if e['name'] == 'fd_delta'] == [0] and
                    [e['value'] for e in events if e['name'] == 'owner_thread_joined'] == [1])
            require(label + '_assertion', passed == should_pass, passed=passed)
            if label == 'offset_replay':
                require('offset_replay_detected', prefix is not None and prefix != capacity and
                        wire[:min(len(wire), len(expected))] != expected[:min(len(wire), len(expected))])
            elif label == 'stop_disabled':
                require('stop_disabled_detected', process.returncode == 1 and b'cancel precedence' in stderr)
            elif label == 'missing_yield':
                require('missing_yield_detected', timed_out and not fair)
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate(timeout=2)
            for fd in fds:
                os.close(fd)

    progress_case(progress_binary, 'progress', True)
    adapter = scratch / (PREFIX + 'stdio_transport_cases/transport_async.mdk')
    original_adapter = adapter.read_text()
    mutants = {
        'offset_replay': replace_once(original_adapter,
                                      'writeFrom lease bytes deadline token (offset + n))',
                                      'writeFrom lease bytes deadline token n)'),
        'stop_disabled': replace_once(original_adapter, 'True => Some True',
                                      'True => if Deadline.expiredNow deadline then Some False else None'),
        'missing_yield': original_adapter[:original_adapter.index('writeUntil lease bytes deadline token =')] +
            """writeUntil lease bytes deadline token = liftIO (_ => spin 0)
  where
    spin offset = match stop deadline token
      Some True => Ok (WriteCancelled offset)
      Some False => Ok (WriteTimedOut offset)
      None => if offset == B.length bytes then Ok (Written offset)
        else match tryWrite lease bytes offset (min 4096 (B.length bytes - offset))
          Ok (Committed n) => spin (offset + n)
          Ok WriteWouldBlock => spin offset
          Err err => Err (err, offset)
""",
    }
    try:
        for name, mutant in mutants.items():
            adapter.write_text(mutant)
            reference = out / (name + '-reference')
            binary = out / (name + '-compiled')
            run([str(scratch / 'medaka'), 'build', '--keep-ir', str(progress_target), '-o', str(reference)],
                scratch, name + '-build')
            command[-7] = str(Path(str(reference) + '.ll'))
            command[-1] = str(binary)
            run(command, out, name + '-link')
            save(name + '_artifact_pins', sha256={p.name: digest(p) for p in (reference, Path(str(reference) + '.ll'), binary)})
            progress_case(binary, name, False)
    finally:
        adapter.write_text(original_adapter)
    save('qualification', status='TRANSPORT_DOOR_ONLY', exit_code=0, transport_qualified=True,
         lease_qualified=False, production_boundary_qualified=False, cases=cases,
         bounds=dict(live_handles=1, owned_pins=2, read_bytes_per_call=4096, write_bytes_per_call=4096,
                     byte_syscalls_per_operation=1, endpoint_validation_syscalls=8,
                     endpoint_checks_per_operation=2, observer_case_seconds=15),
         limitations=['EINTR is injected at the syscall result; a delivered signal is not exercised.',
                      'No complete admission/history, legacy-output, resolver/NSS or descendant containment proof.',
                      'Linux anonymous pipes only; descriptor identity assumes no hostile concurrent fd mutation.',
                      'The reader mutation aborts with a live lease; waiting reclaims its process resources.'])
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (RuntimeError, OSError, ValueError, subprocess.SubprocessError) as error:
        print('transport observer failed: ' + str(error), file=sys.stderr)
        sys.exit(1)
