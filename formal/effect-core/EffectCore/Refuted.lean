/-
  Effect Core.  A rule the compiler once had, written down, and refuted.
-/
import EffectCore.Basic
namespace EffectCore

/-- A text appended to a variable's value keeps the variable's authority
    (the rule behind MedakaLang/medaka#3501). -/
def catKeep (B : List Auth) : ATm → ATm → ATm
  | .var k, _ => .var k
  | a, b => ATm.cat B a b

/-- It is not sound: a variable standing for the one text "a" does not admit "ab". -/
theorem catKeep_unsound :
    ¬ ∀ (a b : ATm) (δ : Nat → Auth) (x y : Str),
      (a.eval δ).den x → (b.eval δ).den y → ((catKeep [] a b).eval δ).den (x ++ y) := by
  intro h
  have h' := h (.var 0) (.lit [.exact ['b']]) (fun _ => [.exact ['a']]) ['a'] ['b']
    ⟨.exact ['a'], by simp [ATm.eval], by simp [Pat.den]⟩
    ⟨.exact ['b'], by simp [ATm.eval], by simp [Pat.den]⟩
  simp [catKeep, ATm.eval, Auth.den, Pat.den] at h'

end EffectCore
