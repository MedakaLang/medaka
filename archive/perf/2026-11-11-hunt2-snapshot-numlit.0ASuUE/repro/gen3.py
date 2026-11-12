import sys, os
shape = sys.argv[1]; n = int(sys.argv[2]); out = sys.argv[3]
os.makedirs(out, exist_ok=True)
open(os.path.join(out, "medaka.toml"), "w").write('[package]\nname = "g"\nversion = "0.1.0"\n')
L = []
if shape == "backticks":
    for i in range(n):
        L.append(f"-- `f{i}` calls `g{i}` and `unknownThing{i}` per `length`\nexport\nf{i} : Int -> Int\nf{i} x = x + {i}\n\n")
    L.append("main = f0 1\n")
elif shape == "imports":
    mods = ["list", "string", "map", "set", "array", "bytes", "json", "path", "regex", "csv", "hash_map", "hex", "base64", "time", "math", "diff", "vector", "toml"]
    for m in mods:
        L.append(f"import {m} as M_{m}\n")
    L.append("".join(f"export\nf{i} : Int -> Int\nf{i} x = x + {i}\n\n" for i in range(n)))
    L.append("main = f0 1\n")
elif shape == "datas":
    for i in range(n):
        L.append(f"export data D{i} = D{i}A Int | D{i}B String\nexport\nshow{i} : D{i} -> String\nshow{i} (D{i}A x) = intToString x\nshow{i} (D{i}B s) = s\n\n")
    L.append("main = show0 (D0A 1)\n")
elif shape == "calls":
    L.append("".join(f"export\nf{i} : Int -> Int\nf{i} x = {'f'+str(i-1)+' x + 1' if i>0 else 'x'}\n\n" for i in range(n)))
    L.append("main = f%d 1\n" % (n-1))
elif shape == "tests":
    for i in range(n):
        L.append(f"export\nf{i} : Int -> Int\nf{i} x = x + {i}\n\ntest \"t{i}\" =\n  expectEqual {i+1} (f{i} 1)\n\nprop \"p{i}\" (x : Int) = f{i} x == x + {i}\n\n")
    L.append("main = f0 1\n")
elif shape == "interp":
    for i in range(n):
        L.append(f"export\nf{i} : Int -> String\nf{i} x = \"a\" ++ intToString x ++ \"b\" ++ intToString (x + {i}) ++ \"c\"\n\n")
    L.append("main = f0 1\n")
elif shape == "shadow":
    for i in range(n):
        L.append(f"export\nf{i} : Int -> Int\nf{i} x =\n  let a = x\n  let b = a + 1\n  let c = b + a\n  match c\n    0 => a\n    k => k + b\n\n")
    L.append("main = f0 1\n")
open(os.path.join(out, "m.mdk"), "w").write("".join(L))
