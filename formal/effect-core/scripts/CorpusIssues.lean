/-
  Prints the issue number of each entry of the hole corpus, one to a line.
  `test/formal_effect_core.sh` compares the list with the rows of
  `test/effect_hole_fixtures/INDEX.tsv` that claim a core side.

  The import of the audit is for that script too: on a tree where the library
  no longer builds `EffectCore/Audit.lean`, this file does not load.

  Run after a build:  lake env lean --run scripts/CorpusIssues.lean
-/
import EffectCore.Corpus
import EffectCore.Audit

def main : IO Unit :=
  for e in EffectCore.Corpus.entries do
    IO.println e.issue
