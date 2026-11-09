import os,pathlib,subprocess,shutil,json,re
root=pathlib.Path(os.environ["GENERIC_ROOT"])
d=pathlib.Path(os.environ["GENERIC_WORK"])
llvm=pathlib.Path(os.environ["GENERIC_LLVM"])
def run(args,**kw):
    p=subprocess.run(list(map(str,args)),capture_output=True,text=True,timeout=180,**kw)
    if p.returncode: raise RuntimeError(f'{args}: exit {p.returncode}\n{p.stdout}{p.stderr}')
    return p
for name in ['copy.c','stackmap.c','bridge.S','boehm.c']:
    shutil.copy2(root/'archive/findings/gc-statepoints'/name,d/name)
(d/'driver.c').write_text('''#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <inttypes.h>
#include <string.h>
#include <valgrind/callgrind.h>
extern uint64_t scalar(uint64_t), immediate(uint64_t), mixed(uint64_t), field(uint64_t), eliminate(uint64_t);
extern uint64_t invoke(uint64_t (*)(uint64_t),uint64_t);
extern void report_stats(void);
int main(int argc,char **argv) {
    uint64_t count=argc>1?strtoull(argv[1],0,10):1000;
    uint64_t (*fn)(uint64_t)=scalar;
    if(argc>2 && !strcmp(argv[2],"immediate")) fn=immediate;
    if(argc>2 && !strcmp(argv[2],"mixed")) fn=mixed;
    if(argc>2 && !strcmp(argv[2],"field")) fn=field;
    if(argc>2 && !strcmp(argv[2],"eliminate")) fn=eliminate;
    static const uint64_t edge[]={1,3,UINT64_MAX,UINT64_MAX-2,0x8000000000000001ULL,0x7fffffffffffffffULL};
    uint64_t sum=0;
    CALLGRIND_START_INSTRUMENTATION;
    CALLGRIND_TOGGLE_COLLECT;
    for(uint64_t i=0;i<count;++i) {
        uint64_t value=argc>3?edge[i%6]:2*(i%256)+1;
        uint64_t got=invoke(fn,value);
        if(got!=value) {fprintf(stderr,"mismatch: %" PRIx64 " != %" PRIx64 "\\n",got,value); return 90;}
        sum+=got;
    }
    CALLGRIND_TOGGLE_COLLECT;
    CALLGRIND_STOP_INSTRUMENTATION;
    printf("%" PRIu64 "\\n",sum);
    report_stats();
}
''')
run([llvm/'clang','-O2','-Dmain=medaka_unused_main','-c',root/'runtime/medaka_rt.c','-o',d/'medaka_rt.o'])
source=(d/'probe.ll').read_text()
run([llvm/'opt','-S','-passes=default<O2>,verify',d/'callee.ll','-o',d/'callee-opt.ll'])
rows=[]
for variant in ['inline','noinline']:
    src=source
    if variant=='noinline':
        src='\n'.join(line.replace(' gc "',' noinline gc "') if line.startswith('define ') and 'noinline' not in line else line for line in src.splitlines())+'\n'
    (d/(variant+'.ll')).write_text(src)
    for mode in ['ordinary','late']:
        stem=variant+'-'+mode
        run([llvm/'opt','-S','-passes=default<O2>,verify',d/(variant+'.ll'),'-o',d/(stem+'-opt.ll')])
        run([llvm/'llvm-link','-S',d/(stem+'-opt.ll'),d/'callee-opt.ll','-o',d/(stem+'-linked.ll')])
        passes=('rewrite-statepoints-for-gc,' if mode=='late' else '')+'verify'
        run([llvm/'opt','-S','-passes='+passes,d/(stem+'-linked.ll'),'-o',d/(stem+'.ll')])
        run([llvm/'llc','-O2','-filetype=obj',d/(stem+'.ll'),'-o',d/(stem+'.o')])
        if mode=='late':
            run([llvm/'llvm-objcopy','--globalize-symbol=__LLVM_StackMaps',d/(stem+'.o')])
            (d/(stem+'.stackmaps')).write_text(run([llvm/'llvm-readobj','--stackmap',d/(stem+'.o')]).stdout)
        for runtime in (['boehm','copy'] if mode=='late' else ['boehm']):
            name=stem+'-'+runtime
            files=[d/(stem+'.o'),d/(runtime+'.c'),d/'bridge.S',d/'driver.c']
            if runtime=='copy':files.append(d/'stackmap.c')
            else: files.append(d/'medaka_rt.o')
            run([llvm/'clang','-O2','-no-pie',*files,'-lgc','-lm','-lpthread','-ldl','-o',d/name])
            for case in ['scalar','immediate','mixed','field','eliminate']:
                for edge in [False,True]:
                    p=run([d/name,'1000',case]+(['edge'] if edge else []),env=dict(os.environ,GC_PILOT_STRESS='1',GC_PILOT_PROTECT='1',GC_PILOT_HEAP='4096'))
                    rows.append(dict(arm=name,case=case,edge=edge,stdout=p.stdout,stats=p.stderr))
                    print(name,case,edge,p.stderr.strip(),flush=True)
(d/'correctness.json').write_text(json.dumps(rows,indent=2)+'\n')
