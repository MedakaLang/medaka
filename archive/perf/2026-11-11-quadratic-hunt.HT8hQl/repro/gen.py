import sys, os
n = int(sys.argv[1]); out = sys.argv[2]
os.makedirs(out, exist_ok=True)
open(os.path.join(out, "medaka.toml"), "w").write('[package]\nname = "g"\nversion = "0.1.0"\n')
lines = []
lines.append("data Shape = Circle Int | Rect Int Int | Tri Int Int Int\n")
for i in range(n):
    lines.append(f"""-- | Function number {i}.
--
--   > f{i} 3
--   {i + 3}
export
f{i} : Int -> Int
f{i} x =
  -- a comment inside
  let y = x + {i}
  if y > 1000000 then y - 1 else y

g{i} : Shape -> Int
g{i} (Circle r) = r + {i}
g{i} (Rect a b) = a * b
g{i} (Tri a b c) = a + b + c

""")
lines.append("main = f0 1 + g1 (Circle 2)\n")
open(os.path.join(out, "m.mdk"), "w").write("".join(lines))
