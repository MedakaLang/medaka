import hashlib, json, os, shlex, subprocess, sys
from pathlib import Path

tree, out = (Path(v).resolve() for v in sys.argv[1:])
out.mkdir(parents=True, exist_ok=False)
env = {k:v for k,v in os.environ.items() if not k.startswith(('MEDAKA_', 'GC_'))}
env.update(PATH='/usr/lib/llvm-21/bin:/usr/bin:/bin', MEDAKA_ROOT=str(tree), MEDAKA_STRICT='1', GC_MARKERS='1', MEDAKA_NO_LTO='1')
sha = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
def run(args, name):
    with (out/(name+'.stdout')).open('w') as stdout, (out/(name+'.stderr')).open('w') as stderr:
        subprocess.run(args, cwd=tree, env=env, stdout=stdout, stderr=stderr, check=True)

run([str(tree/'medaka'), '--version'], 'fresh')
run([str(tree/'medaka'), 'build', str(tree/'compiler/driver/medaka_cli.mdk'), '--allow-internal', '--keep-ir', '-o', str(out/'built')], 'build')
stamp=(tree/'.medaka.srcstamp').read_text().strip()
assert len(stamp)==64 and all(c in '0123456789abcdef' for c in stamp)
(out/'stamp.c').write_text('const char mdk_build_fingerprint_str[] = "'+stamp+'";\nconst long long mdk_gc_initial_heap_bytes = 134217728;\n')
(out/'count.c').write_text('''#include <gc/gc.h>
#include <stdio.h>
#include <stdlib.h>
__attribute__((destructor)) static void report_bytes(void) {
  size_t bytes = GC_get_total_bytes();
  const char *path = getenv("STARTUP_ALLOC_OUT");
  if (!path) abort();
  FILE *f = fopen(path, "w");
  if (!f) abort();
  fprintf(f, "%zu\\n", bytes);
  if (fclose(f)) abort();
}
''')
gc=shlex.split(subprocess.check_output(['pkg-config','--cflags','--libs','bdw-gc'],text=True))
run(['clang','-O2','-c',str(out/'built.ll'),'-o',str(out/'program.o')], 'opt')
for kind in ('plain','counted'):
    args=['clang','-O2','-pthread','-I'+str(tree/'runtime'),str(out/'program.o'),str(tree/'runtime/medaka_rt.c'),str(out/'stamp.c')]
    if kind=='counted': args.append(str(out/'count.c'))
    run(args+gc+['-lm','-o',str(out/kind)],'link-'+kind)
result={'tree':str(tree),'compiler_sha256':sha(tree/'medaka'),'fingerprint':stamp,'ir_sha256':sha(out/'built.ll'),'plain_sha256':sha(out/'plain'),'counted_sha256':sha(out/'counted'),'profile':'non-LTO -O2, original runtime allocators, GC_get_total_bytes at exit','cases':{}}
for case,args in [('version',['--version']),('hello',['run',str(tree/'test/native_cli_fixtures/run/hello.mdk')])]:
    plain=subprocess.run([str(out/'plain'),*args],env=env,cwd=tree,capture_output=True,text=True,check=True)
    counts=[]
    for i in range(3):
        e=dict(env, STARTUP_ALLOC_OUT=str(out/(case+'.bytes')))
        counted=subprocess.run([str(out/'counted'),*args],env=e,cwd=tree,capture_output=True,text=True,check=True)
        assert (plain.stdout,plain.stderr)==(counted.stdout,counted.stderr)
        assert not plain.stderr
        if case=='hello': assert plain.stdout=='hello, medaka\n'
        counts.append(int((out/(case+'.bytes')).read_text()))
    assert len(set(counts))==1, counts
    result['cases'][case]={'bytes':counts,'stdout':plain.stdout,'stderr':plain.stderr}
    print(case,counts,flush=True)
(out/'result.json').write_text(json.dumps(result,indent=2)+'\n')
