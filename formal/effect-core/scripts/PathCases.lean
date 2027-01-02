/-
  Prints the model's three verdicts on every name over the characters `a`, `.`
  and `/` up to a length, written after a lead, for the pattern `d/*`: whether
  the checker takes the text to be within it (`Path.within`), whether the
  pattern admits it whatever the working directory is (`Path.admits`), and
  whether the runtime admits it in the working directory given
  (`Path.admitsAt`), each `1` or `0`, then `=` and the name, with tabs between.
  `test/formal_agreement.sh` asks the compiler the first of each name.

  With `held` at the end it prints one verdict before the name: whether a read of
  the lead and then the name, where the checker sees the lead alone, is carried
  out in a function whose row is `d/*`.  Two frames are in force, what the
  checker makes of the path (`Pat.start`) and the row, and both must hold it
  (`Frames.Ev.granted`).  The script asks the runtime the same.

  Run after a build:  lake env lean --run scripts/PathCases.lean /w/a d d/ 7
-/
import EffectCore.Frames.Refusal
open EffectCore

/-- Every text of one length over the three characters. -/
def exactly : Nat → List Str
  | 0 => [[]]
  | k + 1 => (exactly k).flatMap fun t => ['a', '.', '/'].map (· :: t)

def bit (b : Bool) : String := if b then "1" else "0"

def main (args : List String) : IO Unit := do
  match args with
  | [cwd, d, lead, n] =>
    let names := Path.comps cwd.toList
    for k in List.range (n.toNat! + 1) do
      for t in exactly k do
        let text := lead.toList ++ t
        IO.println s!"{bit (Path.within d.toList text)}\t{bit (Path.admits d.toList text)}\t{bit (Path.admitsAt names d.toList text)}\t={String.ofList t}"
  | [cwd, d, lead, n, "held"] =>
    let names := Path.comps cwd.toList
    let frames := [[Pat.start lead.toList], [Pat.dir d.toList]]
    for k in List.range (n.toNat! + 1) do
      for t in exactly k do
        let ev := Frames.Ev.read (lead.toList ++ t) frames
        IO.println s!"{bit (ev.granted names)}\t={String.ofList t}"
  | _ => throw (IO.userError "usage: PathCases <working directory> <directory> <lead> <length> [held]")
