import sys, os
kind = sys.argv[1]; n = int(sys.argv[2]); out = sys.argv[3]
os.makedirs(out, exist_ok=True)
open(os.path.join(out, "medaka.toml"), "w").write('[package]\nname = "g"\nversion = "0.1.0"\n')
L = ["data T = A | B | C\n"]
for i in range(n):
    if kind == "type":
        L.append(f"export\nf{i} : Int -> Int\nf{i} x = x ++ \"s\"\n\n")
    elif kind == "unbound":
        L.append(f"export\nf{i} : Int -> Int\nf{i} x = undefinedName{i} x\n\n")
    elif kind == "exhaust":
        L.append(f"export\nf{i} : T -> Int\nf{i} t = match t\n  A => {i}\n\n")
    elif kind == "parse":
        L.append(f"f{i} x = (x +\n\n")
    elif kind == "unused":
        L.append(f"export\nf{i} : Int -> Int\nf{i} x =\n  let unused = {i}\n  x\n\n")
L.append("main = 1\n")
open(os.path.join(out, "m.mdk"), "w").write("".join(L))
