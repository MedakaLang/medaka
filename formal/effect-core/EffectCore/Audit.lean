/-
  Effect Core.  What the theorems rest on.

  `#standard_axioms` fails the build when a theorem depends on an axiom other than
  the three of Lean's standard library.  An unfinished proof is the axiom `sorryAx`,
  so one anywhere beneath a named theorem fails the build too.
-/
import Lean.Elab.Command
import Lean.Util.CollectAxioms
import EffectCore.Soundness
import EffectCore.Interfaces
import EffectCore.Data
import EffectCore.Variance
import EffectCore.Refuted
import EffectCore.Frames.Refusal

open Lean Elab Command in
elab "#standard_axioms " ids:ident+ : command => do
  for id in ids do
    let name ← liftCoreM <| realizeGlobalConstNoOverloadWithInfo id
    for a in ← collectAxioms name do
      unless a == ``propext || a == ``Classical.choice || a == ``Quot.sound do
        throwErrorAt id "{name} rests on the axiom {a}"

#standard_axioms
  EffectCore.ATm.cat_sound
  EffectCore.Range.keeps_sound
  EffectCore.Range.close_has
  EffectCore.Range.close_sound
  EffectCore.boundsOk_sound
  EffectCore.infer_sound
  EffectCore.program_sound
  EffectCore.program_sound_closed
  EffectCore.iprogram_sound
  EffectCore.dprogram_sound
  EffectCore.evidence_serves
  EffectCore.returned_not_served
  EffectCore.catKeep_unsound
  EffectCore.text_prefix_not_beneath
  EffectCore.dots_append_not_beneath
  EffectCore.bare_append_not_within
  EffectCore.Path.within_admits
  EffectCore.Path.under_admits
  EffectCore.Path.admits_admitsAt
  EffectCore.Path.admitsAt_beneath
  EffectCore.Path.admits_beneath
  EffectCore.Path.within_beneath
  EffectCore.Path.admits_append
  EffectCore.Pat.covers_sound
  EffectCore.Pat.close_sound
  EffectCore.Pat.cat_sound
  EffectCore.Path.lex_lengthen
  EffectCore.Pat.seen_beneath
  EffectCore.Frames.program_sound
  EffectCore.Frames.call_frames_in_force
  EffectCore.Frames.granted_in_call
  EffectCore.Frames.granted_in_main
  EffectCore.Frames.seen_granted
  EffectCore.Pat.holds_leads
