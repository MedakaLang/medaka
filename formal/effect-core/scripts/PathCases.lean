/-
  Prints the model's three verdicts on every name over the characters `a`, `.`
  and `/` up to a length, written after a lead, for the pattern `d/*`: whether
  the checker takes the text to be within it (`Path.within`), whether the
  pattern admits it whatever the working directory is (`Path.admits`), and
  whether the runtime admits it in the working directory given
  (`Path.admitsAt`), each `1` or `0`, then `=` and the name, with tabs between.
  `test/formal_agreement.sh` asks the compiler the first and the runtime the
  third of each name.

  Run after a build:  lake env lean --run scripts/PathCases.lean /w/a d d/ 7
-/
import EffectCore.Path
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
  | _ => throw (IO.userError "usage: PathCases <working directory> <directory> <lead> <length>")
