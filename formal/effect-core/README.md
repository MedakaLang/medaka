# Effect Core

A small model of Medaka's effect rules in Lean 4, with machine-checked proofs. The design is
`docs/design/EFFECTS-FORMALIZATION-DESIGN.md`; read that first. This is its stage 1: the
model covers computed paths, bounded authority binders, row variables, callbacks and the
run-time file bound, and nothing else yet.

## Build

```sh
elan toolchain install "$(cat lean-toolchain)"   # once; about 3 GB unpacked
lake build                                       # about 5 seconds
```

From the repository root, `sh test/formal_effect_core.sh` runs the same build and is what the
`formal` job of CI runs. The build is the whole check. It fails when:

- a proof does not go through;
- a theorem named in `EffectCore/Audit.lean` rests on an axiom other than `propext`,
  `Classical.choice` and `Quot.sound` (an unfinished proof is the axiom `sorryAx`);
- the checker accepts a hole of `EffectCore/Corpus.lean` or refuses its control.

It also prints the verdicts of the example programs.

## Layout

| File | Holds |
|---|---|
| `EffectCore/Basic.lean` | Texts, patterns, authorities, authority terms, their order, the rule for `++` |
| `EffectCore/Syntax.lean` | Rows, types, explicit terms, top-level functions, the run with its trace |
| `EffectCore/Typing.lean` | The typing rules, the checker `infer`, and `infer_sound` |
| `EffectCore/Sem.lean` | What a type means; lemmas on rows, subtyping and substitution |
| `EffectCore/Soundness.lean` | `program_sound`: a checked program asks only for what its row admits |
| `EffectCore/Examples.lean` | Programs through the checker, historical hole shapes among them |
| `EffectCore/Refuted.lean` | A rule the compiler once had, refuted |
| `EffectCore/Frames/Lang.lean` | The same language with the run-time file bound (frames, hidden grants, owner frames) |
| `EffectCore/Frames/Sound.lean` | `program_sound` with frames, and `call_frames_in_force` |
| `EffectCore/Frames/Examples.lean` | Runs with the frames in force at each request |
| `EffectCore/Corpus.lean` | The hole corpus, core side: each historical hole refused, its control accepted |
| `EffectCore/Audit.lean` | The axioms each headline theorem may rest on |

## The hole corpus

`test/effect_hole_fixtures/INDEX.tsv` lists the 39 historical holes in the effect rules. A
hole with both sides has an entry in `EffectCore/Corpus.lean` and a pair of Medaka programs
beside the index, which `test/effect_hole_corpus_test.mdk` gives to the compiler. The others
name the feature of the model they wait for. Adding that feature adds their entries.

## History

`history/CLASSIFICATION.tsv` classifies the 231 effect-system issues found among 679 read on
2026-12-30. Columns, tab-separated: issue number, scope, kind, layer, what would have caught
it, confidence, reason, state, date filed, labels, title. `history/RUBRIC.md` is the
instruction the classifiers were given; it defines each column's values.
