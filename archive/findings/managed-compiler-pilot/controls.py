import os,pathlib,subprocess,re,json
root=pathlib.Path(os.environ["MANAGED_ROOT"])
d=pathlib.Path(os.environ["MANAGED_WORK"])
llvm=pathlib.Path(os.environ["MANAGED_LLVM"])
def run(args,**kw):
    p=subprocess.run(list(map(str,args)),capture_output=True,text=True,timeout=300,**kw)
    if p.returncode: raise RuntimeError(f'{args}: {p.returncode}\n{p.stdout}{p.stderr}')
    return p
env=dict(os.environ,GC_PILOT_STRESS='1',GC_PILOT_PROTECT='1',GC_PILOT_HEAP='4096')
runtime=(d/'copy.c').read_text()
rows=[]
for mutation in ['roots','fields','reloads']:
    for fixture in ['bench','graph','branch']:
        stem=fixture+'-managed-noinline'
        obj=d/(stem+'.o')
        rt=runtime
        if mutation=='roots':
            assert rt.count('relocate_stack(sp, pc, forward);')==1
            rt=rt.replace('relocate_stack(sp, pc, forward);','(void)sp; (void)pc;')
        if mutation=='fields':
            assert rt.count('i = 0; i < o->fields')==1
            rt=rt.replace('i = 0; i < o->fields','i = 1; i < o->fields')
        if mutation=='reloads':
            ir=(d/(stem+'.ll')).read_text()
            ir,n=re.subn(r'^(\s*)(%[\w.]+) = call coldcc ptr addrspace\(1\) @llvm.experimental.gc.relocate.p1\(.*\) ; \(([^,]+), ([^)]+)\)',r'\1\2 = getelementptr i8, ptr addrspace(1) \4, i64 0',ir,flags=re.M)
            assert n>=5,n
            path=d/(fixture+'-broken-reloads.ll'); path.write_text(ir)
            obj=d/(fixture+'-broken-reloads.o')
            run([llvm/'opt','-passes=verify','-disable-output',path])
            run([llvm/'llc','-O2','-filetype=obj',path,'-o',obj])
            run([llvm/'llvm-objcopy','--globalize-symbol=__LLVM_StackMaps',obj])
        c=d/('broken-'+mutation+'.c'); c.write_text(rt)
        exe=d/(fixture+'-broken-'+mutation)
        run([llvm/'clang','-O2','-no-pie',obj,c,d/'stackmap.c',d/'bridge.S',d/(fixture+'-driver.c'),d/'copy_support.c','-o',exe])
        p=subprocess.run([str(exe),'1000'],env=env,text=True,capture_output=True,timeout=30)
        row=dict(mutation=mutation,case=fixture,exit=p.returncode,stdout=p.stdout,stderr=p.stderr)
        rows.append(row)
        if mutation!='fields' or fixture=='graph': assert p.returncode!=0,row
(d/'controls.json').write_text(json.dumps(rows,indent=2)+'\n')
cases={
 'global':'value : Int\nvalue = 7\nmain = value\n',
 'recursive':'go : Int -> Int\ngo n = if n < 1 then 0 else go (n - 1)\nmain = go 2\n',
 'mutual':'f : Int -> Int\nf n = g n\ng : Int -> Int\ng n = f n\nmain = f 1\n',
 'array':'main =\n  let xs = [|1, 2|]\n  42\n',
 'list':'main =\n  let xs = [1, 2]\n  42\n',
 'float':'main = 1.5\n',
 'string':'main = "hello"\n',
 'lambda':'main =\n  let f = x => x\n  f 42\n',
 'foreign':'main =\n  putStrLn "hello"\n  42\n',
 'dead-function':'bad : Int -> Int\nbad n =\n  let xs = [n]\n  42\nmain = 42\n',
 'untaken-branch':'f : Bool -> Int\nf flag = if flag then 42 else\n  let xs = [1]\n  42\nmain = f True\n',
 'mutable-field':'data Cell = Cell { value : Int }\nget : Cell -> Int\nget c = c.value\nmain = get (Cell { value = 42 })\n',
 'generic-call':'ident : a -> a\nident x = x\nmain = ident 42\n',
 'mixed-layout':'data Box a = Box { item : a }\nmain =\n  let a = Box { item = 42 }\n  let b = Box { item = True }\n  if b.item then a.item else 0\n',
 'nullary':'data Empty = Empty\nmain =\n  let e = Empty\n  42\n',
}
rows=[]
for name,src in cases.items():
    path=d/(name+'-refusal.mdk'); path.write_text(src)
    p=subprocess.run([str(d/'emitter'),str(root/'stdlib/runtime.mdk'),str(path)],env=dict(os.environ,MEDAKA_MANAGED_PILOT='1'),text=True,capture_output=True,timeout=30)
    row=dict(name=name,exit=p.returncode,stdout=p.stdout,stderr=p.stderr); rows.append(row)
    assert p.returncode!=0 and p.stdout=='' and 'managed pilot:' in p.stderr,row
(d/'refusals.json').write_text(json.dumps(rows,indent=2)+'\n')
print('passed mutation and admission controls')
