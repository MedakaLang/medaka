#!/usr/bin/env python3
"""Generate the same synthetic program in Medaka, OCaml and Haskell.

    gen.py single <units> <outdir>          one file per language
    gen.py multi  <modules> <units> <outdir> <modules> import-chained modules
                                             of <units> units each, plus a
                                             shared `common` module and an entry

Each unit is ~50 source lines of compiler-shaped code: a four-constructor ADT,
a record, an interface/typeclass impl (OCaml: an explicit dictionary record),
multi-clause and `match` pattern matching, closures and higher-order calls,
string building, let chains and list code. A unit comes in one of four
structural variants and every numeric constant is derived from the unit index,
so no two units are textually or structurally identical. Unit i's `run`
calls unit i-1's, and `main` calls the last, so nothing is dead code.

All arithmetic stays non-negative and far below 2^61, so `%`, `mod` and
Haskell's `mod` agree and the three programs print the same number.
"""
import os
import sys


def consts(i):
    a = 3 + (i * 7) % 11
    b = 2 + (i * 5) % 13
    c = 1 + (i * 3) % 5
    d = 4 + (i * 11) % 17
    e = 5 + (i * 13) % 19
    f = 20 + (i * 17) % 23
    g = 101 + (i * 19) % 29
    h = 300 + (i * 23) % 31
    k = (i % 5)
    return dict(i=i, A=a, B=b, C=c, D=d, E=e, F=f, G=g, H=h, K=k, P=i - 1)


# ── Medaka ───────────────────────────────────────────────────────────────────

MDK_COMMON = '''interface Measure a where
  weight : a -> Int
  label : a -> String

total : Measure a => List a -> Int
total xs = match xs
  [] => 0
  (x :: rest) => weight x + total rest

labels : Measure a => List a -> String
labels xs = match xs
  [] => ""
  (x :: rest) => label x ++ labels rest

mapL : (a -> b) -> List a -> List b
mapL f xs = match xs
  [] => []
  (x :: rest) => f x :: mapL f rest

foldL : (b -> a -> b) -> b -> List a -> b
foldL f acc xs = match xs
  [] => acc
  (x :: rest) => foldL f (f acc x) rest

filterL : (a -> Bool) -> List a -> List a
filterL p xs = match xs
  [] => []
  (x :: rest) => if p x then x :: filterL p rest else filterL p rest
'''

MDK_UNIT = '''data Shape{i} = Circ{i} Int | Rect{i} Int Int | Tri{i} Int Int Int | Dot{i}

data Cfg{i} = Cfg{i} {{ scale{i} : Int, name{i} : String, bias{i} : Int }}

area{i} : Shape{i} -> Int
area{i} (Circ{i} r) = r * r * 3 + {A}
area{i} (Rect{i} w h) = w * h + {B}
area{i} (Tri{i} a b c) = (a + b + c) * {C}
area{i} Dot{i} = {D}

tag{i} : Shape{i} -> String
tag{i} s = match s
  Circ{i} r => if r > {E} then "big" else "c"
  Rect{i} w h => if w == h then "sq" else "r"
  Tri{i} _ _ _ => "t"
  Dot{i} => "d"

impl Measure Shape{i} where
  weight s = area{i} s
  label s = tag{i} s

mk{i} : Int -> Shape{i}
mk{i} n = match n % 4
  0 => Circ{i} (n + {A})
  1 => Rect{i} n (n + {B})
  2 => Tri{i} n (n + 1) (n + {C})
  _ => Dot{i}

grow{i} : Cfg{i} -> Shape{i} -> Shape{i}
grow{i} cfg s = match s
  Circ{i} r => Circ{i} (r * cfg.scale{i} + cfg.bias{i})
  Rect{i} w h => Rect{i} (w + cfg.bias{i}) (h * cfg.scale{i})
  Tri{i} a b c => Tri{i} (a + cfg.bias{i}) b (c + cfg.scale{i})
  Dot{i} => Dot{i}

'''

MDK_EXTRA = [
    '''pick{i} : Int -> List Shape{i} -> Option Shape{i}
pick{i} n xs = match xs
  [] => None
  (x :: rest) => if n == 0 then Some x else pick{i} (n - 1) rest

extra{i} : List Shape{i} -> Int
extra{i} xs = match pick{i} {K} xs
  Some s => area{i} s
  None => {G}

''',
    '''step{i} : (Int, Int) -> Shape{i} -> (Int, Int)
step{i} (lo, hi) s =
  let w = area{i} s
  (if w < lo then w else lo, if w > hi then w else hi)

extra{i} : List Shape{i} -> Int
extra{i} xs = match foldL step{i} (1000000, 0) xs
  (lo, hi) => hi - lo + {G}

''',
    '''adder{i} : Int -> Int -> Int
adder{i} k = x => x * k + {G}

extra{i} : List Shape{i} -> Int
extra{i} xs =
  let f = adder{i} ({A} % 5 + 1)
  let g = y => f (f y) - {B}
  foldL (acc s => acc + (g (area{i} s)) % 1009) 0 xs

''',
    '''describe{i} : Shape{i} -> String
describe{i} s
  | area{i} s > {H} = "large-" ++ tag{i} s
  | area{i} s > {G} = "mid-" ++ tag{i} s
  | otherwise = "small"

extra{i} : List Shape{i} -> Int
extra{i} xs = stringLength (foldL (acc s => acc ++ describe{i} s ++ ";") "" xs)

''',
]

MDK_RUN = '''run{i} : Int -> Int
run{i} seed =
  let cfg = Cfg{i} {{ scale{i} = seed % 3 + 1, name{i} = "u{i}", bias{i} = {A} % 7 }}
  let base = mapL mk{i} [seed, seed + 1, seed + 2, seed + 3, seed + 5]
  let grown = mapL (s => grow{i} cfg s) base
  let heavy = filterL (s => area{i} s > {F}) grown
  let t = total grown + total heavy + extra{i} grown
  let ls = labels grown ++ cfg.name{i}
  let prev = {PREV}
  (t + stringLength ls + prev) % 1000003

'''


def mdk_unit(i, first, export=False):
    c = consts(i)
    prev = '0' if first else 'run{P} ((seed + {D}) % 97)'.format(**c)
    body = MDK_UNIT.format(**c) + MDK_EXTRA[i % 4].format(**c)
    run = MDK_RUN.replace('{PREV}', prev).format(**c)
    if export:
        run = 'export\n' + run
    return body + run


# ── OCaml ────────────────────────────────────────────────────────────────────

ML_COMMON = '''type 'a measure = { weight : 'a -> int; label : 'a -> string }

let rec total d xs = match xs with
  | [] -> 0
  | x :: rest -> d.weight x + total d rest

let rec labels d xs = match xs with
  | [] -> ""
  | x :: rest -> d.label x ^ labels d rest

let rec map_l f xs = match xs with
  | [] -> []
  | x :: rest -> f x :: map_l f rest

let rec fold_l f acc xs = match xs with
  | [] -> acc
  | x :: rest -> fold_l f (f acc x) rest

let rec filter_l p xs = match xs with
  | [] -> []
  | x :: rest -> if p x then x :: filter_l p rest else filter_l p rest
'''

ML_UNIT = '''type shape{i} = Circ{i} of int | Rect{i} of int * int | Tri{i} of int * int * int | Dot{i}

type cfg{i} = {{ scale{i} : int; name{i} : string; bias{i} : int }}

let area{i} s = match s with
  | Circ{i} r -> r * r * 3 + {A}
  | Rect{i} (w, h) -> w * h + {B}
  | Tri{i} (a, b, c) -> (a + b + c) * {C}
  | Dot{i} -> {D}

let tag{i} s = match s with
  | Circ{i} r -> if r > {E} then "big" else "c"
  | Rect{i} (w, h) -> if w = h then "sq" else "r"
  | Tri{i} (_, _, _) -> "t"
  | Dot{i} -> "d"

let measure{i} = {{ {Q}weight = area{i}; label = tag{i} }}

let mk{i} n = match n mod 4 with
  | 0 -> Circ{i} (n + {A})
  | 1 -> Rect{i} (n, n + {B})
  | 2 -> Tri{i} (n, n + 1, n + {C})
  | _ -> Dot{i}

let grow{i} cfg s = match s with
  | Circ{i} r -> Circ{i} (r * cfg.scale{i} + cfg.bias{i})
  | Rect{i} (w, h) -> Rect{i} (w + cfg.bias{i}, h * cfg.scale{i})
  | Tri{i} (a, b, c) -> Tri{i} (a + cfg.bias{i}, b, c + cfg.scale{i})
  | Dot{i} -> Dot{i}

'''

ML_EXTRA = [
    '''let rec pick{i} n xs = match xs with
  | [] -> None
  | x :: rest -> if n = 0 then Some x else pick{i} (n - 1) rest

let extra{i} xs = match pick{i} {K} xs with
  | Some s -> area{i} s
  | None -> {G}

''',
    '''let step{i} (lo, hi) s =
  let w = area{i} s in
  ((if w < lo then w else lo), (if w > hi then w else hi))

let extra{i} xs = match {Q}fold_l step{i} (1000000, 0) xs with
  | (lo, hi) -> hi - lo + {G}

''',
    '''let adder{i} k = fun x -> x * k + {G}

let extra{i} xs =
  let f = adder{i} ({A} mod 5 + 1) in
  let g = fun y -> f (f y) - {B} in
  {Q}fold_l (fun acc s -> acc + (g (area{i} s)) mod 1009) 0 xs

''',
    '''let describe{i} s =
  if area{i} s > {H} then "large-" ^ tag{i} s
  else if area{i} s > {G} then "mid-" ^ tag{i} s
  else "small"

let extra{i} xs = String.length ({Q}fold_l (fun acc s -> acc ^ describe{i} s ^ ";") "" xs)

''',
]

ML_RUN = '''let run{i} seed =
  let cfg = {{ scale{i} = seed mod 3 + 1; name{i} = "u{i}"; bias{i} = {A} mod 7 }} in
  let base = {Q}map_l mk{i} [seed; seed + 1; seed + 2; seed + 3; seed + 5] in
  let grown = {Q}map_l (fun s -> grow{i} cfg s) base in
  let heavy = {Q}filter_l (fun s -> area{i} s > {F}) grown in
  let t = {Q}total measure{i} grown + {Q}total measure{i} heavy + extra{i} grown in
  let ls = {Q}labels measure{i} grown ^ cfg.name{i} in
  let prev = {PREV} in
  (t + String.length ls + prev) mod 1000003

'''


def ml_unit(i, first, q='', prevq=''):
    c = consts(i)
    c['Q'] = q
    prev = '0' if first else prevq + 'run{P} ((seed + {D}) mod 97)'.format(**c)
    body = ML_UNIT.format(**c) + ML_EXTRA[i % 4].format(**c)
    return body + ML_RUN.replace('{PREV}', prev).format(**c)


# ── Haskell ──────────────────────────────────────────────────────────────────

HS_COMMON = '''class Measure a where
  weight :: a -> Int
  label :: a -> String

total :: Measure a => [a] -> Int
total xs = case xs of
  [] -> 0
  (x : rest) -> weight x + total rest

labels :: Measure a => [a] -> String
labels xs = case xs of
  [] -> ""
  (x : rest) -> label x ++ labels rest

mapL :: (a -> b) -> [a] -> [b]
mapL f xs = case xs of
  [] -> []
  (x : rest) -> f x : mapL f rest

foldL :: (b -> a -> b) -> b -> [a] -> b
foldL f acc xs = case xs of
  [] -> acc
  (x : rest) -> foldL f (f acc x) rest

filterL :: (a -> Bool) -> [a] -> [a]
filterL p xs = case xs of
  [] -> []
  (x : rest) -> if p x then x : filterL p rest else filterL p rest
'''

HS_UNIT = '''data Shape{i} = Circ{i} Int | Rect{i} Int Int | Tri{i} Int Int Int | Dot{i}

data Cfg{i} = Cfg{i} {{ scale{i} :: Int, name{i} :: String, bias{i} :: Int }}

area{i} :: Shape{i} -> Int
area{i} (Circ{i} r) = r * r * 3 + {A}
area{i} (Rect{i} w h) = w * h + {B}
area{i} (Tri{i} a b c) = (a + b + c) * {C}
area{i} Dot{i} = {D}

tag{i} :: Shape{i} -> String
tag{i} s = case s of
  Circ{i} r -> if r > {E} then "big" else "c"
  Rect{i} w h -> if w == h then "sq" else "r"
  Tri{i} _ _ _ -> "t"
  Dot{i} -> "d"

instance Measure Shape{i} where
  weight s = area{i} s
  label s = tag{i} s

mk{i} :: Int -> Shape{i}
mk{i} n = case n `mod` 4 of
  0 -> Circ{i} (n + {A})
  1 -> Rect{i} n (n + {B})
  2 -> Tri{i} n (n + 1) (n + {C})
  _ -> Dot{i}

grow{i} :: Cfg{i} -> Shape{i} -> Shape{i}
grow{i} cfg s = case s of
  Circ{i} r -> Circ{i} (r * scale{i} cfg + bias{i} cfg)
  Rect{i} w h -> Rect{i} (w + bias{i} cfg) (h * scale{i} cfg)
  Tri{i} a b c -> Tri{i} (a + bias{i} cfg) b (c + scale{i} cfg)
  Dot{i} -> Dot{i}

'''

HS_EXTRA = [
    '''pick{i} :: Int -> [Shape{i}] -> Maybe Shape{i}
pick{i} n xs = case xs of
  [] -> Nothing
  (x : rest) -> if n == 0 then Just x else pick{i} (n - 1) rest

extra{i} :: [Shape{i}] -> Int
extra{i} xs = case pick{i} {K} xs of
  Just s -> area{i} s
  Nothing -> {G}

''',
    '''step{i} :: (Int, Int) -> Shape{i} -> (Int, Int)
step{i} (lo, hi) s =
  let w = area{i} s
  in (if w < lo then w else lo, if w > hi then w else hi)

extra{i} :: [Shape{i}] -> Int
extra{i} xs = case foldL step{i} (1000000, 0) xs of
  (lo, hi) -> hi - lo + {G}

''',
    '''adder{i} :: Int -> Int -> Int
adder{i} k = \\x -> x * k + {G}

extra{i} :: [Shape{i}] -> Int
extra{i} xs =
  let f = adder{i} ({A} `mod` 5 + 1)
      g = \\y -> f (f y) - {B}
  in foldL (\\acc s -> acc + (g (area{i} s)) `mod` 1009) 0 xs

''',
    '''describe{i} :: Shape{i} -> String
describe{i} s
  | area{i} s > {H} = "large-" ++ tag{i} s
  | area{i} s > {G} = "mid-" ++ tag{i} s
  | otherwise = "small"

extra{i} :: [Shape{i}] -> Int
extra{i} xs = length (foldL (\\acc s -> acc ++ describe{i} s ++ ";") "" xs)

''',
]

HS_RUN = '''run{i} :: Int -> Int
run{i} seed =
  let cfg = Cfg{i} {{ scale{i} = seed `mod` 3 + 1, name{i} = "u{i}", bias{i} = {A} `mod` 7 }}
      base = mapL mk{i} [seed, seed + 1, seed + 2, seed + 3, seed + 5]
      grown = mapL (\\s -> grow{i} cfg s) base
      heavy = filterL (\\s -> area{i} s > {F}) grown
      t = total grown + total heavy + extra{i} grown
      ls = labels grown ++ name{i} cfg
      prev = {PREV}
  in (t + length ls + prev) `mod` 1000003

'''


def hs_unit(i, first):
    c = consts(i)
    prev = '0' if first else 'run{P} ((seed + {D}) `mod` 97)'.format(**c)
    body = HS_UNIT.format(**c) + HS_EXTRA[i % 4].format(**c)
    return body + HS_RUN.replace('{PREV}', prev).format(**c)


# ── Rust (optional whole-pipeline reference; Vec-based, not a list twin) ─────

RS_COMMON = '''#![allow(dead_code, unused_variables)]

trait Measure {
    fn weight(&self) -> i64;
    fn label(&self) -> String;
}

fn total<T: Measure>(xs: &[T]) -> i64 {
    xs.iter().map(|x| x.weight()).sum()
}

fn labels<T: Measure>(xs: &[T]) -> String {
    xs.iter().map(|x| x.label()).collect()
}
'''

RS_UNIT = '''#[derive(Clone)]
enum Shape{i} {{
    Circ(i64),
    Rect(i64, i64),
    Tri(i64, i64, i64),
    Dot,
}}

struct Cfg{i} {{
    scale: i64,
    name: String,
    bias: i64,
}}

fn area{i}(s: &Shape{i}) -> i64 {{
    match s {{
        Shape{i}::Circ(r) => r * r * 3 + {A},
        Shape{i}::Rect(w, h) => w * h + {B},
        Shape{i}::Tri(a, b, c) => (a + b + c) * {C},
        Shape{i}::Dot => {D},
    }}
}}

fn tag{i}(s: &Shape{i}) -> String {{
    match s {{
        Shape{i}::Circ(r) => if *r > {E} {{ "big" }} else {{ "c" }},
        Shape{i}::Rect(w, h) => if w == h {{ "sq" }} else {{ "r" }},
        Shape{i}::Tri(_, _, _) => "t",
        Shape{i}::Dot => "d",
    }}
    .to_string()
}}

impl Measure for Shape{i} {{
    fn weight(&self) -> i64 {{
        area{i}(self)
    }}
    fn label(&self) -> String {{
        tag{i}(self)
    }}
}}

fn mk{i}(n: i64) -> Shape{i} {{
    match n % 4 {{
        0 => Shape{i}::Circ(n + {A}),
        1 => Shape{i}::Rect(n, n + {B}),
        2 => Shape{i}::Tri(n, n + 1, n + {C}),
        _ => Shape{i}::Dot,
    }}
}}

fn grow{i}(cfg: &Cfg{i}, s: &Shape{i}) -> Shape{i} {{
    match s {{
        Shape{i}::Circ(r) => Shape{i}::Circ(r * cfg.scale + cfg.bias),
        Shape{i}::Rect(w, h) => Shape{i}::Rect(w + cfg.bias, h * cfg.scale),
        Shape{i}::Tri(a, b, c) => Shape{i}::Tri(a + cfg.bias, *b, c + cfg.scale),
        Shape{i}::Dot => Shape{i}::Dot,
    }}
}}

'''

RS_EXTRA = [
    '''fn pick{i}(n: i64, xs: &[Shape{i}]) -> Option<&Shape{i}> {{
    if xs.is_empty() {{
        None
    }} else if n == 0 {{
        Some(&xs[0])
    }} else {{
        pick{i}(n - 1, &xs[1..])
    }}
}}

fn extra{i}(xs: &[Shape{i}]) -> i64 {{
    match pick{i}({K}, xs) {{
        Some(s) => area{i}(s),
        None => {G},
    }}
}}

''',
    '''fn step{i}(acc: (i64, i64), s: &Shape{i}) -> (i64, i64) {{
    let (lo, hi) = acc;
    let w = area{i}(s);
    (if w < lo {{ w }} else {{ lo }}, if w > hi {{ w }} else {{ hi }})
}}

fn extra{i}(xs: &[Shape{i}]) -> i64 {{
    let (lo, hi) = xs.iter().fold((1000000, 0), step{i});
    hi - lo + {G}
}}

''',
    '''fn adder{i}(k: i64) -> impl Fn(i64) -> i64 {{
    move |x| x * k + {G}
}}

fn extra{i}(xs: &[Shape{i}]) -> i64 {{
    let f = adder{i}({A} % 5 + 1);
    let g = |y: i64| f(f(y)) - {B};
    xs.iter().fold(0, |acc, s| acc + g(area{i}(s)) % 1009)
}}

''',
    '''fn describe{i}(s: &Shape{i}) -> String {{
    if area{i}(s) > {H} {{
        format!("large-{{}}", tag{i}(s))
    }} else if area{i}(s) > {G} {{
        format!("mid-{{}}", tag{i}(s))
    }} else {{
        "small".to_string()
    }}
}}

fn extra{i}(xs: &[Shape{i}]) -> i64 {{
    xs.iter().fold(String::new(), |acc, s| acc + &describe{i}(s) + ";").len() as i64
}}

''',
]

RS_RUN = '''fn run{i}(seed: i64) -> i64 {{
    let cfg = Cfg{i} {{ scale: seed % 3 + 1, name: "u{i}".to_string(), bias: {A} % 7 }};
    let base: Vec<Shape{i}> =
        [seed, seed + 1, seed + 2, seed + 3, seed + 5].iter().map(|n| mk{i}(*n)).collect();
    let grown: Vec<Shape{i}> = base.iter().map(|s| grow{i}(&cfg, s)).collect();
    let heavy: Vec<Shape{i}> = grown.iter().filter(|s| area{i}(s) > {F}).cloned().collect();
    let t = total(&grown) + total(&heavy) + extra{i}(&grown);
    let ls = labels(&grown) + &cfg.name;
    let prev = {PREV};
    (t + ls.len() as i64 + prev) % 1000003
}}

'''


def rs_unit(i, first):
    c = consts(i)
    prev = '0' if first else 'run{P}((seed + {D}) % 97)'.format(**c)
    body = RS_UNIT.format(**c) + RS_EXTRA[i % 4].format(**c)
    return body + RS_RUN.replace('{PREV}', prev).format(**c)


# ── drivers ──────────────────────────────────────────────────────────────────

def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w') as fh:
        fh.write(text)
    return text.count('\n')


def single(units, out):
    last = units - 1
    mdk = MDK_COMMON + '\n' + ''.join(mdk_unit(i, i == 0) for i in range(units))
    mdk += 'main : <IO> Unit\nmain = println (run%d 7)\n' % last
    ml = ML_COMMON + '\n' + ''.join(ml_unit(i, i == 0) for i in range(units))
    ml += 'let () = print_endline (string_of_int (run%d 7))\n' % last
    hs = 'module Main (main) where\n\n' + HS_COMMON + '\n'
    hs += ''.join(hs_unit(i, i == 0) for i in range(units))
    hs += 'main :: IO ()\nmain = print (run%d 7)\n' % last
    rs = RS_COMMON + '\n' + ''.join(rs_unit(i, i == 0) for i in range(units))
    rs += 'fn main() {\n    println!("{}", run%d(7));\n}\n' % last
    return {
        'rust': write(os.path.join(out, 'rust', 'prog.rs'), rs),
        'medaka': write(os.path.join(out, 'medaka', 'prog.mdk'), mdk),
        'ocaml': write(os.path.join(out, 'ocaml', 'prog.ml'), ml),
        'haskell': write(os.path.join(out, 'haskell', 'Main.hs'), hs),
    }


def multi(modules, units, out):
    """Module j holds units [j*units, (j+1)*units) and imports `common` and
    module j-1 (for the previous module's last `run`)."""
    lines = {'medaka': 0, 'ocaml': 0, 'haskell': 0}
    # common
    mdk_common = MDK_COMMON
    for name in ('interface Measure', 'total :', 'labels :', 'mapL :', 'foldL :',
                 'filterL :'):
        mdk_common = mdk_common.replace('\n' + name, '\nexport\n' + name) \
            if not name.startswith('interface') else \
            mdk_common.replace(name, 'export ' + name)
    lines['medaka'] += write(os.path.join(out, 'medaka', 'common.mdk'), mdk_common)
    lines['ocaml'] += write(os.path.join(out, 'ocaml', 'common.ml'), ML_COMMON)
    lines['haskell'] += write(
        os.path.join(out, 'haskell', 'Common.hs'),
        'module Common where\n\n' + HS_COMMON)
    for j in range(modules):
        lo, hi = j * units, (j + 1) * units
        # Medaka
        head = 'import common.{Measure, total, labels, mapL, foldL, filterL}\n'
        if j > 0:
            head += 'import m%d.{run%d}\n' % (j - 1, lo - 1)
        body = ''.join(
            mdk_unit(i, i == 0, export=(i == hi - 1)) for i in range(lo, hi))
        lines['medaka'] += write(
            os.path.join(out, 'medaka', 'm%d.mdk' % j), head + '\n' + body)
        # OCaml
        body = ''.join(
            ml_unit(i, i == 0, q='Common.',
                    prevq=('M%d.' % (j - 1)) if i == lo and j > 0 else '')
            for i in range(lo, hi))
        lines['ocaml'] += write(os.path.join(out, 'ocaml', 'm%d.ml' % j), body)
        # Haskell
        head = 'module M%d (run%d) where\n\nimport Common\n' % (j, hi - 1)
        if j > 0:
            head += 'import M%d (run%d)\n' % (j - 1, lo - 1)
        body = ''.join(hs_unit(i, i == 0) for i in range(lo, hi))
        lines['haskell'] += write(
            os.path.join(out, 'haskell', 'M%d.hs' % j), head + '\n' + body)
    last = modules * units - 1
    lines['medaka'] += write(
        os.path.join(out, 'medaka', 'entry.mdk'),
        'import m%d.{run%d}\n\nmain : <IO> Unit\nmain = println (run%d 7)\n'
        % (modules - 1, last, last))
    lines['ocaml'] += write(
        os.path.join(out, 'ocaml', 'main.ml'),
        'let () = print_endline (string_of_int (M%d.run%d 7))\n'
        % (modules - 1, last))
    lines['haskell'] += write(
        os.path.join(out, 'haskell', 'Main.hs'),
        'module Main (main) where\n\nimport M%d (run%d)\n\nmain :: IO ()\n'
        'main = print (run%d 7)\n' % (modules - 1, last, last))
    return lines


def main(argv):
    if len(argv) >= 4 and argv[1] == 'single':
        print(single(int(argv[2]), argv[3]))
    elif len(argv) >= 5 and argv[1] == 'multi':
        print(multi(int(argv[2]), int(argv[3]), argv[4]))
    else:
        sys.stderr.write(__doc__)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
