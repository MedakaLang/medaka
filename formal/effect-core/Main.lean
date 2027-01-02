/-
  Writes generated cases: `effectgen <first seed> <count> <directory> [plain]`.
  One `p<seed>.mdk` per case, `cases.tsv` with the model's verdict on each, and
  `units.tsv` with what each case is made of.
  `plain` leaves out the parameters that write a pattern after `@`.
-/
import EffectCore.Gen
open EffectCore

def main (args : List String) : IO UInt32 := do
  match args with
  | first :: count :: dir :: rest =>
    let first := first.toNat!
    IO.FS.createDirAll dir
    let table ← IO.FS.Handle.mk (System.FilePath.mk dir / "cases.tsv") .write
    let units ← IO.FS.Handle.mk (System.FilePath.mk dir / "units.tsv") .write
    for i in [0:count.toNat!] do
      let _ := Gen.orderOf (first + i)
      let (c, src) := Gen.build (first + i) (rest != ["plain"])
      -- The source before the case is judged, and a line as soon as it is, so a
      -- run that is stopped shows which case it was on and leaves it to read.
      IO.FS.writeFile (System.FilePath.mk dir / s!"p{first + i}.mdk") src
      table.putStrLn (Gen.lineOf (first + i) c)
      units.putStrLn (c.units (first + i))
      table.flush
      units.flush
    return 0
  | _ =>
    IO.eprintln "usage: effectgen <first seed> <count> <directory> [plain]"
    return 2
