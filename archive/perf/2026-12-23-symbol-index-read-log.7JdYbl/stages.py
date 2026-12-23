"""Write the stages of the real-tree comparison: <out>/<n>.txt lists `relpath<TAB>file with the new text`.
usage: gen.py <tree> <out>.  Each stage adds to the ones before; the last puts every first text back."""
import os, re, sys
tree, out = sys.argv[1], sys.argv[2]
orig = {}
def text(rel):
    if rel not in orig: orig[rel] = open(os.path.join(tree, rel)).read()
    return orig[rel]
cur = {}
def now(rel): return cur.get(rel, text(rel))
stages = []
def stage(label, edits):
    for rel, new in edits.items(): cur[rel] = new
    stages.append((label, dict(edits)))
def sub(rel, pat, repl, count=0):
    new, n = re.subn(pat, repl, now(rel), count=count)
    assert n > 0, (rel, pat)
    return new
U, A, P, T, M, I = ("compiler/support/util.mdk", "compiler/frontend/ast.mdk", "compiler/support/path.mdk",
                    "compiler/tools/mcp_test.mdk", "compiler/tools/mcp_changed.mdk", "compiler/types/tc_infer.mdk")
stage("a private function in a module with a test sibling, and an export nobody asks for in a hub", {
    I: now(I) + "\n-- probe\nprobeLocal : Int -> Int\nprobeLocal n = n + 1\n",
    U: now(U) + '\nexport\nprobeAdded : String -> Bool\nprobeAdded s = s == "a"\n'})
stage("an export of a hub renamed under its importers", {U: sub(U, r"\bzipL\b", "zipLQ")})
stage("a constructor of a hub renamed under its uses", {A: sub(A, r"\bEVar\b", "EVarQ")})
stage("a test file that stops parsing", {T: now(T) + "\n)(\n"})
stage("a hub that loses all but one export", {P: "export\nbaseName : String -> String\nbaseName s = s\n"})
stage("two hubs that import each other", {P: "import support.util.{startsWith}\n\n" + now(P)})
stage("a body and a comment", {M: now(M) + "\n-- probe\nprobeBody : Int\nprobeBody = 1\n", A: now(A) + "\n-- probe\n"})
stage("every first text again", {rel: orig[rel] for rel in list(cur)})
os.makedirs(out, exist_ok=True)
for n, (label, edits) in enumerate(stages, 1):
    lines = [label]
    for k, (rel, new) in enumerate(edits.items()):
        f = os.path.join(out, f"{n}_{k}.mdk"); open(f, "w").write(new)
        lines.append(f"{rel}\t{f}")
    open(os.path.join(out, f"{n}.txt"), "w").write("\n".join(lines) + "\n")
print(len(stages), "stages")
