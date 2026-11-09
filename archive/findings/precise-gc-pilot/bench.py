import hashlib, json, os, pathlib, re, subprocess
from toolchain import c_flags, link_flags

root = pathlib.Path(os.environ["MEDAKA_PILOT_ROOT"])
d = pathlib.Path(os.environ["MEDAKA_PILOT_WORK"])
clang = os.environ.get("CC", "clang")
symbol = 'mdk.user.' + 'm5f5f757365725f5f__kernel'.encode().hex()
assert '@' + symbol + '(' in (d / 'bench-rooted.ll').read_text()
for arm in ['normal', 'rooted']:
    ir = (d / ('bench-' + arm + '.ll')).read_text()
    needle = 'define internal i64 @' + symbol + '('
    assert ir.count(needle) == 1
    ir = ir.replace(needle, 'define i64 @' + symbol + '(')
    (d / ('bench-' + arm + '-external.ll')).write_text(ir)
    controlled, count = re.subn(r'^(define (?:internal )?i64 @[^\n]+\)) \{', r'\1 noinline {', ir, flags=re.M)
    assert count == 5, count
    (d / ('bench-' + arm + '-noinline.ll')).write_text(controlled)
(d / 'driver.c').write_text('''
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <valgrind/callgrind.h>
extern int64_t kernel(int64_t) __asm__("SYMBOL");
int benchmark_program_main(int argc, char **argv) {
    uint64_t n = argc > 1 ? strtoull(argv[1], 0, 10) : 20000;
    uint64_t sum = 0;
    CALLGRIND_START_INSTRUMENTATION;
    CALLGRIND_TOGGLE_COLLECT;
    for (uint64_t i = 0; i < n; ++i) sum += kernel((i % 256) * 2 + 1) >> 1;
    CALLGRIND_TOGGLE_COLLECT;
    CALLGRIND_STOP_INSTRUMENTATION;
    printf("%" PRIu64 "\\n", sum);
    return 0;
}
'''.replace('SYMBOL', symbol))
(d / 'rooted_boehm.c').write_text('''
#include <stdint.h>
typedef struct Frame { struct Frame *previous; uint64_t *slots; uint64_t count; } Frame;
static Frame *roots;
extern void *mdk_alloc(int64_t);
void mdk_gc_enter(Frame *f, uint64_t *slots, uint64_t count) {
    f->previous = roots; f->slots = slots; f->count = count; roots = f;
}
void mdk_gc_leave(Frame *f) { roots = f->previous; }
void *mdk_gc_alloc_record(uint64_t fields) { return mdk_alloc((fields + 1) * 8); }
''')
def run(args, **kw):
    p = subprocess.run([str(a) for a in args], text=True, capture_output=True, timeout=300, **kw)
    if p.returncode:
        raise RuntimeError(f'{args}: exit {p.returncode}\n{p.stdout}{p.stderr}')
    return p
run([clang, '-O2', *c_flags(), '-c', '-Dmdk_program_main=benchmark_program_main', root / 'runtime/medaka_rt.c', '-o', d / 'boehm.o'])
run([clang, '-O2', '-c', '-Dmdk_program_main=benchmark_program_main', root / 'runtime/medaka_gc_pilot.c', '-o', d / 'copy.o'])
run([clang, '-O2', '-c', d / 'rooted_boehm.c', '-o', d / 'rooted_boehm.o'])
run([clang, '-O2', '-c', d / 'driver.c', '-o', d / 'driver.o'])
arms = {
    'normal-boehm': ['bench-normal-external.ll', 'boehm.o'],
    'rooted-boehm': ['bench-rooted-external.ll', 'boehm.o', 'rooted_boehm.o'],
    'rooted-copy': ['bench-rooted-external.ll', 'copy.o'],
    'normal-boehm-noinline': ['bench-normal-noinline.ll', 'boehm.o'],
    'rooted-boehm-noinline': ['bench-rooted-noinline.ll', 'boehm.o', 'rooted_boehm.o'],
    'rooted-copy-noinline': ['bench-rooted-noinline.ll', 'copy.o'],
}
for name, files in arms.items():
    run([clang, '-Wno-override-module', '-O2', *[d / f for f in files], d / 'driver.o', *link_flags(), '-o', d / name])
rows = []
for name in arms:
    for count in [20000, 200000]:
        out = d / f'{name}-{count}.callgrind'
        env = dict(os.environ, GC_INITIAL_HEAP_SIZE='2147483648', GC_PILOT_HEAP='1048576', GC_PILOT_STATS=str(d / f'{name}-{count}.stats.json'))
        for k in ['GC_PILOT_STRESS', 'GC_PILOT_PROTECT']:
            env.pop(k, None)
        p = run(['valgrind', '--tool=callgrind', '--instr-atstart=no', '--collect-atstart=no', '--callgrind-out-file=' + str(out), d / name, str(count)], env=env)
        expected = sum(2 * (i % 256) + 2 for i in range(count))
        assert p.stdout == str(expected) + '\n', (name, p.stdout, expected)
        events = int(re.search(r'^totals: (\d+)', out.read_text(), re.M)[1])
        assert events > count
        row = dict(arm=name, iterations=count, instructions=events, checksum=expected,
                   sha256=hashlib.sha256((d / name).read_bytes()).hexdigest())
        if name.startswith('rooted-copy'):
            row['gc'] = json.loads((d / f'{name}-{count}.stats.json').read_text())
        rows.append(row)
        print(json.dumps(row), flush=True)
(d / 'benchmark.json').write_text(json.dumps(rows, indent=2) + '\n')
