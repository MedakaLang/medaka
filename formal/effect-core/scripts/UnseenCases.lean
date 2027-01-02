/-
  Writes the appends the checker does not see whole, as Medaka source and as the
  model's verdict on each: whether `ATm.cat` of the parts is within the pattern of
  the signature (`ATm.le`).  The parts are texts over the characters `a`, `.` and
  `/`, a name nothing is known of, and a value typed at a path pattern or an exact path.

    lead   : "<text>" ++ n                   under each of seven patterns
    tail   : "<lead>" ++ n ++ "<text>"       under two
    below  : dir ++ ("<text>" ++ n)          with dir typed at each of six patterns
    whole  : dir ++ "<text>"                 the same
    front  : "<text>" ++ dir                 under each of six
    past   : ("a/" ++ n ++ "<text>") ++ dir  under `a/*`, and with a name in place of
             the directory
    inner  : "<text>" ++ ("<start>" ++ n)    for three starts
    twice  : dir ++ dir'                     for each pair of patterns

  Then under each of eighteen patterns with a directory, a stem or an exact path:

    seen, lead at : "<text>", and with a name after it
    value         : a value typed at each of eighteen, alone, and with a text, a text and
                    a name, or a text before it (`valued`)
    (value, text) : the same grouped to the left, with a name or a text last (`grouped`)
    branch        : an `if` between a text, with a name after it or not, and a text; then
                    a text after the `if` (`joined`)

  And with a binder `(p : String @FileRead*)` (`ranged`): what
  may follow its value under a row that names it, and what an argument at it stands
  for.

  The compiler reads a run of appends as one and the model reads each append by
  itself.  A case is grouped in the source as the model is asked it, but for those of
  `grouped`, which the model is asked grouped to the right.

  `unseen.mdk` has a function to a case, and `unseen.tsv` a line to a case: the line
  of the function's signature, `1` where the model accepts it and `0` where it does
  not, the shape, the pattern and the text.  `test/formal_agreement.sh` asks the
  compiler the same.

  Run after a build:  lake env lean --run scripts/UnseenCases.lean <directory> 5
-/
import EffectCore.Solve
open EffectCore

def exactly : Nat → List String
  | 0 => [""]
  | k + 1 => (exactly k).flatMap fun t => ["a", ".", "/"].map (· ++ t)

def texts (n : Nat) : List String := (List.range (n + 1)).flatMap exactly

def lit (t : String) : ATm := .lit [.exact t.toList]
def dir (d : String) : ATm := .lit [.dir d.toList]

structure Case where
  shape : String
  /-- The directory of the signature's pattern, where it is `d/*`. -/
  under : String := ""
  /-- The signature's pattern. -/
  sig : Pat := .dir under.toList
  /-- Whether the row names the binder `p`, which ranges over patterns, in place of `sig`. -/
  binder : Bool := false
  /-- The function that reads the path. -/
  via : String := "readFile"
  text : String
  /-- The types of the parameters, and their names. -/
  takes : String
  args : String
  body : String
  term : ATm

def leads (n : Nat) : List Case :=
  ["a", ".", "..", "a/a", "", "a/..", "../a"].flatMap fun d => (texts n).map fun t =>
    { shape := "lead", under := d, text := t, takes := "String", args := "n",
      body := s!"\"{t}\" ++ n", term := ATm.cat [] (lit t) ATm.top }

def tails (n : Nat) : List Case :=
  [("a/", "a"), ("./a", ".")].flatMap fun (lead, d) => (texts n).map fun t =>
    { shape := s!"tail of {lead}", under := d, text := t, takes := "String", args := "n",
      body := s!"\"{lead}\" ++ n ++ \"{t}\"",
      term := ATm.cat [] (ATm.cat [] (lit lead) ATm.top) (lit t) }

def belows (n : Nat) : List Case :=
  [("a", "a"), ("a", "."), (".", "."), ("a/a", "a"), ("", ""), ("..", ".."), ("a/..", "a/..")].flatMap
    fun (v, d) => (texts n).flatMap fun t =>
      [{ shape := s!"below {v}/*", under := d, text := t,
         takes := s!"String @FileRead \"{v}/*\" -> String",
         args := "dir n", body := s!"dir ++ (\"{t}\" ++ n)",
         term := ATm.cat [] (dir v) (ATm.cat [] (lit t) ATm.top) },
       { shape := s!"whole {v}/*", under := d, text := t, takes := s!"String @FileRead \"{v}/*\"",
         args := "dir", body := s!"dir ++ \"{t}\"", term := ATm.cat [] (dir v) (lit t) }]

/-- The type of a parameter at the pattern `d/*`. -/
def at_ (d : String) : String := s!"String @FileRead \"{d}/*\""

def fronts (n : Nat) : List Case :=
  ["a", ".", "", "..", "a/a", "../a"].flatMap fun d => (texts n).map fun t =>
    { shape := "front", under := d, text := t, takes := at_ "a", args := "dir",
      body := s!"\"{t}\" ++ dir", term := ATm.cat [] (lit t) (dir "a") }

def pasts (n : Nat) : List Case :=
  (texts n).flatMap fun t =>
    let led := ATm.cat [] (ATm.cat [] (lit "a/") ATm.top) (lit t)
    [{ shape := "past a directory", under := "a", text := t, takes := s!"{at_ "a"} -> String",
       args := "dir n", body := s!"(\"a/\" ++ n ++ \"{t}\") ++ dir", term := ATm.cat [] led (dir "a") },
     { shape := "past a name", under := "a", text := t, takes := "String", args := "n",
       body := s!"(\"a/\" ++ n) ++ (\"{t}\" ++ n)",
       term := ATm.cat [] (ATm.cat [] (lit "a/") ATm.top) (ATm.cat [] (lit t) ATm.top) }]

def inners (n : Nat) : List Case :=
  ["a", ".", "/"].flatMap fun st => (texts n).map fun t =>
    { shape := s!"inner {st}", under := "a", text := t, takes := "String", args := "n",
      body := s!"\"{t}\" ++ (\"{st}\" ++ n)",
      term := ATm.cat [] (lit t) (ATm.cat [] (lit st) ATm.top) }

def twices : List Case :=
  ["a", ".", "a/a", "", "..", "a/.."].flatMap fun v => ["a", "."].flatMap fun w =>
    ["a", ".", "", ".."].map fun d =>
      { shape := "twice", under := d, text := s!"{v}/* then {w}/*", takes := s!"{at_ v} -> {at_ w}",
        args := "dir other", body := "dir ++ other", term := ATm.cat [] (dir v) (dir w) }

/-- A path pattern as a signature writes it. -/
def spelled : Pat → String
  | .dir d => String.ofList d ++ "/*"
  | .stem d st => String.ofList d ++ "/" ++ String.ofList st ++ "*"
  | .exact s | .pre s | .file s => String.ofList s

def stem (d st : String) : Pat := .stem d.toList st.toList
def file (s : String) : Pat := .file s.toList
def under (d : String) : Pat := .dir d.toList

def values : List Pat :=
  [stem "a" "a", stem "." "a", stem ".." "a", stem "a" ".", stem "a/.." "a", stem "" "a",
   file "a", file "a/a", file "a/", file "./a", file "a//a/.", file "..", file "a/..", file ".", file "/",
   file "/a", file "../a", file "..a"]

def bounds : List Pat :=
  [stem "a" "a", stem "." "a", stem "." ".", stem ".." "a", stem "" "a", stem "a/.." "a", under "a", under ".",
   under "..", under "a/..", under "",
   file "a", file "a/a", file "./a/", file "..", file "a/..", file "/a", file "."]

def typed (shape : String) (b : Pat) (text takes args body : String) (term : ATm) : Case :=
  { shape, sig := b, text, takes, args, body, term }

/-- Texts seen whole, and texts a name follows, under stems and exact paths. -/
def bounded (n : Nat) : List Case :=
  bounds.flatMap fun b => (texts n).flatMap fun t =>
    [typed "seen" b t "Unit" "_" s!"\"{t}\"" (lit t),
     typed "lead at" b t "String" "n" s!"\"{t}\" ++ n" (ATm.cat [] (lit t) ATm.top)]

/-- A value at a stem or an exact path: as it is, before a text, before a text and a
    name, and after a text. -/
def valued (n : Nat) : List Case :=
  values.flatMap fun v => bounds.flatMap fun b =>
    let ty := s!"String @FileRead \"{spelled v}\""
    let q : ATm := .lit [v]
    typed "value" b (spelled v) ty "v" "v" q ::
    (texts n).flatMap fun t =>
      [typed "value then" b s!"{spelled v} ++ {t}" ty "v" s!"v ++ \"{t}\"" (ATm.cat [] q (lit t)),
       typed "value then name" b s!"{spelled v} ++ {t} ++" s!"{ty} -> String" "v n" s!"v ++ (\"{t}\" ++ n)"
         (ATm.cat [] q (ATm.cat [] (lit t) ATm.top)),
       typed "text then value" b s!"{t} ++ {spelled v}" ty "v" s!"\"{t}\" ++ v" (ATm.cat [] (lit t) q)]

/-- Appends grouped to the left: a value at a pattern, then a text, then a name or a
    text.  The compiler reads a run of appends as one, and the model is asked about the
    run grouped to the right, as `Solve.regroup` gives it a program's. -/
def grouped (n : Nat) : List Case :=
  (texts n).flatMap fun t =>
    (bounds.flatMap fun b =>
      [stem "a" "a", under "a", under ".", under "", under "a/..", file "a", file "a/", file "/"].flatMap fun v =>
        let ty := s!"String @FileRead \"{spelled v}\""
        let run (q : ATm) : ATm := ATm.cat [] (.lit [v]) (ATm.cat [] (lit t) q)
        [typed "(value, text), name" b s!"({spelled v} ++ {t}) ++" s!"{ty} -> String" "v n" s!"(v ++ \"{t}\") ++ n" (run ATm.top)] ++
        (if t.length < n then ["a", "/a", ".", "./a", "..", "/"] else []).flatMap fun u =>
          typed "(value, text), text" b s!"({spelled v} ++ {t}) ++ {u}" ty "v" s!"(v ++ \"{t}\") ++ \"{u}\"" (run (lit u)) ::
          -- The compiler keeps a `..` it sees after an unseen name, which the model forgets.
          if u == ".." then [] else
          [typed "((value, text), name), text" b s!"(({spelled v} ++ {t}) ++) ++ {u}" s!"{ty} -> String" "v n"
             s!"((v ++ \"{t}\") ++ n) ++ \"{u}\"" (run (ATm.cat [] ATm.top (lit u)))]) ++
    (if Path.hasDots (Path.comps t.toList) then [] else bounds).map fun b =>
      typed "(text, name), text" b s!"(a/ ++) ++ {t}" "String" "n" s!"(\"a/\" ++ n) ++ \"{t}\"" (ATm.cat [] (lit "a/") (ATm.cat [] ATm.top (lit t)))

/-- A branch whose arms are a text, a name after it or not, and a text; then a text. -/
def joined (n : Nat) : List Case :=
  (firsts.flatMap fun a => firsts.flatMap fun b => (texts n).flatMap fun u => bounds.flatMap fun bd =>
    -- Under a pattern whose directory is a `..`, the compiler takes a branch between a name in
    -- it and the directory itself to be the whole domain (#6373).
    let itself := b == ".." || b == "a/.." || b == "a/." && u.startsWith "."
    (if itself && [under "..", under "a/..", stem ".." "a", stem "a/.." "a"].contains bd then [] else
      [(s!"\"{a}\" ++ n", ATm.cat [] (lit a) ATm.top)]) ++ [(s!"\"{a}\"", lit a)] |>.map fun (arm, q) =>
      let run := s!"(if n == \"\" then {arm} else \"{b}\")"
      let j : ATm := .join q (lit b)
      if u == "" then typed "branch" bd s!"{arm} or {b}" "String" "n" run j
      else typed "branch, text" bd s!"({arm} or {b}) ++ {u}" "String" "n" s!"{run} ++ \"{u}\"" (ATm.cat [] j (lit u)))
where
  firsts : List String := ["a", "a/", "a/a", "a/..", "a/../a", "a/../../a", "a/.", "./a", "..", "../a", "/a", "aa"]

/-- A binder that ranges over the patterns of the label: what may follow a value of
    it, under a row that names it; and, at a call of `reads`, what an argument closes
    to. -/
def ranged (n : Nat) : List Case :=
  let v : ATm := .var 0
  let at_ (shape text takes args body : String) (term : ATm) : Case :=
    { shape, text, takes := s!"(p : String @FileRead*){takes}", args := s!"p{args}", body, term, binder := true }
  ((texts n).flatMap fun t =>
    [at_ "binder, text" s!"p ++ {t}" "" "" s!"p ++ \"{t}\"" (ATm.cat B v (lit t)),
     at_ "binder, text, name" s!"p ++ {t} ++" " -> String" " n" s!"p ++ (\"{t}\" ++ n)" (ATm.cat B v (ATm.cat B (lit t) ATm.top)),
     at_ "text, binder" s!"{t} ++ p" "" "" s!"\"{t}\" ++ p" (ATm.cat B (lit t) v)]) ++
  bounds.flatMap fun b =>
    (texts n).flatMap (fun t =>
      [typed "closed text" b t "Unit" "_" s!"\"{t}\"" (Solve.closeIn [] .paths (lit t)) |> reads,
       typed "closed text, name" b s!"{t} ++" "String" "n" s!"\"{t}\" ++ n" (Solve.closeIn [] .paths (ATm.cat [] (lit t) ATm.top)) |> reads]) ++
    values.flatMap fun q =>
      let at_ := s!"String @FileRead \"{spelled q}\""
      [typed "closed value" b (spelled q) at_ "v" "v" (Solve.closeIn [] .paths (.lit [q])) |> reads,
       typed "closed value" b s!"{spelled q} ++ /b" at_ "v" "v ++ \"/b\"" (Solve.closeIn [] .paths (ATm.cat [] (.lit [q]) (lit "/b"))) |> reads]
where
  reads (c : Case) : Case := { c with via := "reads" }
  B : List Bound := [{ auth := Auth.top, range := .paths }]

def main (args : List String) : IO Unit := do
  match args with
  | [out, n] =>
    let n := n.toNat!
    let cases := leads n ++ tails (n - 1) ++ belows (n - 1) ++ fronts (n - 1) ++ pasts (n - 1) ++
      inners (n - 1) ++ twices ++ bounded (n - 1) ++ valued (n - 3) ++ grouped (n - 2) ++
      joined (n - 3) ++ ranged (n - 1)
    let mut src := #[]
    let mut tsv := #[]
    for (c, i) in cases.zipIdx do
      let row := if c.binder then "p" else s!"\"{spelled c.sig}\""
      let ok := if c.binder then ATm.le (ranged.B) c.term (.var 0) else ATm.le [] c.term (.lit [c.sig])
      tsv := tsv.push s!"{3 * i + 1}\t{if ok then 1 else 0}\t{c.shape}\t{row}\t={c.text}"
      src := src.push
        s!"u{i} : {c.takes} -> <FileRead {row}> Result String String\nu{i} {c.args} = {c.via} ({c.body})\n"
    IO.FS.writeFile (out ++ "/unseen.mdk") ("\n".intercalate src.toList ++
      "\nreads : (p : String @FileRead*) -> <FileRead p> Result String String\nreads p = readFile p\n\nmain = println 1\n")
    IO.FS.writeFile (out ++ "/unseen.tsv") ("\n".intercalate tsv.toList ++ "\n")
  | _ => throw (IO.userError "usage: UnseenCases <directory> <length>")
