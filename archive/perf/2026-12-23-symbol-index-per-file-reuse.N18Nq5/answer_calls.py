import re, os, sys, json, random
tree = sys.argv[1]; random.seed(7)
files = sorted(os.path.join(d, f)[len(tree)+1:] for d, _, fs in os.walk(os.path.join(tree, "compiler")) for f in fs if f.endswith(".mdk"))
calls = []
for f in files[::3]:
    src = open(os.path.join(tree, f)).read()
    names = re.findall(r"^([a-z][A-Za-z0-9_]*) :", src, re.M)
    types = re.findall(r"^(?:public export |export )?data ([A-Z][A-Za-z0-9_]*)", src, re.M)
    ctors = re.findall(r"^  \| ([A-Z][A-Za-z0-9_]*)", src, re.M)
    fields = re.findall(r"^  ([a-z][A-Za-z0-9_]*) : ", src, re.M)
    for group, k in ((names, 2), (types, 1), (ctors, 1), (fields, 1)):
        for name in random.sample(group, min(k, len(group))):
            calls.append(["medaka_find", {"name": name, "file": f}])
for q in ("check", "Loc", "push", "walk", "unify", "Snapshot", "emit"):
    calls.append(["medaka_find", {"query": q}])
for f in files[::40]:
    calls.append(["medaka_find", {"file": f}])
json.dump(calls, open(sys.argv[2], "w"))
print(len(calls), "calls over", len(files), "files")
