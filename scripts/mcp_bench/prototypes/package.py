"""Assemble the Python supervisor experiment around an unchanged, already extracted distribution."""
import json
from pathlib import Path
import shutil

from external import digest


def assemble(bundle, destination):
    dest = Path(destination)
    dest.mkdir(parents=True, exist_ok=True)
    shutil.copytree(Path(bundle), dest / 'toolchain')
    shutil.copy2(Path(__file__).parent / 'external.py', dest / 'external.py')
    worker = dest / 'toolchain' / 'medaka'
    result = {'candidate': 'python', 'worker': str(worker.resolve()), 'sha256': digest(worker),
              'identity_provenance': 'inferred', 'matching': 'unavailable'}
    (dest / 'manifest.json').write_text(json.dumps(result, indent=2) + '\n')
    return result
