import sys, os
shape = sys.argv[1]; n = int(sys.argv[2]); out = sys.argv[3]
os.makedirs(out, exist_ok=True)
open(os.path.join(out, "medaka.toml"), "w").write('[package]\nname = "g"\nversion = "0.1.0"\n')
L = []
if shape == "ctors":
    L.append("data T = " + " | ".join(f"C{i} Int" for i in range(n)) + "\n")
    L.append("export\nf : T -> Int\nf t = match t\n" + "".join(f"  C{i} x => x + {i}\n" for i in range(n)))
    L.append("main = f (C0 1)\n")
elif shape == "list":
    L.append("xs : List Int\nxs = [" + ", ".join(str(i) for i in range(n)) + "]\n")
    L.append("ss : List String\nss = [" + ", ".join(f'"s{i}"' for i in range(n)) + "]\n")
    L.append("main = length xs + length ss\n")
elif shape == "comment":
    L.append("{- | A long doc.\n\n" + "".join(f"   line {i} of the doc comment with `code` and words\n" for i in range(n)) + " -}\nexport\nf : Int -> Int\nf x = x\n")
    L.extend(f"-- comment {i}\n" for i in range(n))
    L.append("main = f 1\n")
elif shape == "do":
    L.append("main =\n" + "".join(f"  let v{i} = {i} + 1\n" for i in range(n)) + f"  v{n-1}\n")
elif shape == "record":
    L.append("data R = R {\n" + ",\n".join(f"  f{i} : Int" for i in range(n)) + ",\n}\n")
    L.append("mk : R\nmk = R {\n" + ",\n".join(f"  f{i} = {i}" for i in range(n)) + ",\n}\n")
    L.append("main = mk.f0\n")
elif shape == "where":
    L.append("export\nf : Int -> Int\nf x = h0 x\n  where\n" + "".join(f"    h{i} y = y + {i}\n" for i in range(n)))
    L.append("main = f 1\n")
elif shape == "ifaces":
    L.append("interface Cls a where\n  clsM : a -> Int\n")
    L.append("".join(f"data D{i} = D{i} Int\nimpl Cls D{i} where\n  clsM (D{i} x) = x + {i}\n" for i in range(n)))
    L.append("main = clsM (D0 1)\n")
elif shape == "strs":
    L.append("export\nf : Int -> String\nf x = " + " ++ ".join(f'"part{i}"' for i in range(n)) + "\n")
    L.append("main = f 1\n")
elif shape == "nested":
    L.append("export\nf : Int -> Int\nf x =\n" + "".join("  " * (i+0) + f"if x > {i} then\n" + "  " * (i+1) + f"{i}\n" + "  " * (i) + "else\n" for i in range(n)) + "  " * n + "0\n")
    L.append("main = f 1\n")
open(os.path.join(out, "m.mdk"), "w").write("".join(L))
