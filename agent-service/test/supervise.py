"""Independent checks of the installed Medaka supervisor, driven over MCP.

    supervise.py <extracted distribution> <built checkout> [scenario ...]

The distribution's own installer makes each installation. Every scenario has
its own supervisor, denied sockets, and its own scratch checkouts. Most checkouts hold a scripted compiler that hangs, dies or lies on
request; the ones about semantics and staleness hold the real one. Verdicts on
processes read /proc, never the supervisor's word.
"""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import queue
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import traceback

from offline import offline
from processes import alive, await_dead, await_killed

IDENTITY = 'medaka-lang.dev/identity'
PROVENANCE = 'medaka-lang.dev/provenance'

# A compiler that does what the checked "source" says. It records each call it
# receives, so a replayed one is seen.
FAKE = r'''#!%(python)s
import hashlib, json, os, signal, subprocess, sys, time
NAME = %(name)r
if %(fail_first)r and not os.path.exists(__file__ + '.tried'):
    open(__file__ + '.tried', 'w').close()
    sys.exit(7)
HERE = os.path.dirname(os.path.abspath(__file__))
if sys.argv[1] == 'test':
    # A file for this compiler holds one word, what its run is to do, and a number.
    path = sys.argv[-1]
    text = open(path).read()
    word, number = (text.split() + ['1'])[:2]
    number = int(number)
    with open(os.path.join(HERE, 'tests'), 'a') as log:
        log.write(json.dumps({'pid': os.getpid(), 'args': sys.argv[1:-1], 'file': path, 'at': time.monotonic(),
                              'tmp': os.environ['TMPDIR'], 'seed': os.environ['MEDAKA_SEED']}) + '\n')
    if word == 'idle':
        # Needs nothing, so it goes on when its directory is gone.
        time.sleep(300)
    open(os.path.join(os.environ['TMPDIR'], 'left-behind'), 'w').close()
    if word not in ('silent', 'mute'):
        # As the real one: a run that has not finished cannot speak for its emitter.
        done = word not in ('hang', 'stubborn', 'crash')
        with open(os.environ['MEDAKA_TEST_RECORD'], 'w') as record:
            json.dump({'recordVersion': 1, 'file': path, 'finished': done,
                       'selected': {'doctests': 0, 'properties': 0, 'tests': number},
                       'read': [{'path': path, 'sha256': hashlib.sha256(text.encode()).hexdigest()}],
                       'identity': {'build': NAME, 'sources': {'state': %(state)r}, 'emitter': {'state': (%(emitter)r or 'matching') if done else 'unknown'}}}, record)
    if word in ('hang', 'stubborn', 'crash', 'mute'):
        child = subprocess.Popen(['sleep', '300'])
        with open(os.path.join(HERE, 'child'), 'w') as log:
            log.write(str(child.pid))
        if word == 'stubborn':
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
        while word != 'crash':
            time.sleep(300)
    if word == 'crash':
        print('fatal: scripted death', file=sys.stderr, flush=True)
        os.kill(os.getpid(), signal.SIGSEGV)
    if word == 'slow':
        time.sleep(1.5)
    if word == 'long':
        print('x' * 9000000)
    rows = [{'name': 'test %%d' %% n, 'line': n + 1, 'engine': 'native', 'status': 'fail' if word == 'fail' else 'pass',
             'detail': 'scripted ' + 'y' * 3000 if word == 'fail' else None} for n in range(number)]
    print(json.dumps({'doctests': {'examples': []}, 'properties': [], 'tests': rows,
                      'summary': {'passed': 0 if word == 'fail' else number, 'failed': number if word == 'fail' else 0,
                                  'knownRed': 0, 'ok': word != 'fail'}}))
    sys.exit(1 if word == 'fail' else 0)
time.sleep(%(slow_start)r)
def send(value):
    print(json.dumps(value), flush=True)
for line in sys.stdin:
    message = json.loads(line)
    params = message['params']
    identity = {%(key)r: {'build': NAME, 'sources': {'state': %(state)r}}}
    if %(emitter)r:
        identity[%(key)r]['emitter'] = {'state': %(emitter)r}
    reply = {'jsonrpc': '2.0', 'id': message['id']}
    if message['method'] == 'initialize':
        with open(os.path.join(HERE, 'starts'), 'a') as log:
            log.write('%%s %%d\n' %% (NAME, os.getpid()))
        send(dict(reply, result={'protocolVersion': %(protocol)r or params['protocolVersion'], '_meta': identity}))
        continue
    if message['method'] == 'tools/list':
        declares = %(declares)r
        if declares is None:
            send(dict(reply, error={'code': -32601, 'message': 'scripted: no list'}))
        else:
            send(dict(reply, result={'tools': [{'name': tool, 'inputSchema': {'type': 'object', 'properties': {
                key: {'type': 'string'} for key in keys}}} for tool, keys in declares.items()]}))
        continue
    source = params['arguments'].get('source', '')
    with open(os.path.join(HERE, 'calls'), 'a') as log:
        log.write(source + '\n')
    if source in ('hang', 'escape'):
        child = subprocess.Popen(['sleep', '300'], start_new_session=source == 'escape')
        with open(os.path.join(HERE, 'child'), 'w') as log:
            log.write(str(child.pid))
        time.sleep(300)
    if source == 'die-held':
        subprocess.Popen(['sleep', '8'], start_new_session=True)
        sys.exit(3)
    if source == 'die':
        print('fatal: scripted death', file=sys.stderr, flush=True)
        sys.exit(3)
    if source == 'garbage':
        print('not json', flush=True)
        continue
    if source == 'wrong-id':
        send(dict(reply, id=999, result={}))
        continue
    if source == 'both':
        send(dict(reply, result={}, error={'code': 1, 'message': 'x'}))
        continue
    if source == 'refuse':
        send(dict(reply, error={'code': -32601, 'message': 'scripted refusal'}))
        continue
    if source.startswith('slow'):
        time.sleep(1.5)
    if source == 'chatty':
        send({'jsonrpc': '2.0', 'method': 'notifications/message', 'params': {}})
    result = {'content': [{'type': 'text', 'text': NAME + ':' + source}], 'isError': False}
    if source not in ('silent', 'old-stale'):
        result['_meta'] = identity
    if source == 'old-stale':
        result['staleBinary'] = {'message': 'stale'}
    if source == 'environment':
        result['content'][0]['text'] = ' '.join(sorted(k for k in os.environ if k.startswith('MEDAKA')))
    send(dict(reply, result=result))
'''


def held_signals(pid):
    """The signals a process has blocked, and those it ignores, as bit sets."""
    fields = dict(line.split(':\t') for line in Path(f'/proc/{pid}/status').read_text().splitlines() if ':\t' in line)
    return int(fields['SigBlk'], 16), int(fields['SigIgn'], 16)


def fresh():
    """The state a client starts a server in, whatever this driver was started with."""
    offline()
    for number in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(number, signal.SIG_DFL)


def await_file(path, timeout=10):
    end = time.monotonic() + timeout
    while not (path.exists() and path.read_text()):
        assert time.monotonic() < end, f'{path} never appeared'
        time.sleep(0.01)
    return path.read_text()


def put_program(path, content):
    """Writes a program that will be started, by a process of its own.

    Scenarios run on several threads. A child that another thread forks holds a copy
    of every descriptor open here until it calls exec, close-on-exec or not, and a
    file that is open for writing anywhere cannot be started ("text file busy").
    """
    draft = path.with_name(path.name + '.draft')
    if isinstance(content, bytes):
        draft.write_bytes(content)
    else:
        draft.write_text(content)
    subprocess.run(['install', '-m', '755', str(draft), str(path)], check=True)
    draft.unlink()


def copy_program(source, path):
    """Copies a program that will be started, for the reason `put_program` has."""
    subprocess.run(['cp', '-p', str(source), str(path)], check=True)


class Client:
    """One MCP connection. Answers are matched by id, in whatever order."""

    def __init__(self, install, home, environment=None, command=None, **settings):
        env = {key: value for key, value in os.environ.items()
               if not key.startswith('MEDAKA_')}
        env['CLAUDE_PROJECT_DIR'] = str(home)
        # Most scenarios read what an answer holds from its document, which is
        # sent only when asked for. `STRUCTURED=None` leaves the variable unset.
        settings.setdefault('STRUCTURED', 1)
        env.update({'MEDAKA_MCP_' + key: str(value) for key, value in settings.items() if value is not None})
        env.update(environment or {})
        self.started = time.monotonic()
        self.process = subprocess.Popen(command or [str(install / 'supervisor')], cwd=home, env=env, text=True,
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, preexec_fn=fresh)
        self.answers, self.arrived, self.next = {}, threading.Condition(), 0
        self.stray = queue.Queue()
        threading.Thread(target=self.listen, daemon=True).start()

    def listen(self):
        for line in self.process.stdout:
            message = json.loads(line)
            with self.arrived:
                if message.get('id') is None or message['id'] in self.answers:
                    self.stray.put(message)
                self.answers[message.get('id')] = message
                self.arrived.notify_all()

    def write(self, value):
        self.process.stdin.write((value if isinstance(value, str) else json.dumps(value)) + '\n')
        self.process.stdin.flush()

    def send(self, method, params):
        self.next += 1
        self.write({'jsonrpc': '2.0', 'id': self.next, 'method': method, 'params': params})
        return self.next

    def wait(self, call, timeout=30):
        with self.arrived:
            assert self.arrived.wait_for(lambda: call in self.answers, timeout), f'no answer to {call}'
            return self.answers[call]

    def request(self, method, params):
        return self.wait(self.send(method, params))

    def start(self, name, /, **arguments):
        return self.send('tools/call', {'name': name, 'arguments': arguments})

    def tool(self, name, /, **arguments):
        return self.wait(self.start(name, **arguments))['result']

    def check(self, root, source, **more):
        return self.tool('medaka_check', workspace=str(root), source=source, **more)

    def job(self, action, **arguments):
        """The answer about a test job, as its members. Its text must say the same by itself."""
        result = self.tool('medaka_test_job', action=action, **arguments)
        told = result['structuredContent']
        if 'verdict' in told:
            # A job that ran was a call that was done, whatever its verdict.
            assert result['isError'] is False, result
            assert told['verdict'].upper() in text(result) and f"{told['tests']['executed']} executed" in text(result), result
            assert told['partial'] == ('PARTIAL' in text(result)), result
        for remark in told.get('remarks', []):
            assert remark in text(result), result
        return told

    def status(self, root):
        return json.loads(self.tool('medaka_status', workspace=str(root))['content'][0]['text'])

    def finish(self):
        self.process.stdin.close()
        code = self.process.wait(timeout=20)
        errors = self.process.stderr.read()
        assert code == 0 and errors == '', (code, errors)
        assert self.stray.empty(), self.stray.get()


def text(result):
    return '\n'.join(item['text'] for item in result['content'])


def said_by(result):
    return result['_meta'][PROVENANCE]['answeredBy']


def instructed(answer):
    """The handshake tells the client's model what the tools are for, within what a client keeps."""
    told = answer['result']['instructions']
    assert isinstance(told, str) and 0 < len(told) < 4096 and 'medaka_check' in told, answer


class Bench:
    def __init__(self, tmp, bundle, checkout):
        self.tmp, self.bundle, self.checkout = tmp, bundle, checkout

    def install(self, name='install'):
        prefix = self.tmp / name
        subprocess.run(['sh', str(self.bundle / 'agent-service/install.sh'), '--prefix', str(prefix)],
                       check=True, stdout=subprocess.DEVNULL, preexec_fn=offline)
        return (prefix / 'current').resolve()

    def bare(self, name):
        """A compiler checkout with nothing built in it."""
        root = self.tmp / name
        for part in ('.git', 'compiler', 'stdlib'):
            (root / part).mkdir(parents=True)
        (root / '.git/HEAD').write_text('ref: refs/heads/main\n')
        (root / 'compiler/medaka.toml').write_text('')
        (root / 'stdlib/core.mdk').write_text('')
        return root

    def documented(self, name):
        """An unbuilt compiler checkout with this checkout's documents."""
        root = self.bare(name)
        shutil.copytree(self.checkout / 'docs', root / 'docs')
        for part in ('compiler/DIAGNOSTIC-CODES-DESIGN.md', 'compiler/driver/version.mdk'):
            (root / part).parent.mkdir(exist_ok=True)
            shutil.copy2(self.checkout / part, root / part)
        return root

    def build(self, root, name, state='matching', protocol=None, fail_first=False, slow_start=0, emitter=None, declares=None):
        """Puts a scripted compiler in place the way `make medaka` does."""
        new = root / 'medaka.new'
        put_program(new, FAKE % {'python': sys.executable, 'name': name, 'state': state,
                                 'protocol': protocol, 'key': IDENTITY, 'emitter': emitter,
                                 'fail_first': fail_first, 'slow_start': slow_start, 'declares': declares})
        new.rename(root / 'medaka')

    def fake(self, name, **how):
        root = self.bare(name)
        self.build(root, name, **how)
        return root

    def real(self, name):
        """A copy of the built checkout, with its real compiler."""
        root = self.tmp / name
        for part in ('compiler', 'stdlib', 'runtime'):
            shutil.copytree(self.checkout / part, root / part, symlinks=True,
                            ignore=shutil.ignore_patterns('.medaka'))
        # What a compiler reads to judge the emitter's stamp.
        for part in ('test/lib/emitter_fingerprint.sh', 'test/emitter_source_set.awk'):
            (root / part).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(self.checkout / part, root / part)
        (root / '.git').write_text('gitdir: elsewhere\n')
        copy_program(self.checkout / 'medaka', root / 'medaka')
        copy_program(self.checkout / 'medaka_emitter', root / 'medaka_emitter')
        return root


def starts(root):
    return [line.split() for line in (root / 'starts').read_text().splitlines()]


def pids(root):
    return [int(pid) for _, pid in starts(root)]


def calls(root):
    return (root / 'calls').read_text().splitlines()


def runs(root):
    """The test runs that a scripted compiler was started for."""
    return [json.loads(line) for line in (root / 'tests').read_text().splitlines()]


def suite(root, *does):
    """Test files for a scripted compiler, which does what each one says."""
    paths = [root / f'{does.index(what)}-{what.split()[0]}.mdk' for what in does]
    for path, what in zip(paths, does):
        path.write_text(what)
    return [str(path) for path in paths]


# --- scenarios -------------------------------------------------------------

def unbuilt_checkout(bench):
    """Handshake, tools, status and docs with no compiler; then a build, with no reconnect."""
    root = bench.bare('unbuilt')
    client = Client(bench.install(), root)
    instructed(client.request('initialize', {'protocolVersion': '2025-06-18'}))
    tools = client.request('tools/list', {})['result']['tools']
    ready = time.monotonic() - client.started
    assert ready < 2, f'handshake and tool list took {ready:.2f} s'
    names = {tool['name'] for tool in tools}
    assert names == {'medaka_check', 'medaka_find', 'medaka_explain', 'medaka_rename', 'medaka_test',
                     'medaka_status', 'medaka_search', 'medaka_docs', 'medaka_test_job'}, names
    routed = next(tool for tool in tools if tool['name'] == 'medaka_check')['inputSchema']['properties']
    assert {'workspace', 'toolchain', 'file', 'source'} <= set(routed), routed
    assert 'make medaka' in client.status(root)['ownCompiler']
    absent = client.tool('medaka_search', query='filter')
    assert absent['isError'] and absent['structuredContent']['state'] == 'unavailable', absent
    assert 'version.mdk' in text(absent), absent
    refused = client.check(root, 'x')
    assert refused['isError'] and 'make medaka' in text(refused), refused
    baseline = client.check(root, 'main = "x" + 1', toolchain='installed')
    assert 'T-NO-IMPL' in text(baseline) and said_by(baseline) == 'installed', baseline
    assert 'installed release' in text(baseline), baseline
    bench.build(root, 'fresh')
    built = client.check(root, 'x')
    assert text(built) == 'fresh:x' and said_by(built) == 'matching', built
    client.finish()


def documentation(bench):
    """Search with no compiler and no network: whose documents, and which when they differ or are missing."""
    install, root = bench.install(), bench.documented('checkout')
    client = Client(install, bench.bare('bare'))
    client.request('initialize', {'protocolVersion': '2025-06-18'})

    def ask(query, **arguments):
        result = client.tool('medaka_search', query=query, **arguments)
        return result, result['structuredContent']

    own, installed = {'workspace': str(root)}, {'toolchain': 'installed'}
    for where, source, base in ((own, 'checkout', root), (installed, 'installed', install / 'docs')):
        _, found = ask('nub', **where)
        hit = found['hits'][0]
        assert hit['id'] == 'list.unique' and hit['import'] == 'import list.{unique}', hit
        assert (found['docs']['source'], found['docs']['root']) == (source, str(base)), found['docs']
        cited = (base / hit['cite']['file']).read_text().splitlines()[hit['cite']['line'] - 1]
        assert '`unique`' in cited, cited
        assert client.tool('medaka_search', query='zzqx', **where)['structuredContent']['hits'] == []
    assert found['docs']['version'] and found['docs']['build'], found['docs']

    whole = text(client.tool('medaka_docs', id='list.unique', **installed))
    assert 'unique : Ord a => List a -> List a' in whole and '```medaka' in whole, whole

    # One name differs: each side answers from its own, and a page of the old
    # documents does not continue into the new.
    _, page = ask('sort', limit=2, **own)
    listing = root / 'docs/stdlib/inventory.json'
    listing.write_text(listing.read_text().replace('"name":"unique"', '"name":"qqunik"'))
    assert ask('qqunik', **own)[1]['hits'][0]['id'] == 'list.qqunik'
    assert ask('qqunik', **installed)[1]['hits'] == []
    refused, stale = ask('sort', limit=2, after=page['next'], **own)
    assert refused['isError'] and 'stale-continuation' in stale['reason'], refused

    listing.write_text('[{')
    refused, damaged = ask('sort', **own)
    assert refused['isError'] and damaged['state'] == 'unavailable', refused
    assert str(listing) in damaged['reason'] and 'hits' not in damaged, damaged
    shutil.rmtree(install / 'docs')
    refused, gone = ask('sort', **installed)
    assert refused['isError'] and gone['state'] == 'unavailable' and 'hits' not in gone, refused
    client.finish()


def real_semantics(bench):
    """Two real checkouts: only the one whose sources its compiler has is `matching`."""
    a, b = bench.real('real-a'), bench.real('real-b')
    edited = b / 'compiler/tools/mcp.mdk'
    original = edited.read_text()
    edited.write_text(original + '\n-- an edit\n')
    client = Client(bench.install(), a)
    for root, want in ((a, 'matching'), (b, 'stale'), (a, 'matching')):
        for source, bad in (('main = 1 + 2', False), ('main = "x" + 1', True)):
            result = client.check(root, source)
            assert said_by(result) == want, (root, want, result)
            covers = result['_meta'][PROVENANCE]['worker']['sources']['covers']
            assert covers == ['compiler/**/*.mdk', 'stdlib/**/*.mdk'], covers
            assert ('T-NO-IMPL' in text(result)) == bad, result
            assert ('make medaka' in text(result)) == (want == 'stale'), result
            assert 'staleBinary' not in result, result
    # The worker of B read its prelude from edited sources. Undoing the edit
    # does not make that worker a match; the one after it is.
    edited.write_text(original)
    assert said_by(client.check(b, 'main = 1')) == 'stale'
    assert said_by(client.check(b, 'main = 1')) == 'matching'
    client.finish()


def result_forms(bench):
    """The form of the revision asked for, with the document only when it is asked for too, and remarks in every part."""
    root = bench.real('forms')
    wrong = 'main = "x" + 1'
    for number, (revision, worded, asked_for) in enumerate(
            (revision, worded, asked_for)
            for revision, worded in (('2025-11-25', True), ('2025-03-26', False), (None, False))
            for asked_for in (False, True)):
        case = (revision, asked_for)
        document = worded and asked_for
        params = {'protocolVersion': revision} if revision else {}
        client = Client(bench.install(f'install-{number}'), root, STRUCTURED=1 if asked_for else None)
        if revision:
            instructed(client.request('initialize', params))
        else:
            instructed(client.request('initialize', {}))
        through = client.check(root, wrong)
        for tool, asked in (('medaka_search', {'query': 'sort', 'limit': 2}), ('medaka_docs', {'id': 'list.sort'})):
            found = client.tool(tool, toolchain='installed', **asked)
            assert ('structuredContent' in found) == document and len(found['content']) == 1, (case, found)
            if worded:
                assert not text(found).startswith('{') and 'sort' in text(found), (case, found)
                assert ('after: "' in text(found)) == (tool == 'medaka_search'), (case, found)
            if document or not worded:
                answer = found['structuredContent'] if document else json.loads(text(found))
                assert answer['state'] == 'ready' and answer['next' if tool == 'medaka_search' else 'text'], answer
                assert answer['docs']['source'] == 'installed', answer
        client.finish()
        asked = [{'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': params},
                 {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call',
                  'params': {'name': 'medaka_check', 'arguments': {'source': wrong}}}]
        environment = {k: v for k, v in os.environ.items() if k != 'MEDAKA_MCP_STRUCTURED'}
        environment['MEDAKA_ROOT'] = str(root)
        if asked_for:
            environment['MEDAKA_MCP_STRUCTURED'] = '1'
        direct = subprocess.run([str(root / 'medaka'), 'mcp'], input=''.join(json.dumps(m) + '\n' for m in asked),
                                env=environment, capture_output=True, text=True, timeout=60)
        hello, plain = (json.loads(line) for line in direct.stdout.splitlines()[:2])
        instructed(hello)
        plain = plain['result']
        assert ('structuredContent' in plain) == document, (case, plain)
        # A diagnostic is a report, not a call that failed.
        assert plain['isError'] is False and 'T-NO-IMPL' in text(plain), (case, plain)
        assert text(plain).startswith('{') != worded, (case, plain)
        assert {k: v for k, v in through.items() if k != '_meta'} == plain, (case, through, plain)
    for asked_for in (False, True):
        client = Client(bench.install(f'install-late-{asked_for}'), root, STRUCTURED=1 if asked_for else None)
        for revision, worded in ((None, False), ('2025-08-01', True), ('2025-03-26', False)):
            if revision:
                client.request('initialize', {'protocolVersion': revision})
            checked = client.check(root, wrong)
            assert ('structuredContent' in checked) == (worded and asked_for), (revision, asked_for, checked)
            assert text(checked).startswith('{') != worded, (revision, asked_for, checked)
        client.finish()
    (root / 'compiler/tools/mcp.mdk').open('a').write('\n-- an edit\n')
    for asked_for in (False, True):
        client = Client(bench.install(f'install-stale-{asked_for}'), root, STRUCTURED=1 if asked_for else None)
        client.request('initialize', {'protocolVersion': '2025-11-25'})
        stale = client.check(root, wrong)
        said = [line for line in text(stale).splitlines() if line.startswith('[medaka]')]
        assert len(said) == 1 and 'make medaka' in said[0], stale
        if asked_for:
            assert stale['structuredContent']['remarks'] == said, stale
        else:
            assert 'structuredContent' not in stale, stale
        client.finish()


def navigation(bench):
    """A search, and what its handles mean: in one checkout, in another, after its compiler ended, after an edit."""
    def app(name, body):
        root = bench.tmp / name
        root.mkdir()
        (root / 'medaka.toml').write_text(f'[project]\nname = "{name}"\n')
        (root / 'shapes.mdk').write_text(
            f'export interface Area a where\n  area : a -> Int\n\nexport twice : Int -> Int\ntwice n = {body}\n\n'
            'public export data Square = Square Int\n\nimpl Area Square where\n  area (Square n) = n * n\n')
        (root / 'main.mdk').write_text('import shapes.{twice}\n\nmain = twice 2\n')
        return root

    def search(client, root, query):
        found = client.tool('medaka_find', workspace=str(root), query=query)
        rows = found['structuredContent']['symbols']
        assert rows and rows[0]['name'] == query and rows[0]['handle'] in text(found), found
        return rows[0]['handle']

    def refused(result):
        assert result['isError'] and 'belongs to other sources' in text(result) and 'medaka_find' in text(result), result
        return True

    a, b = app('nav-a', 'n + n'), app('nav-b', '2 * n')
    client = Client(bench.install(), a)
    client.request('initialize', {'protocolVersion': '2025-11-25'})
    twice, other = search(client, a, 'twice'), search(client, b, 'twice')
    assert twice != other
    # A handle alone is about the client's own checkout.
    for arguments in ({}, {'workspace': str(a)}):
        used = client.tool('medaka_find', handle=twice, **arguments)
        uses = {(Path(row['uri']).name, row['range']['start']['line']) for row in used['structuredContent']['locations']}
        assert uses == {('shapes.mdk', 3), ('shapes.mdk', 4), ('main.mdk', 0), ('main.mdk', 2)}, used
        assert 'main.mdk' in text(used) and '  3:7  main = twice 2' in text(used), used
        assert ('named no workspace' in text(used)) == (not arguments), used
    impls = client.tool('medaka_find', what='impls', workspace=str(a), handle=search(client, a, 'Area'))
    assert [row['header'] for row in impls['structuredContent']['implementations']] == ['impl Area Square'], impls
    assert 'impl Area Square' in text(impls), impls
    # Another checkout's handle is refused, and the caller told where it is looked up.
    lost = client.tool('medaka_find', what='definition', handle=other)
    assert refused(lost) and f'this is about {a}' in text(lost) and '`workspace`' in text(lost), lost
    assert 'structuredContent' in client.tool('medaka_find', what='definition', workspace=str(b), handle=other)
    # The compiler that gave a handle is gone; the next one never saw it.
    for worker in client.status(a)['workers']:
        if worker['workspace'] == str(a):
            os.kill(worker['pid'], 9)
            await_dead([worker['pid']])
    ended = client.tool('medaka_find', what='definition', workspace=str(a), handle=twice)
    # The supervisor may learn of the death from this call or before it.
    assert 'the next one starts a new compiler process' in text(ended) or refused(ended), ended
    refused(client.tool('medaka_find', what='definition', workspace=str(a), handle=twice))
    again = search(client, a, 'twice')
    assert not client.tool('medaka_find', what='definition', workspace=str(a), handle=again).get('isError')
    (a / 'main.mdk').write_text('import shapes.{twice}\n\nmain = twice 3\n')
    refused(client.tool('medaka_find', what='definition', workspace=str(a), handle=again))
    typo = client.tool('medaka_find', workspace=str(a), querry='twice')
    assert typo['isError'] and '`querry`' in text(typo) and '`query`' in text(typo), typo
    client.finish()
    idle = Client(bench.install('install-idle'), a, IDLE_SECONDS=1)
    idle.request('initialize', {'protocolVersion': '2025-11-25'})
    handle = search(idle, a, 'twice')
    await_dead([worker['pid'] for worker in idle.status(a)['workers']], timeout=8)
    refused(idle.tool('medaka_find', what='definition', handle=handle))
    # A name the compiler does not list is not sent to it: the answer says which it has.
    gone = idle.tool('medaka_references', workspace=str(a), name='twice')
    assert gone['isError'] and 'has no tool `medaka_references` (it has `medaka_check`, `medaka_find`' in text(gone), gone
    idle.finish()


def proposed_edits(bench):
    """A rename: routed to its checkout, a dry run written nowhere and applied by the client, refused once stale."""
    def app(name):
        root = bench.tmp / name
        root.mkdir()
        (root / 'medaka.toml').write_text(f'[project]\nname = "{name}"\n')
        (root / 'shapes.mdk').write_text('export twice : Int -> Int\ntwice n = n + n\n')
        (root / 'main.mdk').write_text('import shapes.{twice}\n\nmain = println "\U0001F600 \\{twice 2}"\n')
        return root

    def apply(answer):
        for entry in answer['structuredContent']['files']:
            path = Path(entry['file'])
            assert hashlib.sha256(path.read_bytes()).hexdigest() == entry['digest'], entry
            rows = path.read_text().split('\n')
            for edit in reversed(entry['edits']):
                start, end = edit['range']['start'], edit['range']['end']
                assert start['line'] == end['line'], edit
                # Columns count UTF-16 code units, two bytes each.
                row = rows[start['line']].encode('utf-16-le')
                rows[start['line']] = (row[:2 * start['character']] + edit['replacement'].encode('utf-16-le')
                                       + row[2 * end['character']:]).decode('utf-16-le')
            path.write_text('\n'.join(rows))

    a, b = app('edits-a'), app('edits-b')
    client = Client(bench.install(), a)
    client.request('initialize', {'protocolVersion': '2025-11-25'})
    handle = client.tool('medaka_find', workspace=str(b), query='twice')['structuredContent']['symbols'][0]['handle']
    before = {path: path.read_text() for root in (a, b) for path in root.iterdir()}
    # A handle alone is about the client's own checkout, which is not where this one is from.
    lost = client.tool('medaka_rename', handle=handle, newName='double')
    assert lost['isError'] and 'belongs to other sources' in text(lost), lost
    clash = client.tool('medaka_rename', workspace=str(b), handle=handle, newName='println')
    assert clash['isError'] and clash['structuredContent']['code'] == 'capture' and 'REFUSED' in text(clash), clash
    # A file under b is enough to say which checkout is meant.
    renamed = client.tool('medaka_rename', file=str(b / 'shapes.mdk'), line=2, symbol='twice', newName='double',
                          dryRun=True)
    assert not renamed.get('isError') and renamed['structuredContent']['new'] == [], renamed
    assert 'incomplete' not in renamed['structuredContent'], renamed
    assert before == {path: path.read_text() for path in before}, 'a proposal was written to disk'
    apply(renamed)
    assert (b / 'main.mdk').read_text() == 'import shapes.{double}\n\nmain = println "\U0001F600 \\{double 2}"\n'
    checked = client.tool('medaka_check', workspace=str(b), paths=[str(b / 'main.mdk'), str(b / 'shapes.mdk')])
    # Files of a project are checked as the project: its files, and the ones with a diagnostic.
    reached = checked['structuredContent']['projects'][0]['files']
    assert sorted(Path(file).name for file in reached) == ['main.mdk', 'shapes.mdk'], checked
    assert checked['structuredContent']['files'] == [] and 'no errors' in text(checked), checked
    stale = client.tool('medaka_rename', workspace=str(b), handle=handle, newName='triple')
    assert stale['isError'] and 'belongs to other sources' in text(stale), stale
    client.finish()


def tools_that_write(bench):
    """A rename and a format write their files, which is no reason to call again; a use is named and shown by its line;
    a check that names no file is of what changed."""
    app = bench.tmp / 'writes'
    app.mkdir()
    (app / 'medaka.toml').write_text('[project]\nname = "writes"\n')
    shapes, main, loose = app / 'shapes.mdk', app / 'main.mdk', app / 'loose.mdk'
    shapes.write_text('export twice : Int -> Int\ntwice n = n + n\n')
    main.write_text('import shapes.{twice}\n\nmain = twice 2\n')
    loose.write_text('main   =   1\n')
    client = Client(bench.install(), app, STRUCTURED=None)
    client.request('initialize', {'protocolVersion': '2025-11-25'})

    def told(result):
        assert not result['isError'] and 'structuredContent' not in result, result
        assert 'changed while this call ran' not in text(result), result
        return text(result)

    def changed(result):
        return [Path(f['path']).name for f in result['_meta'][PROVENANCE]['files'] if f['changedDuringCall']]

    before = {path: path.read_text() for path in (shapes, main, loose)}
    rename = dict(file=str(shapes), name='twice', newName='double')
    planned = client.tool('medaka_rename', dryRun=True, **rename)
    assert 'Would rename' in told(planned) and 'Nothing was written' in told(planned), planned
    looked = client.tool('medaka_check', paths=[str(loose)])
    assert 'Formatted and wrote' not in told(looked) and changed(looked) == [], looked
    assert before == {path: path.read_text() for path in before}, 'a plan or a check wrote to disk'

    renamed = client.tool('medaka_rename', **rename)
    assert 'Files written:' in told(renamed) and changed(renamed) == ['shapes.mdk'], renamed
    assert shapes.read_text() == 'export double : Int -> Int\ndouble n = n + n\n'
    assert main.read_text() == 'import shapes.{double}\n\nmain = double 2\n'

    formatted = client.tool('medaka_check', paths=[str(loose)], fix=True)
    assert 'Formatted and wrote 1 file of 1' in told(formatted) and changed(formatted) == ['loose.mdk'], formatted
    assert loose.read_text() == 'main = 1\n'

    used = client.tool('medaka_find', workspace=str(app), name='double')
    said = told(used)
    assert said.startswith('4 references in 2 files') and 'file://' not in said, used
    for line in ('  1:7  export double : Int -> Int', '  2:0  double n = n + n',
                 '  1:15  import shapes.{double}', '  3:7  main = double 2'):
        assert line in said.splitlines(), (line, used)
    assert 'named no workspace' not in said, used
    # A name alone does not say which checkout is meant.
    assumed = client.tool('medaka_find', name='double')
    assert f'named no workspace, so this is about {app}' in told(assumed), assumed

    def git(*arguments):
        subprocess.run(['git', '-C', str(app), '-c', 'user.name=t', '-c', 'user.email=t@invalid', *arguments],
                       check=True, stdout=subprocess.DEVNULL)

    git('init', '-q')
    git('add', '.')
    git('commit', '-q', '-m', 'start')
    main.write_text('import shapes.{double}\n\nmain = double 3\n')
    since = client.tool('medaka_check', workspace=str(app))
    said = told(since)
    assert 'Changed: main.mdk' in said.splitlines() and 'Checked 1 file' in said, since
    client.finish()


def older_compiler(bench):
    """A checkout whose compiler lacks a tool or an argument is told so; the compiler is not asked."""
    root = bench.fake('older', declares={'medaka_find': ['file'], 'medaka_explain': ['file', 'line', 'col'],
                                         'medaka_check': ['file', 'source']})
    (root / 'f.mdk').write_text('')
    client = Client(bench.install(), root)
    for name, arguments, what in (
            ('medaka_find', {'file': str(root / 'f.mdk'), 'query': 'x'}, '`query`'),
            ('medaka_explain', {'handle': 'a:1:x'}, '`handle`'),
            ('medaka_rename', {'handle': 'a:1:x'}, 'no tool `medaka_rename`')):
        unasked = client.tool(name, workspace=str(root), **arguments)
        assert unasked['isError'] and what in text(unasked), unasked
        assert 'make medaka' in text(unasked) and '"installed"' in text(unasked), unasked
    assert not (root / 'calls').exists(), calls(root)
    assert text(client.tool('medaka_find', file=str(root / 'f.mdk'))) == 'older:'
    # A rebuild brings the tool, with no reconnect.
    bench.build(root, 'newer', declares={'medaka_find': ['file', 'query']})
    assert text(client.tool('medaka_find', workspace=str(root), query='x')) == 'newer:'
    client.finish()


def edited_manifest(bench):
    """A running compiler reads the project's manifest anew for each call."""
    app = bench.tmp / 'manifest-app'
    app.mkdir()
    (app / 'main.mdk').write_text('main = 1\n')
    good = '[project]\nname = "app"\n'
    client = Client(bench.install(), app)
    for manifest, bad in ((good, False), ('[project\n', True), (good, False)):
        (app / 'medaka.toml').write_text(manifest)
        result = client.tool('medaka_check', file=str(app / 'main.mdk'))
        assert ('R-PACKAGE-MANIFEST' in text(result)) == bad, (manifest, result)
    client.finish()


def real_crash(bench):
    """A crash of a tested program or of the compiler ends one call, not the connection."""
    root = bench.real('real-crash')
    probe = root / 'probe.mdk'
    client = Client(bench.install(), root)
    # #3834: a doctest that ends the interpreter is its own error row: the compiler and the
    # examples beside it go on.
    probe.write_text('-- > readFile "/nonexistent"\n-- Err ""\n-- > f\n-- 1\nf : Int\nf = 1\n')
    tested = client.tool('medaka_test', file=str(probe), engine='eval')
    counts = json.loads(text(tested))['summary']
    assert (counts['passed'], counts['failed'], counts['ok']) == (1, 1, False), tested
    assert 'the extern `readFile`' in text(tested), tested
    compiler = running_from(root)
    assert 'T-NO-IMPL' in text(client.check(root, 'main = "x" + 1'))
    assert len(compiler) == 1 and running_from(root) == compiler, compiler
    # The compiler itself, killed while a test runs.
    probe.write_text('-- > spin 0\n-- 1\nspin : Int -> Int\nspin n = spin (n + 1)\n')
    call = client.start('medaka_test', file=str(probe), engine='eval')
    end = time.monotonic() + 10
    while len(running_from(root)) < 2 and time.monotonic() < end:
        time.sleep(0.01)
    running = running_from(root)
    assert len(running) == 2, running
    os.kill(compiler[0], signal.SIGKILL)
    crashed = client.wait(call)['result']
    assert crashed['isError'] and 'killed by signal 9' in text(crashed), crashed
    await_dead(running)
    assert 'T-NO-IMPL' in text(client.check(root, 'main = "x" + 1'))
    client.finish()


def routing(bench):
    """A checkout is found from a path, whatever name leads to it."""
    a, b = bench.fake('route-a'), bench.fake('route-b')
    (bench.tmp / 'alias').symlink_to(a, target_is_directory=True)
    app = bench.tmp / 'app'
    (app / '.git').mkdir(parents=True)
    (app / '.git/HEAD').write_text('ref: x\n')
    (app / 'main.mdk').write_text('main = "x" + 1\n')
    client = Client(bench.install(), a)
    for path, want in ((a / 'f.mdk', 'route-a'), (b / 'f.mdk', 'route-b'),
                       (bench.tmp / 'alias/f.mdk', 'route-a')):
        path.write_text('')
        assert text(client.tool('medaka_check', file=str(path))) == want + ':'
    unnamed = text(client.tool('medaka_check', source='home'))
    assert unnamed.startswith('route-a:home') and f'named no workspace, so this is about {a}' in unnamed, unnamed
    # A worktree nested in the home checkout, reached by a relative path.
    nested = bench.fake('route-a/trees/nested')
    (nested / 'f.mdk').write_text('')
    result = client.tool('medaka_check', file='trees/nested/f.mdk')
    assert text(result).startswith('route-a/trees/nested:'), result
    for path in ('trees/nested/f.mdk', '../route-b/f.mdk'):
        crossed = client.tool('medaka_check', workspace=str(a), file=path)
        assert crossed['isError'] and 'is not in the workspace' in text(crossed), crossed
    assert len(starts(a)) == 1 and len(starts(b)) == 1
    listed = client.tool('medaka_check', paths=[str(a / 'trees')], lint=True)
    assert listed['_meta'][PROVENANCE]['files'][0]['changedDuringCall'] is None, listed
    both = client.tool('medaka_check', paths=[str(a / 'f.mdk'), str(b / 'f.mdk')], lint=True)
    assert both['isError'] and 'one checkout in each call' in text(both), both
    outside = client.tool('medaka_check', workspace=str(a), file=str(b / 'f.mdk'))
    assert outside['isError'], outside
    assert client.check('relative/path', 'x')['isError']
    release = client.tool('medaka_check', file=str(app / 'main.mdk'))
    assert 'T-NO-IMPL' in text(release) and said_by(release) == 'installed', release
    assert '[medaka]' not in text(release), release
    assert client.check(app, 'x', toolchain='own')['isError']
    client.finish()


def stuck_call(bench):
    """A call that never returns ends at its limit and holds up only its own checkout."""
    a, b = bench.fake('stuck-a'), bench.fake('stuck-b')
    client = Client(bench.install(), a, CALL_SECONDS=3)
    began = time.monotonic()
    stuck = client.start('medaka_check', workspace=str(a), source='hang')
    child = int(await_file(a / 'child'))
    assert text(client.check(b, 'x')) == 'stuck-b:x'
    assert client.status(a)['workers'] and time.monotonic() - began < 2.5
    ended = client.wait(stuck)['result']
    assert ended['isError'] and 'did not answer in time' in text(ended), ended
    assert time.monotonic() - began < 6
    assert text(client.check(a, 'x')) == 'stuck-a:x'
    await_killed([child, pids(a)[0]])
    assert calls(a) == ['hang', 'x'], calls(a)
    client.finish()


def escaped_child(bench):
    """A known limit: a process that leaves its compiler's group outlives the compiler."""
    root = bench.fake('escape')
    client = Client(bench.install(), root, CALL_SECONDS=2)
    ended = client.check(root, 'escape')
    assert ended['isError'] and 'did not answer in time' in text(ended), ended
    child = int(await_file(root / 'child'))
    try:
        await_dead([pids(root)[0]])
        assert text(client.check(root, 'x')) == 'escape:x'
        client.finish()
        # When containment lands, this turns red and the claim can be made.
        assert alive(child), 'the escaped process was stopped: state the stronger guarantee'
    finally:
        os.kill(child, 9)


def cancelled_call(bench):
    """A cancelled call gets no answer, and what it was running is stopped."""
    root = bench.fake('cancel')
    client = Client(bench.install(), root)
    call = client.start('medaka_check', workspace=str(root), source='hang')
    child = int(await_file(root / 'child'))
    queued = client.start('medaka_check', workspace=str(root), source='queued')
    client.write({'jsonrpc': '2.0', 'method': 'notifications/cancelled', 'params': {'requestId': call}})
    assert text(client.wait(queued)['result']) == 'cancel:queued'
    await_killed([child, pids(root)[0]])
    assert call not in client.answers
    client.finish()


def failing_worker(bench):
    """Each way a compiler can fail is an error for that call and nothing more."""
    root = bench.fake('failing')
    client = Client(bench.install(), root)
    died = client.check(root, 'die')
    assert died['isError'] and 'status 3' in text(died) and 'scripted death' in text(died), died
    for source, why in (('garbage', 'not JSON'), ('wrong-id', 'was not asked'), ('both', 'neither')):
        bad = client.check(root, source)
        assert bad['isError'] and why in text(bad), bad
        assert text(client.check(root, 'after')) == 'failing:after'
    assert calls(root).count('die') == 1 and calls(root).count('garbage') == 1, calls(root)
    count = len(starts(root))
    refusal = client.wait(client.start('medaka_check', workspace=str(root), source='refuse'))
    assert refusal['error']['message'] == 'scripted refusal', refusal
    assert text(client.check(root, 'chatty')) == 'failing:chatty'
    silent = client.check(root, 'silent')
    assert said_by(silent) == 'unproven' and '[medaka]' in text(silent), silent
    assert len(starts(root)) == count
    assert said_by(client.check(root, 'old-stale')) == 'stale'
    held = time.monotonic()
    died = client.check(root, 'die-held')
    assert 'status 3' in text(died) and time.monotonic() - held < 4, died
    assert text(client.check(root, 'x')) == 'failing:x'
    # One that ended while idle is replaced before it is asked anything.
    os.kill(pids(root)[-1], 9)
    await_dead([pids(root)[-1]])
    assert text(client.check(root, 'x')) == 'failing:x'
    client.finish()


def rebuilt_compiler(bench):
    """A rebuild is picked up by the next call; a broken one leaves the old in use."""
    root = bench.fake('rebuild')
    client = Client(bench.install(), root)
    assert text(client.check(root, 'x')) == 'rebuild:x'
    slow = client.start('medaka_check', workspace=str(root), source='slow')
    end = time.monotonic() + 5
    while 'slow' not in calls(root) and time.monotonic() < end:
        time.sleep(0.01)
    bench.build(root, 'second')
    during = client.wait(slow)['result']
    assert text(during).startswith('rebuild:slow') and said_by(during) == 'stale', during
    after = client.check(root, 'y')
    assert text(after) == 'second:y' and said_by(after) == 'matching', after
    await_dead([pids(root)[0]])
    bench.build(root, 'passing', fail_first=True)
    assert 'did not start' in text(client.check(root, 'z'))
    for break_it in ('protocol', 'corrupt'):
        if break_it == 'protocol':
            bench.build(root, 'wrong', protocol='1999-01-01')
        else:
            put_program(root / 'medaka.new', b'\x7fELF broken')
            (root / 'medaka.new').rename(root / 'medaka')
        kept = client.check(root, 'z')
        assert text(kept).startswith('second:z') and said_by(kept) == 'stale', kept
        assert 'did not start' in text(kept) and 'make medaka' not in text(kept), kept
        count = len(starts(root))
        client.check(root, 'z')
        assert len(starts(root)) == count, 'a refused build was tried again'
    bench.build(root, 'third')
    assert text(client.check(root, 'w')) == 'third:w'
    client.finish()


def bounded_workers(bench):
    """No more compilers run than the limit, and unused ones are stopped."""
    roots = [bench.fake(f'bound-{i}') for i in range(4)]
    client = Client(bench.install(), roots[0], WORKERS=2)
    for root in roots + roots[:1]:
        assert text(client.check(root, 'x')) == root.name + ':x'
    end = time.monotonic() + 5
    while sum(alive(pid) for root in roots for pid in pids(root)) > 2:
        assert time.monotonic() < end
        time.sleep(0.02)
    many = [(root, client.start('medaka_check', workspace=str(root), source='slow')) for root in roots]
    for root, call in many:
        assert text(client.wait(call)['result']) == root.name + ':slow'
    client.finish()
    idle = Client(bench.install('install-idle'), roots[0], IDLE_SECONDS=1)
    idle.check(roots[0], 'x')
    await_dead([pids(roots[0])[-1]], timeout=5)
    assert text(idle.check(roots[0], 'x')) == 'bound-0:x'
    idle.finish()


def damaged_install(bench):
    """Missing or altered pieces of the installation are named, and the rest works."""
    app = bench.tmp / 'damaged-app'
    app.mkdir()
    altered = bench.install()
    compiler = altered / 'toolchain/medaka'
    size = compiler.stat().st_size
    with compiler.open('ab') as output:
        output.write(b'\nchanged\n')
    client = Client(altered, app)
    resized = client.check(app, 'main = 1')
    # A different compiler padded to the size the manifest names.
    bench.build(altered / 'toolchain', 'impostor')
    with compiler.open('ab') as output:
        output.write(b'#' * (size - compiler.stat().st_size))
    swapped = client.check(app, 'main = 1')
    for result in (resized, swapped):
        assert result['isError'] and 'not the compiler that was installed' in text(result), result
    client.finish()
    empty = bench.tmp / 'install-empty'
    empty.mkdir()
    copy_program(altered / 'supervisor', empty / 'supervisor')
    client = Client(empty, app)
    client.request('initialize', {})
    assert len(client.request('tools/list', {})['result']['tools']) == 4
    assert client.status(app)['installedRelease'] is None
    assert 'without a compiler release' in text(client.check(app, 'main = 1'))
    undocumented = client.tool('medaka_search', query='filter')
    assert undocumented['isError'] and '"state":"unavailable"' in text(undocumented), undocumented
    client.finish()
    # A `medaka` where the supervisor stands is not an installed one.
    bench.build(app, 'stray')
    client = Client(empty, app)
    assert 'without a compiler release' in text(client.check(app, 'main = 1'))
    client.finish()


def shared_places(bench):
    """Calls made together never run more compilers than the limit, and a busy checkout takes turns."""
    roots = [bench.fake(f'place-{i}') for i in range(5)]
    client = Client(bench.install(), roots[0], WORKERS=1)
    most, stop = [0], threading.Event()

    def watch():
        while not stop.is_set():
            live = subprocess.run(['pgrep', '-P', str(client.process.pid)], capture_output=True, text=True)
            most[0] = max(most[0], len([p for p in live.stdout.split() if alive(int(p))]))
            time.sleep(0.01)
    watcher = threading.Thread(target=watch)
    watcher.start()
    together = [(root, client.start('medaka_check', workspace=str(root), source='x')) for root in roots]
    for root, call in together:
        assert text(client.wait(call)['result']) == root.name + ':x'
    hog = [client.start('medaka_check', workspace=str(roots[0]), source='slow') for _ in range(4)]
    time.sleep(0.2)
    began = time.monotonic()
    assert text(client.check(roots[1], 'y')) == 'place-1:y'
    assert time.monotonic() - began < 4, 'the busy checkout kept its place'
    for call in hog:
        client.wait(call)
    stop.set()
    watcher.join()
    assert most[0] == 1, f'{most[0]} compilers ran at once'
    client.finish()


def queued_calls(bench):
    """Calls still waiting when they are cancelled, or when the client leaves, start nothing."""
    root = bench.fake('queued')
    client = Client(bench.install(), root)
    slow = client.start('medaka_check', workspace=str(root), source='slow')
    waiting = client.start('medaka_check', workspace=str(root), source='never')
    client.write({'jsonrpc': '2.0', 'method': 'notifications/cancelled', 'params': {'requestId': waiting}})
    client.wait(slow)
    assert text(client.check(root, 'x')) == 'queued:x'
    assert calls(root) == ['slow', 'x'] and len(starts(root)) == 1, (calls(root), starts(root))
    bench.build(root, 'sluggish', slow_start=1.5)
    client.start('medaka_check', workspace=str(root), source='hang')
    for _ in range(5):
        client.start('medaka_check', workspace=str(root), source='never')
    await_file(root / 'child')
    client.process.stdin.close()
    began = time.monotonic()
    assert client.process.wait(timeout=10) == 0 and time.monotonic() - began < 3
    assert len(starts(root)) == 2, starts(root)


def foreign_environment(bench):
    """Variables that would put another emitter or root behind the answer do not reach the compiler."""
    root = bench.fake('environment')
    client = Client(bench.install(), root, environment={
        'MEDAKA_EMITTER': '/bin/false', 'MEDAKA_RT_OBJ': '/x', 'MEDAKA': '/x', 'MEDAKA_STRICT': '1',
        'MEDAKA_TEST_JOBS': '2'})
    seen = text(client.check(root, 'environment')).split()
    assert 'MEDAKA_ROOT' in seen and 'MEDAKA_TEST_JOBS' in seen, seen
    assert not {'MEDAKA', 'MEDAKA_EMITTER', 'MEDAKA_RT_OBJ', 'MEDAKA_STRICT'} & set(seen), seen
    native = client.tool('medaka_test', workspace=str(root), source='x')
    assert said_by(native) == 'unproven' and 'medaka_emitter' in text(native), native
    interpreted = client.tool('medaka_test', workspace=str(root), source='x', engine='eval')
    assert said_by(interpreted) == 'matching', interpreted
    client.finish()


def native_verdicts(bench):
    """A native test answer is `matching` only when the compiler and the emitter both are."""
    root = bench.bare('verdicts')
    client = Client(bench.install(), root)
    for number, (compiler, emitter, want, says) in enumerate((
            ('matching', 'matching', 'matching', None),
            ('matching', 'stale', 'stale', 'built from other sources'),
            ('stale', 'matching', 'stale', 'have changed since'),
            ('stale', 'stale', 'stale', 'have changed since'),
            ('matching', 'unused', 'matching', None),
            ('matching', 'unknown', 'unproven', 'did not say'),
            ('matching', 'matching?', 'unproven', 'did not say'),
            ('matching', None, 'unproven', 'did not say'),
            ('unknown', 'matching', 'unproven', 'did not say'))):
        bench.build(root, f'build-{number}', state=compiler, emitter=emitter)
        for engine in ({}, {'engine': 'native'}):
            result = client.tool('medaka_test', workspace=str(root), source='x', **engine)
            assert text(result).startswith(f'build-{number}:x'), result
            assert said_by(result) == want, (compiler, emitter, result)
            assert (says in text(result)) if says else ('[medaka]' not in text(result)), result
            assert ('make medaka' in text(result)) == (want == 'stale'), result
        # The emitter has no part in these.
        alone = {'matching': 'matching', 'stale': 'stale', 'unknown': 'unproven'}[compiler]
        assert said_by(client.tool('medaka_test', workspace=str(root), source='x', engine='eval')) == alone
        assert said_by(client.check(root, 'x')) == alone
    client.finish()


def real_emitter(bench):
    """The real emitter says what it was built from, and the real compiler judges it."""
    root = bench.real('real-emitter')
    probe, wrong = root / 'probe.mdk', root / 'wrong.mdk'
    probe.write_text('-- > f + 1\n-- 2\nf : Int\nf = 1\n')
    wrong.write_text('f : Int\nf = "x"\n')
    client = Client(bench.install(), root)

    def judged(path=probe):
        result = client.tool('medaka_test', file=str(path))
        worker = result['_meta'][PROVENANCE]['worker']
        # A file that does not type-check is a report too.
        assert result['isError'] is False, result
        return said_by(result), worker['sources']['state'], worker['emitter']['state']

    assert judged() == ('matching', 'matching', 'matching')
    # No emitter runs for a file that does not type-check.
    assert judged(wrong) == ('matching', 'matching', 'unused')
    # A source of the emitter alone: the compiler does not notice, the emitter's stamp does.
    heap = root / 'runtime/medaka_emitter_heap.c'
    original = heap.read_text()
    heap.write_text(original + '\n/* an edit */\n')
    assert judged() == ('stale', 'matching', 'stale')
    assert said_by(client.check(root, 'main = 1')) == 'matching'
    heap.write_text(original)
    assert judged() == ('matching', 'matching', 'matching')
    # A source of the compiler alone.
    tool = root / 'compiler/tools/mcp.mdk'
    original = tool.read_text()
    tool.write_text(original + '\n-- an edit\n')
    assert judged() == ('stale', 'stale', 'matching')
    tool.write_text(original)
    assert said_by(client.check(root, 'main = 1')) == 'matching'
    # An emitter that works and keeps quiet about itself.
    emitter = root / 'medaka_emitter'
    emitter.rename(root / 'quiet')
    put_program(emitter, f'#!/bin/sh\nunset MEDAKA_EMITTER_STAMP\nexec "{root}/quiet" "$@"\n')
    assert judged() == ('unproven', 'matching', 'unknown')
    client.finish()


def deaf_client(bench):
    """A client that stops reading and leaves does not keep the supervisor alive."""
    root = bench.fake('deaf')
    client = Client(bench.install(), root)
    client.check(root, 'x')
    process = subprocess.Popen(client.process.args, cwd=root, env=dict(os.environ, CLAUDE_PROJECT_DIR=str(root)),
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    for call in range(3):
        process.stdin.write(json.dumps({'jsonrpc': '2.0', 'id': call, 'method': 'tools/call', 'params': {
            'name': 'medaka_check', 'arguments': {'workspace': str(root), 'source': 'x' * 300000}}}) + '\n')
    process.stdin.flush()
    time.sleep(1)
    process.stdin.close()
    try:
        assert process.wait(timeout=8) is not None
    finally:
        process.kill()
        process.stdout.close()
    client.finish()


def signalled(bench):
    """A supervisor told to end by a signal stops every compiler first, even in the middle of a call."""
    # The last two are clients that do not wait long for the first signal to work.
    for case, signals in enumerate(([signal.SIGTERM], [signal.SIGINT], [signal.SIGHUP],
                                    [signal.SIGINT, signal.SIGTERM], [signal.SIGTERM] * 3)):
        root, idle = bench.fake(f'signalled-{case}'), bench.fake(f'signalled-idle-{case}')
        client = Client(bench.install(f'install-{case}'), root)
        client.check(idle, 'x')
        call = client.start('medaka_check', workspace=str(root), source='hang')
        child = int(await_file(root / 'child'))
        started = [child] + pids(root) + pids(idle)
        try:
            assert all(alive(pid) for pid in started), started
            for pid in started:
                blocked, ignored = held_signals(pid)
                for number in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
                    assert not (blocked | ignored) >> (number - 1) & 1, (pid, number)
            for number in signals:
                client.process.send_signal(number)
                time.sleep(0.005)
            code = client.process.wait(timeout=5)
            # No answer, no complaint, and an end its client can recognise.
            assert code == -signals[0] and client.process.stderr.read() == '', code
            assert call not in client.answers, client.answers
            assert not any(alive(pid) for pid in pids(root) + pids(idle)), 'the supervisor left before its compilers'
            # Killed with its group, but not the supervisor's own child to wait for.
            await_killed([child], timeout=2)
        finally:
            client.process.kill()
            for pid in started:
                if alive(pid):
                    os.kill(pid, 9)


def closing_down(bench):
    """Closing the connection stops every compiler, even in the middle of a call."""
    root = bench.fake('closing')
    client = Client(bench.install(), root)
    client.write('{not json')
    client.write('[{"jsonrpc":"2.0","id":1,"method":"ping"}]')
    assert client.wait(None)['error']['code'] in (-32700, -32600)
    client.start('medaka_check', workspace=str(root), source='hang')
    child = int(await_file(root / 'child'))
    client.process.stdin.close()
    assert client.process.wait(timeout=10) == 0
    await_killed([child] + pids(root))
    # Killed outright, the supervisor cannot tidy up; its compilers read end of
    # input and leave by themselves.
    client = Client(bench.install('install-killed'), root)
    client.check(root, 'x')
    client.process.kill()
    client.process.wait()
    await_dead(pids(root))


def job_client(bench, root, name='install', **settings):
    client = Client(bench.install(name), root, environment={'TMPDIR': str(bench.tmp / 'scratch')}, **settings)
    client.request('initialize', {'protocolVersion': '2025-11-25'})
    return client


def job_scratch(bench):
    """What test jobs have left in their scratch directory."""
    scratch = bench.tmp / 'scratch'
    return sorted(scratch.iterdir()) if scratch.exists() else []


def test_jobs(bench):
    """Verdicts of test jobs: a pass, a failure, a crash, nothing run, no report; and other calls answered meanwhile."""
    root = bench.fake('jobs')
    client = job_client(bench, root)
    slow, good, bad, crash, zero, silent = suite(root, 'slow 2', 'ok 2', 'fail 3', 'crash 4', 'zero 0', 'silent 1')
    begun = client.job('start', paths=[slow], seed=7, filter='test', workspace=str(root))
    assert begun['state'] in ('waiting', 'running') and 'verdict' not in begun, begun
    # The same checkout answers while its tests run, and its compiler worker is another process.
    await_file(root / 'tests')
    assert text(client.check(root, 'x')) == 'jobs:x'
    during = client.job('status', job=begun['job'])
    assert during['state'] == 'running' and during['running'] == slow and during['partial'], during
    listed = client.status(root)
    assert listed['jobs'] == [{'job': begun['job'], 'workspace': str(root), 'state': 'running'}], listed
    done = client.job('status', job=begun['job'], wait=20)
    assert (done['verdict'], done['engine'], done['seed'], done['partial']) == ('passed', 'native', 7, False), done
    assert done['tests'] == dict(selected=2, executed=2, passed=2, failed=0, knownRed=0, skipped=0, unreported=0), done
    assert done['compiler'] == 'matching' and 'remarks' not in done, done
    run, = runs(root)
    assert run['args'] == ['test', '--json', '--engines=native', '--seed=7', '--filter=test'] and run['seed'] == '7', run
    assert run['pid'] not in pids(root), run

    def outcome(*paths, **more):
        return client.job('start', paths=list(paths), wait=20, **more)

    failed = outcome(good, bad)
    assert failed['verdict'] == 'failed' and [f['outcome'] for f in failed['files']] == ['passed', 'failed'], failed
    assert failed['tests']['executed'] == 5 and failed['tests']['failed'] == 3, failed
    assert failed['failures'][0]['line'] == 0 and '[cut: 2000 of 3009 characters]' in failed['failures'][0]['detail'], failed
    # The document counts lines from 0, the text from 1.
    worded = text(client.tool('medaka_test_job', action='status', job=failed['job']))
    assert '"test 0" at line 1: fail: ' in worded and '0-based' not in worded, worded
    crashed = outcome(crash, good)
    assert crashed['verdict'] == 'error' and crashed['partial'] and crashed['tests']['unreported'] == 4, crashed
    assert 'signal 11' in crashed['files'][0]['why'] and 'scripted death' in crashed['files'][0]['why'], crashed
    assert crashed['files'][1]['outcome'] == 'passed', crashed
    await_killed([int((root / 'child').read_text())], timeout=0.1)
    nothing = outcome(zero)
    assert nothing['verdict'] == 'error' and nothing['why'] == 'no test ran', nothing
    assert outcome(zero, good)['verdict'] == 'passed'
    # Every one of these ran something that did not say whose work it is.
    unproven = outcome(silent)
    assert unproven['verdict'] == 'passed' and unproven['compiler'] == 'unproven', unproven
    for state, emitter in (('stale', 'matching'), ('matching', 'stale')):
        bench.build(root, 'again', state=state, emitter=emitter)
        old = outcome(good)
        assert old['compiler'] == 'stale' and 'make medaka' in ' '.join(old['remarks']), old
    assert outcome(good, engine='eval')['compiler'] == 'matching'
    assert job_scratch(bench) == [], job_scratch(bench)
    client.finish()


def edited_sources(bench):
    """A source edited after a job started makes its answers say so, during the run and after it."""
    root = bench.fake('edited')
    client = job_client(bench, root)
    slow, quick = suite(root, 'slow 1', 'ok 1')
    begun = client.job('start', paths=[slow])
    await_file(root / 'tests')
    assert 'changedSince' not in client.job('status', job=begun['job'])
    Path(slow).write_text('slow 2')
    during = client.job('status', job=begun['job'])
    assert during['state'] == 'running' and during['changedSince'] == [slow], during
    done = client.job('status', job=begun['job'], wait=20)
    assert done['verdict'] == 'passed' and done['changedSince'] == [slow], done
    assert any('may be obsolete' in remark for remark in done['remarks']), done
    later = client.job('start', paths=[quick], wait=20)
    assert later['verdict'] == 'passed' and 'changedSince' not in later, later
    Path(quick).write_text('ok 2')
    assert client.job('status', job=later['job'])['changedSince'] == [quick]
    # One too long for the digests a call's answer lists.
    Path(quick).write_text('ok 1\n' + '-' * 5000000)
    large = client.job('start', paths=[quick], wait=20)
    assert large['verdict'] == 'passed' and 'changedSince' not in large, large
    Path(quick).write_text('ok 1\n' + '+' * 5000000)
    assert client.job('status', job=large['job'])['changedSince'] == [quick]
    client.finish()


def cancelled_job(bench):
    """Cancelling a job stops what it started, scratch included, before the answer, and nothing else."""
    root = bench.fake('cancel-job')
    client = job_client(bench, root)
    hang, stubborn, good = suite(root, 'hang 3', 'stubborn 1', 'ok 1')
    client.check(root, 'x')
    for path in (hang, stubborn):
        begun = client.job('start', paths=[good, path, good])
        child = int(await_file(root / 'child'))
        running = runs(root)[-1]['pid']
        assert alive(child) and alive(running) and job_scratch(bench)
        gone = client.job('cancel', job=begun['job'])
        assert not alive(running), f'the run {running} was not collected: {gone}'
        assert job_scratch(bench) == [], (job_scratch(bench), gone)
        await_killed([child], timeout=0.1)
        assert gone['verdict'] == 'cancelled' and gone['partial'] and gone['tests']['executed'] == 1, gone
        assert [f['outcome'] for f in gone['files']] == ['passed', 'cancelled'], gone
        # The emitter had no part in what is left of it.
        assert gone['compiler'] == 'matching', gone
        assert client.job('cancel', job=begun['job'])['verdict'] == 'cancelled'
        (root / 'child').unlink()
    # Stopped before it could say what it selected.
    mute, = suite(root, 'mute 1')
    begun = client.job('start', paths=[mute])
    await_file(root / 'child')
    gone = client.job('cancel', job=begun['job'])
    assert gone['partial'] and gone['files'][0]['selected'] is None and gone['files'][0]['executed'] is None, gone
    assert any('did not say how many tests' in remark for remark in gone['remarks']), gone
    (root / 'child').unlink()
    # A client that gives up the call that starts a job never learns the job's name.
    call = client.start('medaka_test_job', action='start', paths=[hang], wait=60)
    child = int(await_file(root / 'child'))
    client.write({'jsonrpc': '2.0', 'method': 'notifications/cancelled', 'params': {'requestId': call}})
    await_killed([child], timeout=3)
    # The calls of the same checkout went on in the same compiler.
    assert text(client.check(root, 'x')) == 'cancel-job:x' and len(pids(root)) == 1
    client.finish()


# Holds a launch back just before its process is made, when giving it up has missed its chance to prevent that.
SLOW_LAUNCH = r'''
#define _GNU_SOURCE
#include <dlfcn.h>
#include <signal.h>
#include <time.h>
int pthread_sigmask(int how, const sigset_t *set, sigset_t *old) {
  int (*real)(int, const sigset_t *, sigset_t *) = dlsym(RTLD_NEXT, "pthread_sigmask");
  if (how == SIG_BLOCK && set && sigismember(set, SIGTERM) == 1 && sigismember(set, SIGSEGV) == 1) {
    struct timespec pause = {0, 300000000};
    nanosleep(&pause, NULL);
  }
  return real(how, set, old);
}
'''


def running_from(root):
    """The processes of a checkout's compiler, whether or not they have said anything."""
    found = []
    for entry in Path('/proc').iterdir():
        try:
            if entry.name.isdigit() and str(root / 'medaka').encode() in (entry / 'cmdline').read_bytes().split(b'\0'):
                found.append(int(entry.name))
        except OSError:
            pass
    return found


def slow_launch(bench):
    """A launch that is given up before its process exists leaves none, be it a job's or a worker's."""
    root = bench.fake('slow-launch')
    idle, = suite(root, 'idle 1')
    shim = bench.tmp / 'slow-launch.so'
    shim.with_suffix('.c').write_text(SLOW_LAUNCH)
    subprocess.run(['clang', '-shared', '-fPIC', str(shim.with_suffix('.c')), '-ldl', '-o', str(shim)], check=True)
    client = Client(bench.install(), root, environment={'TMPDIR': str(bench.tmp / 'scratch'), 'LD_PRELOAD': str(shim)})
    client.request('initialize', {'protocolVersion': '2025-11-25'})

    def cancel_job():
        begun = client.job('start', paths=[idle])
        time.sleep(0.1)
        gone = client.job('cancel', job=begun['job'])
        assert gone['verdict'] == 'cancelled' and job_scratch(bench) == [], gone

    def cancel_call():
        call = client.start('medaka_check', workspace=str(root), source='x')
        time.sleep(0.1)
        client.write({'jsonrpc': '2.0', 'method': 'notifications/cancelled', 'params': {'requestId': call}})

    for give_up in (cancel_job, cancel_call):
        give_up()
        time.sleep(0.7)
        left = running_from(root)
        for pid in left:
            os.killpg(pid, signal.SIGKILL)
        assert left == [] and job_scratch(bench) == [], f'{give_up.__name__} left {left} {job_scratch(bench)}'
    assert text(client.check(root, 'x')) == 'slow-launch:x'
    client.finish()


def bounded_jobs(bench):
    """The limits on jobs hold, and each is named where it applies: at once, waiting, time, report, failures, places."""
    root = bench.fake('limits')
    client = job_client(bench, root, WORKERS=2, JOBS=5, JOB_SECONDS=3)
    hang, good, bad, long, crash = suite(root, 'hang 2', 'ok 1', 'fail 60', 'long 1', 'crash 1')
    first = client.job('start', paths=[good, hang, good])
    second = client.job('start', paths=[good])
    assert second['state'] == 'waiting' and any('1 test jobs run at once' in r for r in second['remarks']), second
    await_file(root / 'child')
    # The last place for a compiler is not a job's to take.
    assert text(client.check(root, 'x')) == 'limits:x'
    for _ in range(6):
        last = client.job('start', paths=[good])
    ninth = client.tool('medaka_test_job', action='start', paths=[good])
    assert ninth['isError'] and '8 jobs are waiting or running' in text(ninth), ninth
    assert client.job('cancel', job=last['job'])['verdict'] == 'cancelled'
    late = client.job('status', job=first['job'], wait=20)
    assert late['verdict'] == 'error' and '3 seconds (MEDAKA_MCP_JOB_SECONDS)' in late['why'] and late['partial'], late
    assert late['tests']['unreported'] == 2 and late['filesFinished'] == 1, late
    await_killed([int(await_file(root / 'child'))], timeout=0.1)
    assert client.job('status', job=second['job'], wait=20)['verdict'] == 'passed'
    ran = [run['at'] for run in runs(root) if run['file'] == good]
    assert ran == sorted(ran), ran
    many = client.job('start', paths=[bad], wait=200)
    assert len(many['failures']) == 50 and many['tests']['failed'] == 60, many['tests']
    said = ' '.join(many['remarks'])
    assert '10 more failures are not listed' in said and '`wait` was cut to 100 seconds' in said, said
    flood = client.job('start', paths=[long, good], wait=20)
    assert [f['outcome'] for f in flood['files']] == ['error', 'passed'], flood
    assert 'longer than 8388608 bytes' in flood['files'][0]['why'], flood
    for arguments, says in (({'action': 'status', 'job': 'x'}, 'there is no job `x`'),
                            ({'action': 'start', 'paths': [good] * 2 + [str(root / 'absent.mdk')]}, 'absent.mdk'),
                            ({'action': 'start'}, '`paths` is missing'),
                            ({'action': 'start', 'paths': good}, '`paths` must be an array'),
                            ({'action': 'start', 'paths': [good, 5]}, '`paths` holds 5'),
                            ({'action': 'start', 'paths': [str(root / f'{n}.mdk') for n in range(51)]}, 'at most 50 files')):
        refused = client.tool('medaka_test_job', **arguments)
        assert refused['isError'] and says in text(refused), refused
    # Calls that wait for a job cannot keep out the one that ends it.
    held = client.job('start', paths=[hang])
    waits = [client.start('medaka_test_job', action='status', job=held['job'], wait=100) for _ in range(64)]
    full = client.wait(client.start('medaka_test_job', action='status', job=held['job'], wait=1))
    assert '64 calls are already waiting' in full['error']['message'], full
    assert client.job('status', job=held['job'])['state'] != 'finished'
    assert client.job('cancel', job=held['job'])['verdict'] == 'cancelled'
    for wait in waits:
        assert client.wait(wait)['result']['structuredContent']['verdict'] == 'cancelled'
    for _ in range(21):
        newest = client.job('start', paths=[good], wait=20)
    assert len(client.status(root)['jobs']) == 20
    forgotten = client.tool('medaka_test_job', action='status', job=first['job'])
    assert forgotten['isError'] and 'the last 20 of them' in text(forgotten) and newest['job'] in text(forgotten), forgotten
    client.finish()
    alone = job_client(bench, root, 'install-alone', WORKERS=1)
    refused = alone.tool('medaka_test_job', action='start', paths=[good])
    assert refused['isError'] and 'MEDAKA_MCP_WORKERS' in text(refused), refused
    alone.finish()
    # A client of an older revision reads the same members as JSON in the text.
    older = Client(bench.install('install-older'), root, environment={'TMPDIR': str(bench.tmp / 'scratch')})
    plain = older.tool('medaka_test_job', action='start', paths=[good], wait=20)
    assert 'structuredContent' not in plain and json.loads(text(plain))['verdict'] == 'passed', plain
    older.finish()


def abandoned_jobs(bench):
    """A client that leaves, politely or by signal, leaves no job behind, running or waiting."""
    root = bench.fake('abandoned')
    hang, good = suite(root, 'hang 1', 'ok 1')
    for leave in ('close', signal.SIGTERM):
        client = job_client(bench, root, f'install-{leave}', JOBS=1)
        client.job('start', paths=[hang])
        client.job('start', paths=[good])
        child = int(await_file(root / 'child'))
        running = runs(root)[-1]['pid']
        try:
            if leave == 'close':
                client.process.stdin.close()
            else:
                client.process.send_signal(leave)
            code = client.process.wait(timeout=5)
            assert code == (0 if leave == 'close' else -leave), code
            assert not alive(running), 'the supervisor left before its job'
            await_killed([child], timeout=2)
        finally:
            client.process.kill()
            for pid in (running, child):
                if alive(pid):
                    os.kill(pid, signal.SIGKILL)
        assert job_scratch(bench) == [] and runs(root)[-1]['file'] == hang, job_scratch(bench)
        (root / 'child').unlink()


def real_jobs(bench):
    """The real compiler's test runs as jobs: a pass, a crash of a native child, a type error, no match, an edit."""
    root = bench.real('real-jobs')
    passing, crashing, wrong = root / 'passing_test.mdk', root / 'crashing_test.mdk', root / 'wrong_test.mdk'
    helper = root / 'helper.mdk'
    helper.write_text('export\nfour : Int\nfour = 4\n')
    passing.write_text('import helper.{four}\nimport test.{expectEqual}\n\n'
                       'test "four" = expectEqual 4 four\n\ntest "five" = expectEqual 5 (four + 1)\n')
    crashing.write_text('import test.{expectEqual}\n\ntest "stops" = expectEqual 1 (1 / 0)\n')
    wrong.write_text('import test.{expectEqual}\n\ntest "wrong" = expectEqual 1 "x"\n')
    client = job_client(bench, root)
    begun = client.job('start', paths=[str(passing), str(crashing), str(wrong)])
    assert said_by(client.check(root, 'main = 1')) == 'matching'
    assert client.job('status', job=begun['job'])['state'] == 'running'
    done = client.job('status', job=begun['job'], wait=100)
    assert [f['outcome'] for f in done['files']] == ['passed', 'error', 'error'], done
    assert done['verdict'] == 'error' and done['compiler'] == 'matching', done
    assert done['tests'] == dict(selected=4, executed=3, passed=2, failed=1, knownRed=0, skipped=1, unreported=0), done
    assert 'E-DIV-ZERO' in done['failures'][0]['detail'] and 'String' in done['files'][2]['why'], done
    helper.write_text('export\nfour : Int\nfour = 5\n')
    assert client.job('status', job=begun['job'])['changedSince'] == [str(helper)]
    helper.write_text('export\nfour : Int\nfour = 4\n')
    core = root / 'stdlib/core.mdk'
    prelude = core.read_text()
    core.write_text(prelude + '\n-- edited\n')
    assert str(core) in client.job('status', job=begun['job'])['changedSince']
    core.write_text(prelude)
    # A failure of a property comes back with the seed it had.  The type has no shrinker, so the detail is the seed's draw.
    small = root / 'small.mdk'
    small.write_text('data Draw = Draw Int\n\nimpl Arbitrary Draw where\n  arbitrary () = Draw (randomInt 0 1000000000)\n\n'
                     'prop "small" (draw : Draw) = False\n')
    seven, again, eight = [client.job('start', paths=[str(small)], engine='eval', seed=seed, wait=100)['failures'][0] for seed in (7, 7, 8)]
    assert seven == again and seven['seed'] == 7 and seven['detail'] != eight['detail'], (seven, again, eight)
    spawning = root / 'spawning.mdk'
    spawning.write_text('import test.{expectEqual}\n\ntest "spawns" = expectEqual True (isOk (runCommand "true" []))\n')
    refused = client.job('start', paths=[str(spawning)], engine='eval', wait=100)
    assert refused['verdict'] == 'error' and refused['tests']['executed'] == 0 and refused['tests']['skipped'] == 1, refused
    # The kernel holds the service's children to the service's row, and a test may make a link.
    linking = root / 'linking.mdk'
    linking.write_text('import test.{expectEqual}\n\ntest "links" =\n  expectEqual True (map ((code, _, _) => code == 0) (runCommand "ln" ["-s", "core.mdk", "%s"]) == Ok True)\n' % (root / 'link'))
    linked = client.job('start', paths=[str(linking)], wait=100)
    assert linked['verdict'] == 'passed' and (root / 'link').is_symlink(), linked
    one = client.job('start', paths=[str(passing), str(crashing)], filter='five', wait=100)
    assert one['verdict'] == 'passed' and one['tests']['executed'] == 1, one
    assert [f['outcome'] for f in one['files']] == ['passed', 'nothing ran'], one
    # A panic ends the evaluator, and the compiler with it.
    panicking = root / 'panicking.mdk'
    panicking.write_text('-- > boom 1\n-- 1\nboom : Int -> Int\nboom n = panic "scripted"\n')
    ended = client.job('start', paths=[str(panicking)], engine='eval', wait=100)
    assert ended['verdict'] == 'error' and ended['tests']['failed'] + ended['tests']['unreported'] == 1, ended
    assert 'scripted' in json.dumps(ended), ended
    none = client.job('start', paths=[str(passing)], filter='absent', engine='eval', wait=100)
    assert none['verdict'] == 'error' and none['why'] == 'no test ran', none
    assert job_scratch(bench) == [], job_scratch(bench)
    client.finish()


SCENARIOS = [unbuilt_checkout, documentation, real_semantics, result_forms, navigation, proposed_edits, tools_that_write, older_compiler, edited_manifest, real_crash, routing,
             stuck_call, escaped_child, cancelled_call, failing_worker, rebuilt_compiler, bounded_workers, shared_places, queued_calls, foreign_environment,
             native_verdicts, real_emitter, deaf_client, damaged_install, signalled, closing_down,
             test_jobs, edited_sources, cancelled_job, slow_launch, bounded_jobs, abandoned_jobs, real_jobs]


def main(argv):
    bundle, checkout = (Path(arg).resolve() for arg in argv[:2])
    chosen = [s for s in SCENARIOS if not argv[2:] or s.__name__ in argv[2:]]

    def attempt(scenario):
        began = time.monotonic()
        with tempfile.TemporaryDirectory(prefix='mcp-supervise-', dir=os.environ.get('TMPDIR')) as tmp:
            try:
                scenario(Bench(Path(tmp).resolve(), bundle, checkout))
                failure = None
            except Exception:
                failure = traceback.format_exc()
        return scenario, failure, time.monotonic() - began

    failures = 0
    with ThreadPoolExecutor(max_workers=4) as pool:
        for scenario, failure, seconds in pool.map(attempt, chosen):
            failures += failure is not None
            print(f"{'FAIL' if failure else 'ok  '} {scenario.__name__} ({seconds:.1f} s): {scenario.__doc__}")
            if failure:
                print(failure)
    print(f'{len(chosen) - failures} of {len(chosen)} supervisor scenarios passed')
    return 1 if failures or not chosen else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
