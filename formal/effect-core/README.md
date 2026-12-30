# Effect Core (spike)

A small model of Medaka's effect rules in Lean 4, with machine-checked proofs. It is the spike
behind `docs/design/EFFECTS-FORMALIZATION-DESIGN.md`; read that first.

## Build

```sh
elan toolchain install "$(cat lean-toolchain)"   # once
lake build                                       # about 5 seconds
```

The build prints the verdicts of the example programs and the axioms each theorem rests on.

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

## History

`history/CLASSIFICATION.tsv` classifies the 231 effect-system issues found among 679 read on
2026-12-30. Columns, tab-separated: issue number, scope, kind, layer, what would have caught
it, confidence, reason, state, date filed, labels, title. `history/RUBRIC.md` is the
instruction the classifiers were given; it defines each column's values.
