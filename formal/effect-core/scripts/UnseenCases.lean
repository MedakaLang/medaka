/-
  Writes the appends the checker does not see whole, as Medaka source and as the
  model's verdict on each: whether `ATm.cat` of the parts is within the pattern of
  the signature (`ATm.le`).  The parts are texts over the characters `a`, `.` and
  `/`, a name nothing is known of, and a directory typed at a path pattern.

    lead   : "<text>" ++ n                   under each of seven patterns
    tail   : "<lead>" ++ n ++ "<text>"       under two
    below  : dir ++ ("<text>" ++ n)          with dir typed at each of six patterns
    whole  : dir ++ "<text>"                 the same
    front  : "<text>" ++ dir                 under each of six
    past   : ("a/" ++ n ++ "<text>") ++ dir  under `a/*`, and with a name in place of
             the directory
    inner  : "<text>" ++ ("<start>" ++ n)    for three starts
    twice  : dir ++ dir'                     for each pair of patterns

  The compiler reads a run of appends as one and the model reads each append by
  itself, so a case is grouped in the source as the model is asked it, and says
  nothing of the same parts grouped otherwise.

  `unseen.mdk` has a function to a case, and `unseen.tsv` a line to a case: the line
  of the function's signature, `1` where the model accepts it and `0` where it does
  not, the shape, the pattern and the text.  `test/formal_agreement.sh` asks the
  compiler the same.

  Run after a build:  lake env lean --run scripts/UnseenCases.lean <directory> 5
-/
import EffectCore.Basic
open EffectCore

def exactly : Nat → List String
  | 0 => [""]
  | k + 1 => (exactly k).flatMap fun t => ["a", ".", "/"].map (· ++ t)

def texts (n : Nat) : List String := (List.range (n + 1)).flatMap exactly

def lit (t : String) : ATm := .lit [.exact t.toList]
def dir (d : String) : ATm := .lit [.dir d.toList]

structure Case where
  shape : String
  /-- The directory of the signature's pattern. -/
  under : String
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

def main (args : List String) : IO Unit := do
  match args with
  | [out, n] =>
    let n := n.toNat!
    let cases := leads n ++ tails (n - 1) ++ belows (n - 1) ++ fronts (n - 1) ++ pasts (n - 1) ++
      inners (n - 1) ++ twices
    let mut src := #[]
    let mut tsv := #[]
    for (c, i) in cases.zipIdx do
      let ok := ATm.le [] c.term (dir c.under)
      tsv := tsv.push s!"{3 * i + 1}\t{if ok then 1 else 0}\t{c.shape}\t{c.under}/*\t={c.text}"
      src := src.push
        s!"u{i} : {c.takes} -> <FileRead \"{c.under}/*\"> Result String String\nu{i} {c.args} = readFile ({c.body})\n"
    IO.FS.writeFile (out ++ "/unseen.mdk") ("\n".intercalate src.toList ++ "\nmain = println 1\n")
    IO.FS.writeFile (out ++ "/unseen.tsv") ("\n".intercalate tsv.toList ++ "\n")
  | _ => throw (IO.userError "usage: UnseenCases <directory> <length>")
