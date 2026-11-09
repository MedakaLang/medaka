import json, os, pathlib, subprocess
d = pathlib.Path(os.environ["MEDAKA_PILOT_WORK"])
root = pathlib.Path(os.environ["MEDAKA_PILOT_ROOT"])
cases = {
    'global': 'value : Int\nvalue = 7\nmain = value\n',
    'recursive': 'go : Int -> Int\ngo n = if n < 1 then 0 else go (n - 1)\nmain = go 2\n',
    'mutual': 'f : Int -> Int\nf n = g n\ng : Int -> Int\ng n = f n\nmain = 42\n',
    'array': 'main =\n  let xs = [|1, 2|]\n  42\n',
    'list': 'main =\n  let xs = [1, 2]\n  42\n',
    'float': 'main = 1.5\n',
    'string': 'main = "hello"\n',
    'lambda': 'main =\n  let f = x => x\n  f 42\n',
    'foreign': 'main =\n  putStrLn "hello"\n  42\n',
    'dead-function': 'bad : Int -> Int\nbad n =\n  let xs = [n]\n  42\nmain = 42\n',
    'untaken-branch': 'f : Bool -> Int\nf flag = if flag then 42 else\n  let xs = [1]\n  42\nmain = f True\n',
    'mutable-field': 'data Cell = Cell { value : Int }\nget : Cell -> Int\nget c = c.value\nmain = get (Cell { value = 42 })\n',
}
rows = []
for name, src in cases.items():
    path = d / (name + '-refusal.mdk')
    path.write_text(src)
    p = subprocess.run([str(d / 'emitter'), str(root / 'stdlib/runtime.mdk'), str(path)],
                       env=dict(os.environ, MEDAKA_GC_PILOT='1'), capture_output=True, text=True, timeout=30)
    row = dict(name=name, exit=p.returncode, stdout=p.stdout, stderr=p.stderr)
    rows.append(row)
    assert p.returncode != 0 and p.stdout == '' and 'GC pilot:' in p.stderr, row
(d / 'refusals.json').write_text(json.dumps(rows, indent=2) + '\n')
print(json.dumps(rows, indent=2))
