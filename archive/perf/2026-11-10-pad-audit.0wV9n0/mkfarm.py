"""Make a MEDAKA_ROOT symlink farm whose runtime carries arms.py's nopad patch,
without building the arm's compiler/emitter/workloads (only gc_stress is run)."""
import pathlib
import shutil
import sys

wt = pathlib.Path(sys.argv[1])
root = pathlib.Path(sys.argv[2])
src = (wt / "scripts/perf_alloc/arms.py").read_text()
ns = {"__name__": "arms_noexec", "__file__": str(wt / "scripts/perf_alloc/arms.py")}
# Execute only the definitions (drop the trailing unguarded main() call).
exec(compile(src.rsplit("\nmain()", 1)[0], "arms.py", "exec"), ns)
if root.exists():
    shutil.rmtree(root)
root.mkdir(parents=True)
for e in wt.iterdir():
    if e.name not in ("runtime", ".git"):
        (root / e.name).symlink_to(e)
shutil.copytree(wt / "runtime", root / "runtime")
rt = root / "runtime" / "medaka_rt.c"
rt.write_text(ns["patch_nopad"]((wt / "runtime" / "medaka_rt.c").read_text()))
print("farm", root)
