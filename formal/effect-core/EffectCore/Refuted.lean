/-
  Effect Core.  A rule the compiler once had, written down, and refuted.
-/
import EffectCore.Basic
namespace EffectCore

/-- A text appended to a variable's value keeps the variable's authority
    (the rule behind MedakaLang/medaka#3501). -/
def catKeep (B : List Bound) : ATm → ATm → ATm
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

/-- MedakaLang/medaka#3636.  The text order is not the path order: a text that
    begins with `d/` need not name a place at or beneath `d`. -/
theorem text_prefix_not_beneath :
    ∃ d t : Str, (d ++ ['/']) <+: t ∧ ∀ cwd : List Str, ¬ Path.beneath cwd d t := by
  refine ⟨['d'], ['d', '/', '.', '.', '/', 'x'], ⟨['.', '.', '/', 'x'], rfl⟩, ?_⟩
  rintro cwd ⟨r, hr⟩
  have ht : Path.comps ['d', '/', '.', '.', '/', 'x'] = [['d'], Path.dots, ['x']] := by decide
  have hd : Path.comps ['d'] = [['d']] := by decide
  have ha : Path.isAbs ['d', '/', '.', '.', '/', 'x'] = false := by decide
  have hb : Path.dirAbs ['d'] = false := by decide
  rw [ht, hd, ha, hb] at hr
  simp [Path.place, Path.walk, Path.dots] at hr

/-- MedakaLang/medaka#3564.  A text within a pattern, a `/` and components
    that hold a `..` need not name a place at or beneath the pattern's
    directory: `Path.admits_append` asks that none be `..`. -/
theorem dots_append_not_beneath :
    ∃ d x y : Str, Path.admits d x = true ∧ ∀ cwd : List Str, ¬ Path.beneath cwd d (x ++ '/' :: y) := by
  refine ⟨['d'], ['d'], ['.', '.', '/', 'x'], by decide, ?_⟩
  rintro cwd ⟨r, hr⟩
  have ht : Path.comps (['d'] ++ '/' :: ['.', '.', '/', 'x']) = [['d'], Path.dots, ['x']] := by decide
  have hd : Path.comps ['d'] = [['d']] := by decide
  have ha : Path.isAbs (['d'] ++ '/' :: ['.', '.', '/', 'x']) = false := by decide
  have hb : Path.dirAbs ['d'] = false := by decide
  rw [ht, hd, ha, hb] at hr
  simp [Path.place, Path.walk, Path.dots] at hr

/-- MedakaLang/medaka#6027.  A text within a pattern followed by a text that
    does not begin with `/` need not be within it: the text may be the
    directory's own name, which the next characters lengthen. -/
theorem bare_append_not_within :
    ∃ d x y : Str, Path.admits d x = true ∧ Path.admits d (x ++ y) = false :=
  ⟨['a'], ['a'], ['b'], by decide, by decide⟩

/-- Why a pattern admits no empty text: the empty text and then a `/` is an
    absolute path, whatever the pattern's directory is. -/
theorem empty_then_slash_is_absolute (y : Str) : Path.isAbs ([] ++ '/' :: y) = true := rfl

end EffectCore
