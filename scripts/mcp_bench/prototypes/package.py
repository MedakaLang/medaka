"""Assemble prototypes around an unchanged, already extracted distribution."""
import json
import os
from pathlib import Path
import shutil
import subprocess

from external import digest


IDENTITY = 'medaka-lang.dev/identity'


def ask(worker, method, params):
    """One request to a fresh `medaka mcp`, for facts recorded at assembly."""
    message = {'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params}
    env = {key: value for key, value in os.environ.items() if key != 'MEDAKA_ROOT'}
    done = subprocess.run([str(worker), 'mcp'], input=json.dumps(message) + '\n', env=env,
                          capture_output=True, text=True, timeout=60, check=True)
    return json.loads(done.stdout.splitlines()[0])['result']


def assemble(candidate, toolchainManifest, docs, destination):
    dest = Path(destination)
    dest.mkdir(parents=True, exist_ok=True)
    source = Path(toolchainManifest['bundle'])
    shutil.copytree(source, dest / 'toolchain')
    (dest / 'docs').mkdir()
    for path in docs:
        shutil.copy2(path, dest / 'docs' / Path(path).name)
    root = Path(__file__).parent
    if candidate == 'python':
        shutil.copy2(root / 'external.py', dest / 'external.py')
    elif candidate == 'medaka':
        shutil.copy2(toolchainManifest['supervisor'], dest / 'supervisor')
    else:
        raise ValueError('unknown candidate')
    worker = dest / 'toolchain' / 'medaka'
    result = {'candidate': candidate, 'worker': str(worker.resolve()), 'sha256': digest(worker),
              'identity_provenance': 'inferred', 'matching': 'unavailable'}
    if candidate == 'medaka':
        hello = ask(worker, 'initialize', {'_meta': {IDENTITY: True}})
        result.update(version=hello['serverInfo']['version'], size=worker.stat().st_size,
                      build=hello['_meta'][IDENTITY]['build'])
        (dest / 'tools.json').write_text(json.dumps(ask(worker, 'tools/list', {})) + '\n')
    (dest / 'manifest.json').write_text(json.dumps(result, indent=2) + '\n')
    return result
