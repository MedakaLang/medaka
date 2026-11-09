"""Host flags for the archived native experiment, not compiler build policy."""
import os
import shlex
import subprocess
import sys

def gc_flags():
    try:
        out = subprocess.check_output(['pkg-config', '--cflags', '--libs', 'bdw-gc'], text=True)
        return shlex.split(out)
    except (FileNotFoundError, subprocess.CalledProcessError):
        if sys.platform == 'darwin':
            prefix = subprocess.check_output(['brew', '--prefix', 'bdw-gc'], text=True).strip()
            return ['-I' + prefix + '/include', '-L' + prefix + '/lib', '-lgc']
        return ['-lgc']

def link_flags():
    return gc_flags() + ['-lm', '-lpthread'] + ([] if sys.platform == 'darwin' else ['-ldl'])

def c_flags():
    return shlex.split(os.environ.get('CFLAGS', '')) + gc_flags()
