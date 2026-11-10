import os, pathlib, subprocess, re, json, shutil, hashlib
root=pathlib.Path(os.environ["MANAGED_ROOT"])
d=pathlib.Path(os.environ["MANAGED_WORK"])
llvm=pathlib.Path(os.environ["MANAGED_LLVM"])
def run(args,**kw):
    p=subprocess.run(list(map(str,args)),capture_output=True,text=True,timeout=300,**kw)
    if p.returncode: raise RuntimeError(f'{args}: {p.returncode}\n{p.stdout}{p.stderr}')
    return p
for name in ['bench','graph']:
    shutil.copy2(root/'archive/findings/precise-gc-pilot'/f'{name}.mdk',d/f'{name}.mdk')
(d/'branch.mdk').write_text('''data Leaf = Leaf { n : Int }
data Pair = Pair { left : Leaf, right : Leaf }
leaf : Int -> Leaf
leaf n = Leaf { n = n }
pair : Leaf -> Leaf -> Pair
pair a b = Pair { left = a, right = b }
choose : Bool -> Leaf -> Leaf -> Leaf
choose flag a b = if flag then a else b
score : Pair -> Int
score p = p.left.n + p.right.n
branch : Int -> Int
branch n =
  let old = choose (n < 128) (leaf n) (leaf (n + 1))
  score (pair old (leaf 3))
main = branch 20
''')
(d/'boolean.mdk').write_text('''data Flags = Flags { flag : Bool }
flags : Bool -> Flags
flags flag = Flags { flag = flag }
choose : Bool -> Flags -> Flags -> Flags
choose condition a b = if condition then a else b
boolean : Int -> Bool
boolean n = (choose (n < 128) (flags True) (flags False)).flag
main = boolean 20
''')
for fixture in ['bench','graph','branch','boolean']:
    for managed in [False,True]:
        mode='managed' if managed else 'ordinary'
        p=run([d/'emitter',root/'stdlib/runtime.mdk',d/f'{fixture}.mdk'],env=dict(os.environ,MEDAKA_MANAGED_PILOT=str(int(managed))))
        assert not p.stderr,p.stderr
        (d/f'{fixture}-{mode}.ll').write_text(p.stdout)
        print('emitted',fixture,mode,flush=True)
for name in ['bridge.S','stackmap.c','copy.c']:
    shutil.copy2(root/'archive/findings/gc-statepoints'/name,d/name)
shutil.copy2(pathlib.Path(__file__).resolve().parent/'copy_support.c',d/'copy_support.c')
boehm=(root/'archive/findings/gc-statepoints/boehm.c').read_text()
boehm=boehm.replace('int mdk_program_main(int argc, char **argv) { (void)argc; (void)argv; return 0; }','')
(d/'boehm.c').write_text(boehm)
run([llvm/'clang','-O2','-Dmain=medaka_unused_main','-c',root/'runtime/medaka_rt.c','-o',d/'medaka_rt.o'])
rows=[]
for fixture,entry in [('bench','kernel'),('graph','graph'),('branch','branch'),('boolean','boolean')]:
    symbol='mdk.user.'+('m5f5f757365725f5f__'+entry).encode().hex()
    driver='''#include <stdint.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <valgrind/callgrind.h>
extern uint64_t kernel(uint64_t) __asm__("SYMBOL");
extern uint64_t invoke(uint64_t (*)(uint64_t), uint64_t);
extern void report_stats(void);
int main(int argc, char **argv) {
    uint64_t n=argc>1?strtoull(argv[1],0,10):1000, sum=0;
    CALLGRIND_START_INSTRUMENTATION;
    CALLGRIND_TOGGLE_COLLECT;
    for(uint64_t i=0;i<n;++i) sum+=invoke(kernel,2*(i%256)+1)>>1;
    CALLGRIND_TOGGLE_COLLECT;
    CALLGRIND_STOP_INSTRUMENTATION;
    printf("%" PRIu64 "\\n",sum);
    report_stats();
}
'''.replace('SYMBOL',symbol)
    (d/f'{fixture}-driver.c').write_text(driver)
    for mode in ['ordinary','managed']:
        ir=(d/f'{fixture}-{mode}.ll').read_text()
        needle=f'define internal i64 @{symbol}('
        assert ir.count(needle)==1
        ir=ir.replace(needle,f'define i64 @{symbol}(')
        ir=ir.replace('@mdk_managed_alloc(', '@allocate(') if mode=='managed' else ir.replace('@mdk_alloc(', '@allocate(')
        for variant in ['inline','noinline']:
            src=ir
            if variant=='noinline':
                src='\n'.join(line[:-2]+' noinline {' if line.startswith('define ') else line for line in src.splitlines())+'\n'
            # gc must follow function attributes in LLVM's define grammar.
            src=src.replace(' gc "statepoint-example" noinline',' noinline gc "statepoint-example"')
            stem=f'{fixture}-{mode}-{variant}'
            (d/f'{stem}-input.ll').write_text(src)
            passes='default<O2>' + (',rewrite-statepoints-for-gc' if mode=='managed' else '') + ',verify'
            run([llvm/'opt','-S','-passes='+passes,d/f'{stem}-input.ll','-o',d/f'{stem}.ll'])
            run([llvm/'llc','-O2','-filetype=obj',d/f'{stem}.ll','-o',d/f'{stem}.o'])
            if mode=='managed':
                run([llvm/'llvm-objcopy','--globalize-symbol=__LLVM_StackMaps',d/f'{stem}.o'])
                (d/f'{stem}.stackmaps').write_text(run([llvm/'llvm-readobj','--stackmap',d/f'{stem}.o']).stdout)
            for runtime in (['boehm','copy'] if mode=='managed' else ['boehm']):
                name=f'{stem}-{runtime}'
                files=[d/f'{stem}.o',d/f'{runtime}.c',d/'bridge.S',d/f'{fixture}-driver.c']
                if runtime=='copy': files.extend([d/'stackmap.c',d/'copy_support.c'])
                else: files.append(d/'medaka_rt.o')
                run([llvm/'clang','-O2','-no-pie',*files,'-lgc','-lm','-lpthread','-ldl','-o',d/name])
                env=dict(os.environ,GC_INITIAL_HEAP_SIZE='2147483648',GC_PILOT_STRESS='1',GC_PILOT_PROTECT='1',GC_PILOT_HEAP='4096')
                p=run([d/name,'1000'],env=env)
                expected=sum(2*(i%256)+2 if fixture=='bench' else (i%256)+22 if fixture=='graph' else int(i%256<128) if fixture=='boolean' else (i%256)+int(i%256>=128)+3 for i in range(1000))
                assert p.stdout==str(expected)+'\n',(name,p.stdout,expected)
                rows.append(dict(arm=name,stdout=p.stdout,stats=p.stderr))
                print(name,p.stdout.strip(),p.stderr.strip(),flush=True)
(d/'correctness.json').write_text(json.dumps(rows,indent=2)+'\n')
