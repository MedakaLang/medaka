/-
  Writes generated cases: `effectgen <first seed> <count> <directory> [plain]`.
  One `p<seed>.mdk` per case, and `cases.tsv` with the model's verdict on each.
  `plain` leaves out the parameters that write a pattern after `@`.
-/
import EffectCore.Gen
open EffectCore

def main (args : List String) : IO UInt32 := do
  match args with
  | first :: count :: dir :: rest =>
    let first := first.toNat!
    IO.FS.createDirAll dir
    let mut lines : Array String := #[]
    for i in [0:count.toNat!] do
      let (src, line) := Gen.caseOf (first + i) (rest != ["plain"])
      IO.FS.writeFile (System.FilePath.mk dir / s!"p{first + i}.mdk") src
      lines := lines.push line
    IO.FS.writeFile (System.FilePath.mk dir / "cases.tsv") ("\n".intercalate lines.toList ++ "\n")
    return 0
  | _ =>
    IO.eprintln "usage: effectgen <first seed> <count> <directory> [plain]"
    return 2
