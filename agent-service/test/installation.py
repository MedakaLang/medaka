"""Checks of `agent-service/install.sh` and of the client wrapper that finds what it installed.

    installation.py <extracted distribution> <checkout> [scenario ...]

Every scenario has its own home directory. Nothing is read from or written to
the real one.
"""
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import traceback

from offline import offline
from supervise import Client, said_by, text


class Bench:
    def __init__(self, tmp, bundle, checkout):
        self.tmp, self.bundle = tmp, bundle
        self.home = tmp / "a home, with 'quotes'"
        self.home.mkdir()
        self.prefix = self.home / '.local/share/medaka-agent-service'
        self.wrapper = [str(checkout / 'scripts/medaka-mcp-wrapper.sh')]
        self.project = tmp / 'project'
        (self.project / '.git').mkdir(parents=True)
        (self.project / '.git/HEAD').write_text('ref: refs/heads/main\n')

    def env(self, **more):
        kept = {key: value for key, value in os.environ.items()
                if not key.startswith(('MEDAKA_', 'XDG_', 'CLAUDE_'))}
        return {**kept, 'HOME': str(self.home), **more}

    def installer(self, *args, bundle=None, **how):
        script = (bundle or self.bundle) / 'agent-service/install.sh'
        return subprocess.Popen(['sh', str(script), *args], cwd=self.tmp, env=self.env(), text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, preexec_fn=offline, **how)

    def install(self, *args, bundle=None):
        """The installer's exit status and everything it said."""
        process = self.installer(*args, bundle=bundle)
        out, err = process.communicate(timeout=120)
        return process.returncode, out + err

    def installed(self):
        code, said = self.install()
        assert code == 0, said
        return (self.prefix / 'current').resolve()

    def connect(self):
        """A client that is started the way `.mcp.json` starts one. Its home is the
        user's own, so the wrapper is told to leave their usage record alone."""
        return Client(None, self.project, command=self.wrapper, PREFIX=self.prefix,
                      environment={'MEDAKA_NO_USAGE_RECORD': '1'})

    def broken(self, part, content):
        """The distribution with one file replaced, or left out."""
        copy = self.tmp / f'broken-{len(list(self.tmp.iterdir()))}'
        shutil.copytree(self.bundle, copy)
        (copy / part).unlink()
        if content is not None:
            (copy / part).write_text(content)
            (copy / part).chmod(0o755)
        return copy

    def run_wrapper(self, *args):
        return subprocess.run([*self.wrapper, *args], cwd=self.project, stdin=subprocess.DEVNULL,
                              env=self.env(CLAUDE_PROJECT_DIR=str(self.project)),
                              capture_output=True, text=True, timeout=30)


def executable(pid):
    return Path(os.readlink(f'/proc/{pid}/exe'))


def fresh_install(bench):
    """The default place, offline: everything needed, no Python, and a client that finds it."""
    install = bench.installed()
    assert install.parent == bench.prefix.resolve() / 'versions', install
    assert {p.name for p in install.iterdir()} == {'supervisor', 'toolchain', 'manifest.json', 'tools.json', 'docs'}
    assert {p.name for p in (install / 'docs').iterdir()} == {
        'release.json', 'diagnostic-codes.md', 'spec', 'stdlib', 'guide', 'advanced', 'reference'}
    assert not [p for p in install.rglob('*') if p.suffix == '.py' or p.is_symlink()]
    compiler = install / 'toolchain/medaka'
    manifest = json.loads((install / 'manifest.json').read_text())
    assert manifest['size'] == compiler.stat().st_size and len(manifest['build']) == 64, manifest
    client = bench.connect()
    hello = client.request('initialize', {'protocolVersion': '2025-06-18'})['result']
    assert hello['serverInfo'] == {'name': 'medaka-supervisor', 'version': manifest['version']}, hello
    assert executable(client.process.pid) == install / 'supervisor'
    assert said_by(client.tool('medaka_check', source='main = 1')) == 'installed'
    found = client.tool('medaka_search', query='nub')['structuredContent']
    assert found['hits'][0]['id'] == 'list.unique', found
    assert (found['docs']['source'], found['docs']['version']) == ('installed', manifest['version']), found['docs']
    client.finish()


def update_while_connected(bench):
    """A connection keeps its files through an update; the next one gets the new ones."""
    old = bench.installed()
    before = bench.connect()
    before.request('initialize', {})
    new = bench.installed()
    assert new != old and old.is_dir()
    # The compiler is first started here, after the switch.
    assert said_by(before.tool('medaka_check', source='main = 1')) == 'installed'
    worker, = before.status(bench.project)['workers']
    assert executable(worker['pid']) == old / 'toolchain/medaka'
    after = bench.connect()
    after.request('initialize', {})
    assert executable(after.process.pid) == new / 'supervisor'
    before.finish()
    after.finish()
    code, said = bench.install('--prune')
    assert code == 0 and str(old) in said, said
    assert list((bench.prefix / 'versions').iterdir()) == [new]
    client = bench.connect()
    client.request('initialize', {})
    client.finish()


def failed_install(bench):
    """Whatever goes wrong, the installation before it stays in use and nothing is left behind."""
    good = bench.installed()

    def unchanged(code, said, why):
        assert code != 0 and why in said and 'is as it was' in said, (code, said)
        assert (bench.prefix / 'current').resolve() == good
        assert list((bench.prefix / 'versions').iterdir()) == [good]
        assert {p.name for p in bench.prefix.iterdir()} == {'versions', 'current'}

    for part, content, why in (
            ('medaka_emitter', None, 'it has no medaka_emitter'),
            ('medaka', '#!/bin/sh\nexit 1\n', 'does not run'),
            ('agent-service/supervisor', '#!/bin/sh\necho broken >&2\n', 'did not answer a test question'),
            ('agent-service/docs/release.json', None, 'it has no agent-service/docs/release.json'),
            ('agent-service/docs/stdlib/inventory.json', '[{', 'did not answer a test question'),
            ('agent-service/describe.mdk', 'main = panic "no"\n', 'could not be described')):
        unchanged(*bench.install(bundle=bench.broken(part, content)), why)
    process = bench.installer(bundle=bench.broken('agent-service/supervisor', '#!/bin/sh\nexec sleep 300\n'))
    end = time.monotonic() + 30
    while not list(bench.prefix.glob('versions/.new.*/work/out')):
        assert time.monotonic() < end and process.poll() is None
        time.sleep(0.02)
    process.send_signal(signal.SIGTERM)
    out, err = process.communicate(timeout=30)
    unchanged(process.returncode, out + err, 'nothing was installed')
    # Something that is not a link is in the way of the switch.
    other = bench.tmp / 'other'
    (other / 'current').mkdir(parents=True)
    code, said = bench.install('--prefix', str(other))
    assert code != 0 and not list((other / 'versions').iterdir()), said
    client = bench.connect()
    client.request('initialize', {})
    client.finish()


def from_checkout(bench):
    """A checkout is packed by its own `make_dist.sh`, and refused when it is not built."""
    root = bench.tmp / 'checkout'
    for part in ('compiler', 'scripts', 'agent-service'):
        (root / part).mkdir(parents=True)
    (root / 'compiler/medaka.toml').write_text('')
    shutil.copy2(bench.bundle / 'agent-service/install.sh', root / 'agent-service/install.sh')
    pack = root / 'scripts/make_dist.sh'
    pack.write_text('echo "missing medaka" >&2\nexit 1\n')
    code, said = bench.install(bundle=root)
    assert code != 0 and 'missing medaka' in said and not (bench.prefix / 'current').exists(), said
    pack.write_text(f"tar -C '{bench.bundle.parent}' -cf - '{bench.bundle.name}' | gzip -1 > \"$1/medaka-1.tar.gz\"\n")
    code, said = bench.install(bundle=root)
    assert code == 0 and (bench.prefix / 'current/toolchain/medaka').exists(), said


def nothing_installed(bench):
    """Without an installation the wrapper runs the checkout's compiler, and says how to install."""
    missing = bench.run_wrapper()
    assert missing.returncode == 1 and missing.stdout == '', missing
    assert 'no built binary at' in missing.stderr and 'agent-service/install.sh' in missing.stderr, missing
    compiler = bench.project / 'medaka'
    compiler.write_text('#!/bin/sh\necho "$MEDAKA_ROOT|$*"\n')
    compiler.chmod(0o755)
    direct = bench.run_wrapper('--flag')
    assert (direct.returncode, direct.stdout) == (0, f'{bench.project}|mcp --flag\n'), direct
    assert direct.stderr.count('\n') == 1 and 'agent-service/install.sh' in direct.stderr, direct
    # A link whose version is gone is the same as no installation.
    bench.prefix.mkdir(parents=True)
    (bench.prefix / 'current').symlink_to('versions/gone')
    assert bench.run_wrapper().stdout == f'{bench.project}|mcp\n'


SCENARIOS = [fresh_install, update_while_connected, failed_install, from_checkout, nothing_installed]


def main(argv):
    bundle, checkout = (Path(arg).resolve() for arg in argv[:2])
    chosen = [s for s in SCENARIOS if not argv[2:] or s.__name__ in argv[2:]]
    failures = 0
    for scenario in chosen:
        began = time.monotonic()
        with tempfile.TemporaryDirectory(prefix='mcp-install-') as tmp:
            try:
                scenario(Bench(Path(tmp).resolve(), bundle, checkout))
                failure = None
            except Exception:
                failure = traceback.format_exc()
        failures += failure is not None
        print(f"{'FAIL' if failure else 'ok  '} {scenario.__name__} ({time.monotonic() - began:.1f} s): {scenario.__doc__}")
        if failure:
            print(failure)
    print(f'{len(chosen) - failures} of {len(chosen)} installation scenarios passed')
    return 1 if failures or not chosen else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
