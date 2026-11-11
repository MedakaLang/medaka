import sys, os
shape = sys.argv[1]; n = int(sys.argv[2]); out = sys.argv[3]
os.makedirs(out, exist_ok=True)
open(os.path.join(out, "medaka.toml"), "w").write('[package]\nname = "g"\nversion = "0.1.0"\n')
L = []
if shape == "pipe":
    L.append("export\nf : Int -> Int\nf x =\n  x\n" + "".join("    |> (+ 1)\n" for _ in range(n)) + "main = f 1\n")
elif shape == "elseif":
    L.append("export\nf : Int -> Int\nf x =\n  " + "".join(f"if x == {i} then {i}\n  else " for i in range(n)) + "0\nmain = f 1\n")
elif shape == "nestcall":
    L.append("export\nf : Int -> Int\nf x = " + "(" * 0 + "".join("g (" for _ in range(n)) + "x" + ")" * n + "\ng : Int -> Int\ng y = y + 1\nmain = f 1\n")
elif shape == "andchain":
    L.append("export\nf : Int -> Bool\nf x = " + " && ".join(f"x /= {i}" for i in range(n)) + "\nmain = f 1\n")
elif shape == "plus":
    L.append("export\nf : Int -> Int\nf x = " + " + ".join(f"x * {i}" for i in range(n)) + "\nmain = f 1\n")
elif shape == "tuples":
    L.append("xs : List (Int, String, Bool)\nxs = [\n" + "".join(f"  ({i}, \"s{i}\", True),\n" for i in range(n)) + "]\nmain = length xs\n")
elif shape == "guards":
    L.append("export\nf : Int -> Int\nf x\n" + "".join(f"  | x == {i} = {i}\n" for i in range(n)) + "  | otherwise = 0\nmain = f 1\n")
elif shape == "lambdas":
    L.append("export\nf : Int -> Int\nf x = " + "".join(f"(y{i} => " for i in range(n)) + "x" + ")" * n + "\nmain = 1\n")
elif shape == "doblock":
    L.append("main =\n" + "".join(f"  println \"line {i}\"\n" for i in range(n)))
elif shape == "records":
    L.append("data R = R { a : Int, b : Int }\nxs : List R\nxs = [\n" + "".join(f"  R {{ a = {i}, b = {i} }},\n" for i in range(n)) + "]\nmain = length xs\n")
open(os.path.join(out, "m.mdk"), "w").write("".join(L))
