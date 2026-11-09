import os,pathlib,subprocess,re,json
d=pathlib.Path(os.environ["STATEPOINT_WORK"])
llvm=pathlib.Path(os.environ["STATEPOINT_LLVM"])
def run(args):
    p=subprocess.run(list(map(str,args)),text=True,capture_output=True,timeout=120)
    if p.returncode: raise RuntimeError(p.stderr)
    return p
runtime=(d/'copy.c').read_text()
rows=[]
env=dict(os.environ,GC_PILOT_STRESS='1',GC_PILOT_PROTECT='1',GC_PILOT_HEAP='4096')
for mutation in ['roots','fields','reloads']:
    obj=d/'noinline-late.o'
    rt=runtime
    if mutation=='roots':
        assert rt.count('relocate_stack(sp, pc, forward);')==1
        rt=rt.replace('relocate_stack(sp, pc, forward);','(void)sp; (void)pc;')
    if mutation=='fields':
        assert rt.count('i = 0; i < o->fields')==1
        rt=rt.replace('i = 0; i < o->fields','i = 1; i < o->fields')
    if mutation=='reloads':
        ir=(d/'noinline-late.ll').read_text()
        ir,n=re.subn(r'^(\s*)(%[\w.]+) = call coldcc ptr addrspace\(1\) @llvm.experimental.gc.relocate.p1\(.*\) ; \(([^,]+), ([^)]+)\)',r'\1\2 = getelementptr i8, ptr addrspace(1) \4, i64 0',ir,flags=re.M)
        assert n>=20,n
        (d/'broken-reloads.ll').write_text(ir)
        obj=d/'broken-reloads.o'
        run([llvm/'opt','-passes=verify','-disable-output',d/'broken-reloads.ll'])
        run([llvm/'llc','-O2','-filetype=obj',d/'broken-reloads.ll','-o',obj])
        run([llvm/'llvm-objcopy','--globalize-symbol=__LLVM_StackMaps',obj])
    c=d/('broken-'+mutation+'.c'); c.write_text(rt)
    exe=d/('broken-'+mutation)
    run([llvm/'clang','-O2','-no-pie',obj,c,d/'stackmap.c',d/'bridge.S',d/'driver.c','-o',exe])
    for case in ['kernel','graph','live']:
        p=subprocess.run([str(exe),'1000',case],env=env,text=True,capture_output=True,timeout=30)
        row=dict(mutation=mutation,case=case,exit=p.returncode,stdout=p.stdout,stderr=p.stderr)
        rows.append(row)
        if mutation!='fields' or case=='graph': assert p.returncode!=0,row
(d/'controls.json').write_text(json.dumps(rows,indent=2)+'\n')
print(json.dumps(rows,indent=2))
