import json, os, pathlib, subprocess
from toolchain import c_flags, link_flags
d = pathlib.Path(os.environ["MEDAKA_PILOT_WORK"])
root = pathlib.Path(os.environ["MEDAKA_PILOT_ROOT"])
clang = os.environ.get("CC", "clang")
(d / 'alloc_control.c').write_text('''
#include <stdint.h>
#include <inttypes.h>
#include <stdio.h>
static uint64_t calls, bytes;
extern void *pilot_real_alloc(int64_t n);
void *mdk_alloc(int64_t n) { ++calls; bytes += n; return pilot_real_alloc(n); }
__attribute__((destructor)) static void report(void) {
    fprintf(stderr, "{\\"allocations\\":%" PRIu64 ",\\"requested_bytes\\":%" PRIu64 "}\\n", calls, bytes);
}
''')
rows = []
subprocess.run([clang, '-O2', *c_flags(), '-c', '-Dmdk_program_main=benchmark_program_main',
                '-Dmdk_alloc=pilot_real_alloc', str(root / 'runtime/medaka_rt.c'),
                '-o', str(d / 'boehm_counted.o')], check=True)
for arm in ['normal', 'rooted']:
    for inline in ['external', 'noinline']:
        name = 'alloc-' + arm + '-' + inline
        files = [d / ('bench-' + arm + '-' + inline + '.ll'), d / 'boehm_counted.o', d / 'driver.o', d / 'alloc_control.c']
        if arm == 'rooted': files.append(d / 'rooted_boehm.o')
        subprocess.run([clang, '-Wno-override-module', '-O2', *map(str, files), *link_flags(), '-o', str(d / name)], check=True)
        p = subprocess.run([str(d / name), '1000'], env=dict(os.environ, GC_INITIAL_HEAP_SIZE='2147483648'), capture_output=True, text=True, check=True)
        assert p.stdout == '251432\n'
        counts = json.loads(p.stderr)
        assert counts['allocations'] == (0 if (arm, inline) == ('normal', 'external') else 7000), counts
        rows.append(dict(arm=arm, mode=inline, **counts))
(d / 'allocations.json').write_text(json.dumps(rows, indent=2) + '\n')
print(json.dumps(rows, indent=2))
