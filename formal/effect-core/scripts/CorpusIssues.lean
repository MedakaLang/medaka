/-
  Prints the issue number of each entry of the hole corpus, one to a line.
  `test/formal_effect_core.sh` compares the list with the rows of
  `test/effect_hole_fixtures/INDEX.tsv` that claim a core side.

  Run after a build:  lake env lean --run scripts/CorpusIssues.lean
-/
import EffectCore.Corpus

def main : IO Unit := do
  for e in EffectCore.Corpus.entries do
    IO.println e.issue
  for e in EffectCore.Corpus.runHeld do
    IO.println e.issue
