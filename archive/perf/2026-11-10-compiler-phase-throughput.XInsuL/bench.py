#!/usr/bin/env python3
"""Per-phase compiler throughput: Medaka vs ocamlopt vs GHC on one generated program.

    bench.py gen                 generate every input under <scratch>
    bench.py medaka <tag>        check / build / per-stage profile of one size
    bench.py ocaml <tag>         ocamlopt -dprofile
    bench.py ghc <tag>           ghc -O0 and -O2 with -ddump-timings
    bench.py callgrind <tag>     per-stage inclusive Ir of the Medaka stage profiler
    bench.py gcshare <tag>       collector share of that callgrind run's Ir
    bench.py rust <tag>          optional rustc whole-pipeline reference (single file)
    bench.py real                Medaka on its own compiler; ocamlopt on its stdlib
    bench.py real_stages         just the per-stage front-end split of `real`
    bench.py merge               fold <scratch>/results/*.json into results.json
    bench.py table               print the derived tables as Markdown
    bench.py seq a:tag b:tag ... several of the steps above in one process
    bench.py all                 everything above, serially

<tag> is one of floor, 2k, 10k, 40k (single file) or mfloor, multi (modules).
Scratch defaults to $PHASES_SCRATCH, else /var/tmp/medaka-phase-throughput.
Nothing is written into the repository except results.json by `merge`.

Requires: a built ./medaka, test/bin/profile_main and
test/bin/profile_modules_main (sh test/build_oracles.sh --build-one <name>),
ocamlopt.opt, ghc, valgrind, perf, strace; rustc for the optional step. Every
Medaka process runs with GC_MARKERS=1.
"""
import json
import math
import os
import re
import shutil
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, '..', '..', '..'))
SCRATCH = os.environ.get('PHASES_SCRATCH', '/var/tmp/medaka-phase-throughput')
MEDAKA = os.path.join(ROOT, 'medaka')
EMITTER = os.path.join(ROOT, 'medaka_emitter')
PROFILE = os.path.join(ROOT, 'test', 'bin', 'profile_main')
PROFILE_MODULES = os.path.join(ROOT, 'test', 'bin', 'profile_modules_main')
RUNTIME = os.path.join(ROOT, 'stdlib', 'runtime.mdk')
CORE = os.path.join(ROOT, 'stdlib', 'core.mdk')
REPEATS = 3

SINGLE = {'floor': 1, '2k': 34, '10k': 170, '40k': 680}
MULTI = {'mfloor': (2, 1), 'multi': (20, 17)}
MEDAKA_ENV = {'GC_MARKERS': '1', 'MEDAKA_PERF': '1'}


def d(*parts):
    p = os.path.join(SCRATCH, *parts)
    os.makedirs(p, exist_ok=True)
    return p


def timed(cmd, env=None, cwd=None):
    """Run cmd; CPU is user+sys of the whole waited-for process tree."""
    e = dict(os.environ)
    e.update(env or {})
    tmp = d('tmp')
    op = os.path.join(tmp, 'out.%d' % os.getpid())
    ep = os.path.join(tmp, 'err.%d' % os.getpid())
    with open(op, 'wb') as so, open(ep, 'wb') as se:
        t0 = time.time()
        p = subprocess.Popen(['nice'] + cmd, env=e, cwd=cwd, stdout=so, stderr=se)
        _, status, ru = os.wait4(p.pid, 0)
        wall = time.time() - t0
        p.returncode = os.waitstatus_to_exitcode(status)
    with open(op, 'r', errors='replace') as fh:
        out = fh.read()
    with open(ep, 'r', errors='replace') as fh:
        err = fh.read()
    return {'rc': p.returncode, 'wall': wall, 'cpu': ru.ru_utime + ru.ru_stime,
            'user': ru.ru_utime, 'sys': ru.ru_stime, 'maxrss_kb': ru.ru_maxrss,
            'out': out, 'err': err}


def strip(r):
    return {k: v for k, v in r.items() if k not in ('out', 'err')}


def best(runs):
    """min-of-N CPU, with the wall and RSS of that same run."""
    ok = [r for r in runs if r['rc'] == 0]
    if not ok:
        return {'failed': True, 'rc': runs[0]['rc'], 'err_tail': runs[0]['err'][-600:]}
    b = min(ok, key=lambda r: r['cpu'])
    return {'cpu_min': b['cpu'], 'wall_of_min': b['wall'],
            'maxrss_kb_max': max(r['maxrss_kb'] for r in ok),
            'cpu_all': [round(r['cpu'], 4) for r in ok]}


def instructions(cmd, env=None, cwd=None):
    """User-space instructions of the process tree (perf stat follows children)."""
    f = os.path.join(d('tmp'), 'perf.%d' % os.getpid())
    r = timed(['perf', 'stat', '-x,', '-e', 'instructions:u', '-o', f, '--'] + cmd,
              env=env, cwd=cwd)
    if r['rc'] != 0:
        return None
    with open(f) as fh:
        for line in fh:
            if 'instructions' in line:
                v = line.split(',')[0]
                return int(v) if v.isdigit() else None
    return None


def perf_lines(err):
    """[perf] rows -> {label: {'s': seconds, 'mb': allocMB|None, 'ops': n|None}}"""
    rows = {}
    for line in err.splitlines():
        if not line.startswith('[perf] '):
            continue
        f = line[len('[perf] '):].split('\t')
        row = {'s': float(f[1].rstrip('s'))}
        if len(f) > 2 and f[2].endswith('MB'):
            row['mb'] = float(f[2][:-2])
        if len(f) > 4 and f[4].strip().isdigit():
            row['ops'] = int(f[4])
        rows[f[0]] = row
    return rows


def min_rows(runs):
    labels = runs[0].keys()
    return {l: {'s_min': min(r[l]['s'] for r in runs if l in r),
                'mb': runs[0][l].get('mb'), 'ops': runs[0][l].get('ops')}
            for l in labels}


def count_lines(paths):
    n = 0
    for p in paths:
        with open(p, 'rb') as fh:
            n += fh.read().count(b'\n')
    return n


def save(name, obj):
    with open(os.path.join(d('results'), name + '.json'), 'w') as fh:
        json.dump(obj, fh, indent=1, sort_keys=True)
    print('wrote', name)


# ── inputs ───────────────────────────────────────────────────────────────────

def gen():
    g = os.path.join(HERE, 'gen.py')
    for tag, units in SINGLE.items():
        subprocess.check_call([sys.executable, g, 'single', str(units), d('in', tag)])
    for tag, (mods, units) in MULTI.items():
        subprocess.check_call(
            [sys.executable, g, 'multi', str(mods), str(units), d('in', tag)])


def sources(tag, lang):
    base = os.path.join(SCRATCH, 'in', tag, lang)
    ext = {'medaka': '.mdk', 'ocaml': '.ml', 'haskell': '.hs'}[lang]
    return sorted(os.path.join(base, f) for f in os.listdir(base) if f.endswith(ext))


def entry(tag, lang):
    base = os.path.join(SCRATCH, 'in', tag, lang)
    if tag in SINGLE:
        return os.path.join(base, {'medaka': 'prog.mdk', 'ocaml': 'prog.ml',
                                   'haskell': 'Main.hs'}[lang])
    return os.path.join(base, {'medaka': 'entry.mdk', 'ocaml': 'main.ml',
                               'haskell': 'Main.hs'}[lang])


# ── Medaka ───────────────────────────────────────────────────────────────────

WRAP = '''#!/usr/bin/env python3
import json, os, sys, time
real = os.environ[%(var)r]
t0 = time.time()
pid = os.fork()
if pid == 0:
    os.execvp(real, [real] + sys.argv[1:])
_, status, ru = os.wait4(pid, 0)
with open(os.environ['WRAP_LOG'], 'a') as fh:
    fh.write(json.dumps({'kind': %(kind)r, 'cpu': ru.ru_utime + ru.ru_stime,
                         'maxrss_kb': ru.ru_maxrss, 'wall': time.time() - t0,
                         'argv_tail': sys.argv[1:][-4:]}) + '\\n')
sys.exit(os.waitstatus_to_exitcode(status))
'''


def wrappers():
    w = d('wrap')
    paths = {}
    for kind, var in (('cc', 'WRAP_CC_REAL'), ('emitter', 'WRAP_EMITTER_REAL')):
        p = os.path.join(w, 'wrap_' + kind)
        with open(p, 'w') as fh:
            fh.write(WRAP % {'var': var, 'kind': kind})
        os.chmod(p, 0o755)
        paths[kind] = p
    return paths


def wrapped_build(src, out, extra_env=None):
    """One `medaka build` with the emitter and the C compiler behind rusage
    shims, after a warm-up that fills the (scratch) runtime-object cache."""
    w = wrappers()
    log = os.path.join(d('tmp'), 'wrap.%d.log' % os.getpid())
    env = dict(MEDAKA_ENV)
    env.update({'CC': w['cc'], 'WRAP_CC_REAL': shutil.which('clang'),
                'MEDAKA_EMITTER': w['emitter'], 'WRAP_EMITTER_REAL': EMITTER,
                'WRAP_LOG': log, 'MEDAKA_CACHE_DIR': d('rtcache')})
    env.update(extra_env or {})
    timed([MEDAKA, 'build', src, '-o', out], env=env)          # warm-up
    if os.path.exists(log):
        os.remove(log)
    r = timed([MEDAKA, 'build', src, '-o', out], env=env)
    rows = []
    if os.path.exists(log):
        with open(log) as fh:
            rows = [json.loads(l) for l in fh if l.strip()]
    cc = [x for x in rows if x['kind'] == 'cc']
    em = [x for x in rows if x['kind'] == 'emitter']
    res = strip(r)
    res.update({
        'perf': perf_lines(r['err']),
        'emitter_cpu': sum(x['cpu'] for x in em), 'emitter_calls': len(em),
        'emitter_maxrss_kb': max([x['maxrss_kb'] for x in em] or [0]),
        'clang_cpu': sum(x['cpu'] for x in cc), 'clang_calls': len(cc),
        'clang_maxrss_kb': max([x['maxrss_kb'] for x in cc] or [0]),
        'clang_argv_tails': [x['argv_tail'] for x in cc],
    })
    # Each shim is a Python start-up that lands in the tree total; price one.
    cal_env = dict(env)
    cal_env['WRAP_CC_REAL'] = 'true'
    cal = min(timed([w['cc']], env=cal_env)['cpu'] for _ in range(5))
    res['shim_cpu_each'] = cal
    # the driver's own share is what is left: a difference, not a measurement
    res['driver_cpu_by_difference'] = (
        r['cpu'] - res['emitter_cpu'] - res['clang_cpu'] - cal * len(rows))
    return res


def medaka(tag):
    src = entry(tag, 'medaka')
    out = os.path.join(d('build', tag), 'medaka_prog')
    res = {'lines': count_lines(sources(tag, 'medaka')), 'tag': tag}

    runs = [timed([MEDAKA, 'check', src], env=MEDAKA_ENV) for _ in range(REPEATS)]
    res['check'] = best(runs)
    if runs[0]['rc'] == 0:
        res['check']['perf'] = min_rows([perf_lines(r['err']) for r in runs])
    res['check']['instructions'] = instructions([MEDAKA, 'check', src], env=MEDAKA_ENV)

    runs = [timed([MEDAKA, 'build', src, '-o', out], env=MEDAKA_ENV)
            for _ in range(REPEATS)]
    res['build'] = best(runs)
    if runs[0]['rc'] == 0:
        res['build']['perf'] = min_rows([perf_lines(r['err']) for r in runs])
        res['program_output'] = timed([out])['out'].strip()
    res['build']['instructions'] = instructions(
        [MEDAKA, 'build', src, '-o', out], env=MEDAKA_ENV)
    res['build_split'] = wrapped_build(src, out)

    if tag in SINGLE:
        cmd = [PROFILE, RUNTIME, CORE, src]
    else:
        cmd = [PROFILE_MODULES, RUNTIME, CORE, src, os.path.dirname(src)]
    runs = [timed(cmd, env=MEDAKA_ENV) for _ in range(REPEATS)]
    res['stages'] = best(runs)
    if runs[0]['rc'] == 0:
        res['stages']['perf'] = min_rows([perf_lines(r['err']) for r in runs])
    save('medaka_' + tag, res)


def hexs(s):
    return s.encode().hex()


def stage_symbol(module, name):
    return 'mdk.user.' + hexs('m' + hexs(module) + '__' + name)


SINGLE_SYMS = {
    'lex': ('frontend.lexer', 'tokenize'),
    'parse': ('frontend.parser', 'parse'),
    'exhaust-guards': ('frontend.exhaust', 'checkGuardExhaustivenessWith'),
    'desugar': ('frontend.desugar', 'desugar'),
    'resolve': ('frontend.resolve', 'resolveToLines'),
    'mark': ('frontend.marker', 'markWithPrelude'),
    'typecheck': ('types.typecheck', 'checkOneToLinesWithRuntime'),
    'elaborate-core': ('types.typecheck', 'elaborateModulesWithReport'),
    'mangle': ('types.private_mangle', 'mangleUnitsEvFor'),
    'dce': ('ir.dce', 'dceFilter'),
    'lower': ('ir.core_ir_lower', 'lowerProgramEmitWith'),
    'plan': ('backend.emit_plan', 'buildEmitPlan'),
    'emit': ('backend.llvm_emit', 'emitProgram'),
    'fmt': ('tools.fmt', 'formatSource'),
    'lint': ('tools.lint_walk', 'lintProgram'),
}
MULTI_SYMS = {
    'lex': ('frontend.lexer', 'tokenizeWithOffsetPairs'),
    'parse': ('frontend.parser', 'parseResult'),
    'load': ('driver.loader', 'loadProgram'),
    'desugar': ('frontend.desugar', 'desugarIn'),
    'resolve': ('frontend.resolve', 'resolveModulesToLines'),
    'typecheck': ('types.typecheck', 'checkModules'),
}


def callgrind(tag):
    """One callgrind run of the stage profiler; inclusive Ir per stage entry
    symbol, the method of test/diff_compiler_stage_ir_scaling.sh."""
    src = entry(tag, 'medaka')
    cg = os.path.join(d('cg'), tag + '.out')
    if tag in SINGLE:
        cmd, syms = [PROFILE, RUNTIME, CORE, src], SINGLE_SYMS
    else:
        cmd = [PROFILE_MODULES, RUNTIME, CORE, src, os.path.dirname(src)]
        syms = MULTI_SYMS
    env = dict(MEDAKA_ENV)
    env['GC_INITIAL_HEAP_SIZE'] = '2147483648'
    r = timed(['valgrind', '--tool=callgrind', '--cache-sim=no', '--branch-sim=no',
               '--callgrind-out-file=' + cg] + cmd, env=env)
    res = {'tag': tag, 'rc': r['rc'], 'wall': r['wall'],
           'completed': '[perf] total' in r['err']}
    ann = timed(['callgrind_annotate', '--inclusive=yes', '--threshold=100', cg])
    by_fn = {}
    total = None
    for line in ann['out'].splitlines():
        m = re.match(r'^\s*([\d,]+)\s+\([^)]*\)\s+(.*)$', line)
        if not m:
            continue
        ir = int(m.group(1).replace(',', ''))
        rest = m.group(2)
        if 'PROGRAM TOTALS' in rest:
            total = ir
            continue
        fn = rest.split(' [')[0].split(':')[-1].strip()
        fn = fn.split("'")[0]
        by_fn[fn] = max(by_fn.get(fn, 0), ir)
    res['total_ir'] = total
    res['stage_ir'] = {}
    for stage, (mod, name) in syms.items():
        res['stage_ir'][stage] = by_fn.get(stage_symbol(mod, name))
    save('callgrind_' + tag, res)


def gcshare(tag):
    """Self (exclusive) Ir of Boehm's GC_* functions and of the runtime's
    allocator entry points, out of the callgrind file `callgrind` wrote.
    Whole stage-profiler process, not per stage."""
    cg = os.path.join(d('cg'), tag + '.out')
    ann = timed(['callgrind_annotate', '--threshold=100', cg])
    total = gc = alloc = 0
    for line in ann['out'].splitlines():
        m = re.match(r'^\s*([\d,]+)\s+\([^)]*\)\s+(.*)$', line)
        if not m:
            continue
        ir = int(m.group(1).replace(',', ''))
        rest = m.group(2)
        if 'PROGRAM TOTALS' in rest:
            total = ir
            continue
        fn = rest.split(' [')[0].split(':')[-1].strip()
        if fn.startswith('GC_'):
            gc += ir
        elif fn.startswith('mdk_alloc') or fn.startswith('mdk_gc'):
            alloc += ir
    save('gcshare_' + tag, {'tag': tag, 'total_ir': total, 'gc_self_ir': gc,
                            'mdk_alloc_self_ir': alloc,
                            'gc_share': gc / total if total else None})


# ── OCaml ────────────────────────────────────────────────────────────────────

def parse_dprofile(err):
    """ocamlopt -dprofile: an indented tree of `time alloc top abs name`.
    Returns {phase: seconds} summed over every file entry; '------' is <1 ms."""
    phases = {}
    stack = []
    for line in err.splitlines():
        m = re.match(r'^(\s*)(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(.*)$', line)
        if not m:
            continue
        depth = len(m.group(1)) // 2
        t = m.group(2)
        secs = float(t[:-1]) if t.endswith('s') and t[0].isdigit() else 0.0
        name = m.group(6).strip()
        stack = stack[:depth] + [name]
        if depth == 0:
            key = 'link' if not name.endswith('.ml') and name != 'other' else \
                ('file' if name.endswith('.ml') else 'other-toplevel')
        else:
            top = stack[0]
            kind = 'link' if not top.endswith('.ml') else 'file'
            key = kind + '/' + '/'.join(stack[1:])
        phases[key] = phases.get(key, 0.0) + secs
    return phases


def ocaml(tag):
    srcs = sources(tag, 'ocaml')
    bdir = d('build', tag, 'ocaml')
    local = []
    for s in srcs:
        dst = os.path.join(bdir, os.path.basename(s))
        shutil.copyfile(s, dst)
        local.append(dst)
    if tag in MULTI:
        mods = sorted((p for p in local if re.search(r'/m\d+\.ml$', p)),
                      key=lambda p: int(re.search(r'/m(\d+)\.ml$', p).group(1)))
        order = [os.path.join(bdir, 'common.ml')] + mods + [os.path.join(bdir, 'main.ml')]
    else:
        order = local
    out = os.path.join(bdir, 'prog')
    cmd = ['ocamlopt.opt', '-dprofile', '-I', bdir] + order + ['-o', out]
    runs = [timed(cmd, cwd=bdir) for _ in range(REPEATS)]
    res = {'lines': count_lines(srcs), 'tag': tag, 'cmd': ' '.join(cmd)}
    res['build'] = best(runs)
    if runs[0]['rc'] == 0:
        ps = [parse_dprofile(r['err']) for r in runs]
        res['build']['phases_min'] = {k: min(p.get(k, 0.0) for p in ps) for k in ps[0]}
        res['program_output'] = timed([out])['out'].strip()
    res['build']['instructions'] = instructions(cmd, cwd=bdir)
    # front end only: stop after typing
    cmd_i = ['ocamlopt.opt', '-stop-after', 'typing', '-I', bdir] + order
    res['typing_only'] = best([timed(cmd_i, cwd=bdir) for _ in range(REPEATS)])
    res['typing_only']['instructions'] = instructions(cmd_i, cwd=bdir)
    save('ocaml_' + tag, res)


# ── GHC ──────────────────────────────────────────────────────────────────────

def parse_timings(out):
    phases = {}
    for line in out.splitlines():
        m = re.match(r'^(.*?): alloc=(\d+) time=([\d.]+)$', line)
        if not m:
            continue
        name = re.sub(r' \[[^\]]*\]$', '', m.group(1))
        name = re.sub(r'\(.*\)$', '', name).strip()
        p = phases.setdefault(name, {'ms': 0.0, 'alloc': 0})
        p['ms'] += float(m.group(3))
        p['alloc'] += int(m.group(2))
    return phases


def ghc(tag):
    src = entry(tag, 'haskell')
    res = {'lines': count_lines(sources(tag, 'haskell')), 'tag': tag}
    for opt in ('-O0', '-O2'):
        bdir = d('build', tag, 'ghc' + opt)
        out = os.path.join(bdir, 'prog')
        cmd = ['ghc', opt, '-fforce-recomp', '-ddump-timings',
               '-i' + os.path.dirname(src), '-outputdir', bdir, src, '-o', out]
        runs = [timed(cmd) for _ in range(REPEATS)]
        b = best(runs)
        if runs[0]['rc'] == 0:
            ps = [parse_timings(r['out']) for r in runs]
            b['phases_ms_min'] = {k: min(p[k]['ms'] for p in ps if k in p) for k in ps[0]}
            b['phases_alloc'] = {k: ps[0][k]['alloc'] for k in ps[0]}
            b['program_output'] = timed([out])['out'].strip()
        b['instructions'] = instructions(cmd)
        b['cmd'] = ' '.join(cmd)
        res[opt] = b
    # front end only
    bdir = d('build', tag, 'ghc-fno-code')
    cmd = ['ghc', '-fno-code', '-fforce-recomp', '-i' + os.path.dirname(src),
           '-outputdir', bdir, src]
    res['fno_code'] = best([timed(cmd) for _ in range(REPEATS)])
    res['fno_code']['instructions'] = instructions(cmd)
    save('ghc_' + tag, res)


# ── Rust (optional whole-pipeline reference) ─────────────────────────────────

def rust(tag):
    ind = d('in_rust', tag)
    subprocess.check_call([sys.executable, os.path.join(HERE, 'gen.py'), 'single',
                           str(SINGLE[tag]), ind], stdout=subprocess.DEVNULL)
    src = os.path.join(ind, 'rust', 'prog.rs')
    res = {'lines': count_lines([src]), 'units': SINGLE[tag], 'tag': tag}
    for name, flags in (('debug', []), ('-O', ['-O'])):
        out = os.path.join(d('build', tag, 'rust'), 'prog' + name)
        cmd = ['rustc'] + flags + [src, '-o', out]
        runs = [timed(cmd) for _ in range(REPEATS)]
        b = best(runs)
        if runs[0]['rc'] == 0:
            b['program_output'] = timed([out])['out'].strip()
        b['instructions'] = instructions(cmd)
        res[name] = b
    save('rust_' + tag, res)


# ── real code ────────────────────────────────────────────────────────────────

CLI = os.path.join(ROOT, 'compiler', 'driver', 'medaka_cli.mdk')


def opened_sources(cmd):
    """Which .mdk files does this command open? (strace; one extra run.)
    Opened is not the same as checked: a file may only be fingerprinted."""
    slog = os.path.join(d('tmp'), 'strace.%d.log' % os.getpid())
    timed(['strace', '-f', '-e', 'trace=openat', '-o', slog] + cmd, env=MEDAKA_ENV)
    files = set()
    if os.path.exists(slog):
        with open(slog) as fh:
            for line in fh:
                m = re.search(r'openat\([^,]+, "([^"]+\.mdk)"[^)]*\)\s+= (\d+)', line)
                if m:
                    files.add(os.path.realpath(m.group(1)))
        os.remove(slog)
    comp = sorted(f for f in files if '/compiler/' in f)
    std = sorted(f for f in files if '/stdlib/' in f)
    return {'compiler_files': len(comp), 'compiler_lines': count_lines(comp),
            'stdlib_files': len(std), 'stdlib_lines': count_lines(std)}


def real_stages():
    """Per-stage front-end split of Medaka on its own compiler."""
    cmd = [PROFILE_MODULES, RUNTIME, CORE, CLI, os.path.join(ROOT, 'compiler'),
           os.path.join(ROOT, 'stdlib')]
    runs = [timed(cmd, env=MEDAKA_ENV) for _ in range(2)]
    res = best(runs)
    if runs[0]['rc'] == 0:
        res['perf'] = min_rows([perf_lines(r['err']) for r in runs])
        res['modules_decls'] = [l for l in runs[0]['err'].splitlines()
                                if 'modules' in l or 'typecheck' in l]
    res['sources_opened'] = opened_sources(cmd)
    save('real_stages', res)


def real():
    res = {}
    cli = CLI
    res['medaka_closure'] = opened_sources([MEDAKA, 'check', cli])

    runs = [timed([MEDAKA, 'check', cli], env=MEDAKA_ENV) for _ in range(2)]
    res['medaka_check'] = best(runs)
    if runs[0]['rc'] == 0:
        res['medaka_check']['perf'] = min_rows([perf_lines(r['err']) for r in runs])
    res['medaka_check']['instructions'] = instructions([MEDAKA, 'check', cli],
                                                       env=MEDAKA_ENV)

    real_stages()

    out = os.path.join(d('build', 'real'), 'medaka_cli_out')
    res['medaka_build_split'] = wrapped_build(
        cli, out, extra_env={'MEDAKA_CODEGEN_JOBS': '4'})

    # ocamlopt on the stdlib sources it ships with
    where = subprocess.check_output(['ocamlopt.opt', '-where'], text=True).strip()
    bdir = d('build', 'real', 'ocaml_stdlib')
    okf, ok_lines, cpu, typing_cpu, failed = [], 0, 0.0, 0.0, []
    for f in sorted(os.listdir(where)):
        if not f.endswith('.ml') or f.startswith('std_exit') or f == 'stdlib.ml':
            continue
        dst = os.path.join(bdir, f)
        shutil.copyfile(os.path.join(where, f), dst)
        r = timed(['ocamlopt.opt', '-c', '-w', '-a', '-dprofile', dst], cwd=bdir)
        if r['rc'] != 0:
            failed.append(f)
            continue
        ph = parse_dprofile(r['err'])
        okf.append(f)
        ok_lines += count_lines([dst])
        cpu += r['cpu']
        typing_cpu += ph.get('file/typing', 0.0)
    res['ocaml_stdlib'] = {'files_ok': len(okf), 'files_failed': failed,
                           'lines': ok_lines, 'cpu_sum_single_run': cpu,
                           'typing_cpu_sum': typing_cpu,
                           'note': 'one process per file, -c only (no link)'}
    save('real', res)


# ── merge and derive ─────────────────────────────────────────────────────────

def load(name):
    p = os.path.join(SCRATCH, 'results', name + '.json')
    if not os.path.exists(p):
        return None
    with open(p) as fh:
        return json.load(fh)


def g(o, *path):
    for k in path:
        if not isinstance(o, dict) or k not in o or o[k] is None:
            return None
        o = o[k]
    return o


def medaka_phases(raw, tag):
    """Seconds per phase for one size. `direct` rows come straight from a
    timer or rusage; `lex` is apportioned from the parse row by Ir share."""
    m = raw.get('medaka_' + tag)
    if not m:
        return None
    st = g(m, 'stages', 'perf') or {}
    cg = g(raw.get('callgrind_' + tag) or {}, 'stage_ir') or {}
    p = {}
    if tag in SINGLE:
        for k in ('parse', 'exhaust-guards', 'desugar', 'resolve', 'typecheck',
                  'elaborate', 'dce', 'lower', 'emit'):
            p[k] = g(st, k, 's_min')
    else:
        p['parse'] = g(st, 'load', 's_min')
        for k in ('desugar', 'resolve', 'typecheck'):
            p[k] = g(st, k, 's_min')
    p['check (whole verb)'] = g(m, 'check', 'cpu_min')
    p['emitter process'] = g(m, 'build_split', 'emitter_cpu')
    p['clang (opt+codegen+link)'] = g(m, 'build_split', 'clang_cpu')
    p['build (whole verb)'] = g(m, 'build', 'cpu_min')
    return {'s': p, 'ir': cg, 'lines': m['lines'],
            'check_instructions': g(m, 'check', 'instructions'),
            'build_instructions': g(m, 'build', 'instructions')}


def ocaml_phases(raw, tag):
    o = raw.get('ocaml_' + tag)
    if not o or 'phases_min' not in o.get('build', {}):
        return None
    ph = o['build']['phases_min']
    asm = ph.get('file/generate/assemble', 0.0) + ph.get('link/assemble', 0.0)
    p = {'parsing': ph.get('file/parsing', 0.0),
         'typing': ph.get('file/typing', 0.0),
         'transl': ph.get('file/transl', 0.0),
         'generate (cmm..emit)': ph.get('file/generate', 0.0)
         - ph.get('file/generate/assemble', 0.0),
         'assemble': asm,
         'link (c-linker)': ph.get('link/c-linker', 0.0),
         'typing only (whole process)': g(o, 'typing_only', 'cpu_min'),
         'build (whole process)': o['build']['cpu_min']}
    return {'s': p, 'lines': o['lines'],
            'build_instructions': g(o, 'build', 'instructions'),
            'typing_instructions': g(o, 'typing_only', 'instructions')}


GHC_FRONT = ('Parser', 'Renamer/typechecker', 'Desugar')
GHC_BACK = ('CoreToStg', 'CodeGen')
GHC_SKIP = ('initializing unit database', 'Chasing dependencies', 'WriteIface',
            'systool:as', 'systool:cc', 'systool:linker', 'systool:cpp')


def ghc_phases(raw, tag, opt):
    h = raw.get('ghc_' + tag)
    if not h or 'phases_ms_min' not in h.get(opt, {}):
        return None
    ph = h[opt]['phases_ms_min']
    p = {k: ph.get(k, 0.0) / 1000 for k in GHC_FRONT + GHC_BACK}
    p['Core-to-Core (all optimisation passes, tidy, prep)'] = sum(
        v for k, v in ph.items()
        if k not in GHC_FRONT + GHC_BACK + GHC_SKIP) / 1000
    inside = sum(v for k, v in ph.items()) / 1000
    # the as/cc/ld children are not in GHC's own CPU clock: by difference
    p['as + link + start-up (by difference)'] = h[opt]['cpu_min'] - inside
    p['build (whole process)'] = h[opt]['cpu_min']
    p['-fno-code (whole process)'] = g(h, 'fno_code', 'cpu_min')
    return {'s': p, 'lines': h['lines'],
            'build_instructions': g(h, opt, 'instructions')}


def net(big, floor):
    """Marginal seconds and lines over the floor program."""
    if not big or not floor:
        return None
    rows = {}
    dl = big['lines'] - floor['lines']
    for k, v in big['s'].items():
        f = floor['s'].get(k)
        if v is None or f is None:
            continue
        ds = v - f
        rows[k] = {'s': v, 's_net': ds, 'lines_per_s_net': (dl / ds) if ds > 0 else None}
    out = {'lines': big['lines'], 'lines_net': dl, 'phases': rows}
    if big.get('ir') and floor.get('ir'):
        out['ir_net'] = {k: v - floor['ir'][k] for k, v in big['ir'].items()
                         if v is not None and floor['ir'].get(k) is not None}
    for key in ('check_instructions', 'build_instructions', 'typing_instructions'):
        if big.get(key) and floor.get(key):
            out[key + '_net_per_line'] = (big[key] - floor[key]) / dl
    return out


def exponents(a, b):
    """log-log slope of net cost between two sizes, per phase."""
    if not a or not b:
        return None
    dl = math.log(b['lines_net'] / a['lines_net'])
    out = {}
    for k, rb in b['phases'].items():
        ra = a['phases'].get(k)
        if ra and ra['s_net'] > 0 and rb['s_net'] > 0:
            out[k] = math.log(rb['s_net'] / ra['s_net']) / dl
    if a.get('ir_net') and b.get('ir_net'):
        out['ir'] = {k: math.log(v / a['ir_net'][k]) / dl
                     for k, v in b['ir_net'].items()
                     if a['ir_net'].get(k, 0) > 0 and v > 0}
    return out


# The same generated program goes through every compiler, so the fair
# cross-compiler figure is net CPU seconds for the same units, grouped into
# comparable pipeline segments. Line counts differ by language (OCaml's file
# is ~15% shorter), so lines/second is reported per compiler, not as the ratio.
GROUPS = {
    'medaka': {
        'lex+parse': ['parse'],
        'names+types': ['exhaust-guards', 'desugar', 'resolve', 'typecheck'],
        'names+types (build path: elaborate)': ['exhaust-guards', 'desugar',
                                                'resolve', 'elaborate'],
        'middle (to backend IR)': ['dce', 'lower'],
        'native code (emit + clang, incl. link)': ['emit', 'clang (opt+codegen+link)'],
        'front end only, whole process': ['check (whole verb)'],
        'whole build': ['build (whole verb)'],
    },
    'ocaml': {
        'lex+parse': ['parsing'],
        'names+types': ['typing'],
        'middle (to backend IR)': ['transl'],
        'native code (emit + clang, incl. link)': ['generate (cmm..emit)', 'assemble',
                                                   'link (c-linker)'],
        'front end only, whole process': ['typing only (whole process)'],
        'whole build': ['build (whole process)'],
    },
    'ghc': {
        'lex+parse': ['Parser'],
        'names+types': ['Renamer/typechecker'],
        'middle (to backend IR)': [
            'Desugar', 'Core-to-Core (all optimisation passes, tidy, prep)',
            'CoreToStg'],
        'native code (emit + clang, incl. link)': [
            'CodeGen', 'as + link + start-up (by difference)'],
        'front end only, whole process': ['-fno-code (whole process)'],
        'whole build': ['build (whole process)'],
    },
}


def grouped(netrow, comp):
    if not netrow:
        return None
    out = {}
    for name, keys in GROUPS[comp].items():
        vals = [netrow['phases'][k]['s_net'] for k in keys if k in netrow['phases']]
        if len(vals) == len(keys):
            out[name] = sum(vals)
    return out


def same_program(nets):
    out = {}
    for tag in ('2k', '10k', '40k', 'multi'):
        gm = grouped(nets['medaka'].get(tag), 'medaka')
        row = {'medaka_s_net': gm}
        for comp, fam in (('ocaml', 'ocaml'), ('ghc-O0', 'ghc'), ('ghc-O2', 'ghc')):
            gc_ = grouped(nets[comp].get(tag), fam)
            row[comp + '_s_net'] = gc_
            if gm and gc_:
                row['medaka_over_' + comp] = {
                    k: gm[k] / gc_[k] for k in gm
                    if k in gc_ and gc_[k] > 0}
                if 'names+types (build path: elaborate)' in gm and 'names+types' in gc_:
                    row['medaka_over_' + comp]['names+types (build path: elaborate)'] = (
                        gm['names+types (build path: elaborate)'] / gc_['names+types'])
        out[tag] = row
    return out


def derive(raw):
    out = {'net_of_floor': {}, 'exponent': {}}
    getters = {
        'medaka': medaka_phases,
        'ocaml': ocaml_phases,
        'ghc-O0': lambda r, t: ghc_phases(r, t, '-O0'),
        'ghc-O2': lambda r, t: ghc_phases(r, t, '-O2'),
    }
    for comp, get in getters.items():
        nets = {}
        for tag, floor in (('2k', 'floor'), ('10k', 'floor'), ('40k', 'floor'),
                           ('multi', 'mfloor')):
            nets[tag] = net(get(raw, tag), get(raw, floor))
        out['net_of_floor'][comp] = nets
        out['exponent'][comp] = {'2k->10k': exponents(nets['2k'], nets['10k']),
                                 '10k->40k': exponents(nets['10k'], nets['40k'])}
    out['same_program_cpu_ratio'] = same_program(out['net_of_floor'])
    # Medaka lexing is inside the `parse` timer; apportion it by Ir share.
    lex = {}
    for tag, floor in (('2k', 'floor'), ('10k', 'floor'), ('multi', 'mfloor')):
        a = g(raw, 'callgrind_' + tag, 'stage_ir')
        b = g(raw, 'callgrind_' + floor, 'stage_ir')
        n = out['net_of_floor']['medaka'].get(tag)
        if not a or not b or not n or not a.get('lex') or not a.get('parse'):
            continue
        whole = 'load' if tag == 'multi' else 'parse'
        share = (a['lex'] - b['lex']) / (a[whole] - b[whole])
        ps = n['phases']['parse']['s_net']
        lex[tag] = {'lex_ir_share_of_parse': share,
                    'lex_s_net_inferred': ps * share,
                    'lex_lines_per_s_inferred': n['lines_net'] / (ps * share)}
    out['medaka_lex_inferred'] = lex
    # Rust: whole pipeline only, per unit (its file has more lines per unit).
    rust = {}
    f = raw.get('rust_floor')
    for tag in ('2k', '10k', '40k'):
        r = raw.get('rust_' + tag)
        m = out['net_of_floor']['medaka'].get(tag)
        if not r or not f:
            continue
        row = {'lines': r['lines'], 'units': r['units']}
        for mode in ('debug', '-O'):
            if 'cpu_min' not in r[mode]:
                continue
            ds = r[mode]['cpu_min'] - f[mode]['cpu_min']
            row[mode] = {'cpu': r[mode]['cpu_min'], 'cpu_net': ds,
                         'lines_per_s_net': (r['lines'] - f['lines']) / ds,
                         'maxrss_kb': r[mode]['maxrss_kb_max']}
            if m:
                row[mode]['medaka_build_over_rustc'] = (
                    m['phases']['build (whole verb)']['s_net'] / ds)
        rust[tag] = row
    out['rust_whole_pipeline'] = rust
    return out


def merge():
    res = {'raw': {}, 'derived': {}}
    for f in sorted(os.listdir(d('results'))):
        if f.endswith('.json'):
            res['raw'][f[:-5]] = load(f[:-5])
    res['derived'] = derive(res['raw'])
    res['meta'] = {
        'medaka': subprocess.run([MEDAKA, '--version'], capture_output=True,
                                 text=True).stdout.strip(),
        'ocamlopt': subprocess.run(['ocamlopt.opt', '-version'], capture_output=True,
                                   text=True).stdout.strip(),
        'ghc': subprocess.run(['ghc', '--numeric-version'], capture_output=True,
                              text=True).stdout.strip(),
        'clang': subprocess.run(['clang', '--version'], capture_output=True,
                                text=True).stdout.splitlines()[0],
        'repeats': REPEATS, 'units': {'single': SINGLE, 'multi': MULTI},
    }
    with open(os.path.join(HERE, 'results.json'), 'w') as fh:
        json.dump(res, fh, indent=1, sort_keys=True)
    print('wrote results.json')


def table():
    """Print the derived tables as Markdown (reads results.json)."""
    with open(os.path.join(HERE, 'results.json')) as fh:
        res = json.load(fh)
    dv = res['derived']
    for comp, nets in dv['net_of_floor'].items():
        print('\n### %s — seconds (raw / net of floor) and net lines per second\n' % comp)
        tags = [t for t in ('2k', '10k', '40k', 'multi') if nets.get(t)]
        phases = []
        for t in tags:
            for k in nets[t]['phases']:
                if k not in phases:
                    phases.append(k)
        print('| phase | ' + ' | '.join(
            '%s (%d lines)' % (t, nets[t]['lines']) for t in tags) + ' |')
        print('|---|' + '---:|' * len(tags))
        for k in phases:
            cells = []
            for t in tags:
                r = nets[t]['phases'].get(k)
                if not r:
                    cells.append('—')
                    continue
                lps = ('%s l/s' % format(int(r['lines_per_s_net']), ',')
                       if r['lines_per_s_net'] else 'n/a')
                cells.append('%.3f / %.3f s; %s' % (r['s'], r['s_net'], lps))
            print('| %s | %s |' % (k, ' | '.join(cells)))
        for span, ex in dv['exponent'][comp].items():
            if not ex:
                continue
            print('\nscaling exponent %s: ' % span + ', '.join(
                '%s %.2f' % (k, v) for k, v in ex.items() if k != 'ir'))
            if ex.get('ir'):
                print('  by Ir: ' + ', '.join(
                    '%s %.2f' % (k, v) for k, v in ex['ir'].items()))


def main(argv):
    if len(argv) < 2:
        sys.stderr.write(__doc__)
        return 2
    cmd = argv[1]
    if cmd == 'gen':
        gen()
    elif cmd in ('medaka', 'ocaml', 'ghc', 'callgrind', 'rust', 'gcshare'):
        {'medaka': medaka, 'ocaml': ocaml, 'ghc': ghc, 'callgrind': callgrind,
         'rust': rust, 'gcshare': gcshare}[cmd](argv[2])
    elif cmd == 'real':
        real()
    elif cmd == 'real_stages':
        real_stages()
    elif cmd == 'seq':
        # seq medaka:2k ocaml:2k real ...  — several steps in one process
        for step in argv[2:]:
            rc = main([argv[0]] + step.split(':'))
            if rc:
                return rc
    elif cmd == 'merge':
        merge()
    elif cmd == 'table':
        table()
    elif cmd == 'all':
        gen()
        for tag in list(SINGLE) + list(MULTI):
            medaka(tag)
            ocaml(tag)
            ghc(tag)
        for tag in ('floor', '2k', '10k', 'mfloor', 'multi'):
            callgrind(tag)
            gcshare(tag)
        for tag in SINGLE:
            rust(tag)
        real()
        merge()
    else:
        sys.stderr.write(__doc__)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
