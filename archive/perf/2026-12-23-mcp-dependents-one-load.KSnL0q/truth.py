import json, subprocess, sys, os, resource
from concurrent.futures import ThreadPoolExecutor
medaka, cwd, entries_file, out = sys.argv[1:5]
entries = json.load(open(entries_file))
def lim():
    resource.setrlimit(resource.RLIMIT_AS, (6<<30, 6<<30)); os.nice(10)
def one(e):
    try:
        r = subprocess.run([medaka,"check","--json",e], cwd=cwd, capture_output=True, text=True, timeout=300, preexec_fn=lim)
        d = json.loads(r.stdout)
    except Exception as ex:
        return e, None, repr(ex)[:200]
    errs=[]
    for f in d.get("files",[]):
        for x in f.get("diagnostics",[]):
            if x.get("severity")==1:
                st=x.get("range",{}).get("start",{})
                name=f["file"]
                if name.startswith("./"): name=name[2:]
                errs.append((name, st.get("line"), st.get("character"), x["message"]))
    return e, errs, None
res={}
with ThreadPoolExecutor(int(sys.argv[5])) as ex:
    for e, errs, bad in ex.map(one, entries):
        res[e]={"errors":errs,"failed":bad}
        print(e, "FAILED "+bad if bad else len(errs), flush=True)
json.dump(res, open(out,"w"))
