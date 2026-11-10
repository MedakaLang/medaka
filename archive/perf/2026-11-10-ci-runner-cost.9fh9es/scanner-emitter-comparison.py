import argparse,hashlib,json,os,pathlib,resource,subprocess,time
parser=argparse.ArgumentParser()
parser.add_argument('--root',type=pathlib.Path,required=True)
parser.add_argument('--baseline',type=pathlib.Path,required=True)
parser.add_argument('--output-dir',type=pathlib.Path,required=True)
options=parser.parse_args()
root=options.root.resolve()
work=options.output_dir.resolve()
work.mkdir(parents=True,exist_ok=True)
env=dict(os.environ,GC_MARKERS='1',GC_INITIAL_HEAP_SIZE='2147483648')
env.pop('MEDAKA_STRICT',None)
rows=[]
fixtures=sorted((root/'test/llvm_fixtures_modules').glob('*/entry.mdk'))
if not fixtures:raise SystemExit('No module fixtures found')
for i,entry in enumerate(fixtures):
    outputs={}; row={'fixture':str(entry.relative_to(root))}
    for name,binary in [('baseline',options.baseline.resolve()),('candidate',root/'medaka_emitter')][::1 if i%2==0 else -1]:
        args=[str(binary),str(root/'stdlib/runtime.mdk'),str(root/'stdlib/core.mdk'),str(entry),str(entry.parent),str(root/'stdlib')]
        before=resource.getrusage(resource.RUSAGE_CHILDREN); start=time.monotonic()
        p=subprocess.run(args,env=env,capture_output=True,timeout=120)
        after=resource.getrusage(resource.RUSAGE_CHILDREN)
        row[name]={'cpu_seconds':after.ru_utime+after.ru_stime-before.ru_utime-before.ru_stime,'elapsed_seconds':time.monotonic()-start,'exit':p.returncode,'stdout_sha256':hashlib.sha256(p.stdout).hexdigest(),'stderr_sha256':hashlib.sha256(p.stderr).hexdigest()}
        outputs[name]=(p.returncode,p.stdout,p.stderr)
    row['identical']=outputs['baseline']==outputs['candidate']; rows.append(row)
    print(i+1,len(fixtures),entry.parent.name,row['identical'],flush=True)
    if not row['identical']:
        for name,(_,out,err) in outputs.items():
            (work/(name+'-mismatch.out')).write_bytes(out);(work/(name+'-mismatch.err')).write_bytes(err)
        break
(work/'emitter-comparison.json').write_text(json.dumps(rows,indent=2)+'\n')
if not all(r['identical'] for r in rows):raise SystemExit(1)
