import os,pathlib,subprocess,re,json
d=pathlib.Path(os.environ["GENERIC_WORK"])
llvm=pathlib.Path(os.environ["GENERIC_LLVM"])
def run(args,**kw):
    p=subprocess.run(list(map(str,args)),capture_output=True,text=True,timeout=180,**kw)
    if p.returncode: raise RuntimeError(f'{args}: exit {p.returncode}\n{p.stdout}{p.stderr}')
    return p
env=dict(os.environ,GC_PILOT_STRESS='1',GC_PILOT_PROTECT='1',GC_PILOT_HEAP='4096')
rows=[]
for variant in ['inline','noinline']:
    for mutation in ['roots','reloads','fields','immediates']:
        rt=(d/'copy.c').read_text()
        obj=d/(variant+'-late.o')
        if mutation=='roots':
            assert rt.count('relocate_stack(sp, pc, forward);')==1
            rt=rt.replace('relocate_stack(sp, pc, forward);','(void)sp; (void)pc;')
        if mutation=='fields':
            assert rt.count('i = 0; i < o->fields')==1
            rt=rt.replace('i = 0; i < o->fields','i = 1; i < o->fields')
        if mutation=='immediates':
            assert rt.count('if (word & 1) return word;')==1
            rt=rt.replace('if (word & 1) return word;','if (word & 1) return word + 2;')
        if mutation=='reloads':
            ir=(d/(variant+'-late.ll')).read_text()
            ir,n=re.subn(r'^(\s*)(%[\w.]+) = call coldcc ptr addrspace\(1\) @llvm.experimental.gc.relocate.p1\(.*\) ; \(([^,]+), ([^)]+)\)',r'\1\2 = getelementptr i8, ptr addrspace(1) \4, i64 0',ir,flags=re.M)
            assert n>=5,n
            path=d/(variant+'-broken-reloads.ll');path.write_text(ir)
            obj=d/(variant+'-broken-reloads.o')
            run([llvm/'opt','-passes=verify','-disable-output',path])
            run([llvm/'llc','-O2','-filetype=obj',path,'-o',obj])
            run([llvm/'llvm-objcopy','--globalize-symbol=__LLVM_StackMaps',obj])
        path=d/('broken-'+mutation+'.c');path.write_text(rt)
        exe=d/(variant+'-broken-'+mutation)
        run([llvm/'clang','-O2','-no-pie',obj,path,d/'stackmap.c',d/'bridge.S',d/'driver.c','-o',exe])
        for case in ['immediate','mixed','field']:
            p=subprocess.run([str(exe),'1000',case],env=env,capture_output=True,text=True,timeout=30)
            row=dict(variant=variant,mutation=mutation,case=case,exit=p.returncode,stdout=p.stdout,stderr=p.stderr)
            rows.append(row)
            if mutation=='immediates' or mutation in ['roots','reloads'] and case!='immediate' or mutation=='fields' and case=='field':
                assert p.returncode!=0,row
(d/'controls.json').write_text(json.dumps(rows,indent=2)+'\n')
print('mutation controls passed')
