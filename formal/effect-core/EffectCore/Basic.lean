/-
  Effect Core, spike.  The authority domain: patterns over texts, in the text
  order (no path normal form), the order check and the abstraction of `++`.
-/
namespace EffectCore

abbrev Str := List Char

/-- One element of the `Prefix` domain: an exact text, or every text that begins with one. -/
inductive Pat where
  | exact (s : Str)
  | pre (s : Str)
  deriving DecidableEq, Repr

/-- A concrete authority: what any member admits. `[]` admits nothing. -/
abbrev Auth := List Pat

def Pat.den : Pat → Str → Prop
  | .exact s, t => t = s
  | .pre s, t => s <+: t

def Auth.den (a : Auth) (t : Str) : Prop := ∃ p, p ∈ a ∧ p.den t

/-- The whole domain. -/
def Auth.top : Auth := [.pre []]

theorem Auth.top_den (t : Str) : Auth.top.den t :=
  ⟨.pre [], by simp [Auth.top], by simp [Pat.den]⟩

theorem Auth.den_append (a b : Auth) (t : Str) : (a ++ b).den t ↔ a.den t ∨ b.den t := by
  constructor
  · rintro ⟨p, hp, hd⟩
    rcases List.mem_append.mp hp with h | h
    · exact Or.inl ⟨p, h, hd⟩
    · exact Or.inr ⟨p, h, hd⟩
  · rintro (⟨p, hp, hd⟩ | ⟨p, hp, hd⟩)
    · exact ⟨p, List.mem_append.mpr (Or.inl hp), hd⟩
    · exact ⟨p, List.mem_append.mpr (Or.inr hp), hd⟩

/-- `covers q p`: everything `p` admits, `q` admits. -/
def Pat.covers : Pat → Pat → Bool
  | .pre s, .pre t => s.isPrefixOf t
  | .pre s, .exact t => s.isPrefixOf t
  | .exact s, .exact t => s == t
  | .exact _, .pre _ => false

theorem Pat.covers_sound {q p : Pat} (h : q.covers p = true) (t : Str) (hp : p.den t) : q.den t := by
  cases q <;> cases p <;> simp [Pat.covers] at h <;> simp [Pat.den] at hp ⊢
  · subst h; exact hp
  · subst hp; exact List.isPrefixOf_iff_prefix.mp (by simpa using h)
  · exact List.IsPrefix.trans (List.isPrefixOf_iff_prefix.mp (by simpa using h)) hp

def Auth.le (a b : Auth) : Bool := a.all (fun p => b.any (fun q => q.covers p))

theorem Auth.le_sound {a b : Auth} (h : a.le b = true) (t : Str) (ha : a.den t) : b.den t := by
  obtain ⟨p, hp, hd⟩ := ha
  have := List.all_eq_true.mp h p hp
  obtain ⟨q, hq, hc⟩ := List.any_eq_true.mp this
  exact ⟨q, hq, Pat.covers_sound hc t hd⟩

/-- What a text within `p`, followed by a text nothing is known of, is within. -/
def Pat.open : Pat → Pat
  | .exact s => .pre s
  | .pre s => .pre s

theorem Pat.open_sound {p : Pat} {x : Str} (h : p.den x) (y : Str) : p.open.den (x ++ y) := by
  cases p <;> simp [Pat.den, Pat.open] at h ⊢
  · subst h; exact List.prefix_append _ _
  · exact List.IsPrefix.trans h (List.prefix_append _ _)

/-- A text within `p` followed by a text within `q`. -/
def Pat.cat : Pat → Pat → Pat
  | .exact s, .exact t => .exact (s ++ t)
  | .exact s, .pre t => .pre (s ++ t)
  | .pre s, _ => .pre s

theorem Pat.cat_sound {p q : Pat} {x y : Str} (hx : p.den x) (hy : q.den y) :
    (p.cat q).den (x ++ y) := by
  cases p <;> cases q <;> simp [Pat.den, Pat.cat] at hx hy ⊢
  · subst hx; subst hy; rfl
  · subst hx; exact (List.prefix_append_right_inj _).mpr hy
  · exact List.IsPrefix.trans hx (List.prefix_append _ _)
  · exact List.IsPrefix.trans hx (List.prefix_append _ _)

def Auth.cat (a b : Auth) : Auth := a.flatMap (fun p => b.map (fun q => p.cat q))

theorem Auth.cat_sound {a b : Auth} {x y : Str} (hx : a.den x) (hy : b.den y) :
    (a.cat b).den (x ++ y) := by
  obtain ⟨p, hp, hpx⟩ := hx
  obtain ⟨q, hq, hqy⟩ := hy
  refine ⟨p.cat q, ?_, Pat.cat_sound hpx hqy⟩
  simp only [Auth.cat, List.mem_flatMap, List.mem_map]
  exact ⟨p, hp, q, hq, rfl⟩

def Auth.open (a : Auth) : Auth := a.map Pat.open

theorem Auth.open_sound {a : Auth} {x : Str} (hx : a.den x) (y : Str) : a.open.den (x ++ y) := by
  obtain ⟨p, hp, hpx⟩ := hx
  exact ⟨p.open, List.mem_map.mpr ⟨p, hp, rfl⟩, Pat.open_sound hpx y⟩

/-- An authority as a type writes it: literals, variables (a binder's, by index) and joins. -/
inductive ATm where
  | lit (a : Auth)
  | var (k : Nat)
  | join (a b : ATm)
  deriving DecidableEq, Repr

def ATm.top : ATm := .lit Auth.top
def ATm.bot : ATm := .lit []

/-- The authority a term stands for once each variable has one. -/
def ATm.eval (δ : Nat → Auth) : ATm → Auth
  | .lit a => a
  | .var k => δ k
  | .join a b => a.eval δ ++ b.eval δ

def ATm.lits : ATm → Auth
  | .lit a => a
  | .var _ => []
  | .join a b => a.lits ++ b.lits

def ATm.vars : ATm → List Nat
  | .lit _ => []
  | .var k => [k]
  | .join a b => a.vars ++ b.vars

theorem ATm.eval_den (δ : Nat → Auth) (q : ATm) (t : Str) :
    (q.eval δ).den t ↔ q.lits.den t ∨ ∃ k, k ∈ q.vars ∧ (δ k).den t := by
  induction q with
  | lit a => simp [ATm.eval, ATm.lits, ATm.vars]
  | var k => simp [ATm.eval, ATm.lits, ATm.vars, Auth.den]
  | join a b iha ihb =>
    simp only [ATm.eval, ATm.lits, ATm.vars, Auth.den_append, iha, ihb, List.mem_append]
    constructor
    · rintro ((h | ⟨k, hk, h⟩) | (h | ⟨k, hk, h⟩))
      · exact Or.inl (Or.inl h)
      · exact Or.inr ⟨k, Or.inl hk, h⟩
      · exact Or.inl (Or.inr h)
      · exact Or.inr ⟨k, Or.inr hk, h⟩
    · rintro ((h | h) | ⟨k, hk | hk, h⟩)
      · exact Or.inl (Or.inl h)
      · exact Or.inr (Or.inl h)
      · exact Or.inl (Or.inr ⟨k, hk, h⟩)
      · exact Or.inr (Or.inr ⟨k, hk, h⟩)

/-- A valuation respects the bounds its variables were declared with. -/
def Bounded (B : List Auth) (δ : Nat → Auth) : Prop :=
  ∀ k b, B[k]? = some b → ∀ t, (δ k).den t → b.den t

/-- The order check on terms, under the bounds of the variables in scope. -/
def ATm.le (B : List Auth) (a b : ATm) : Bool :=
  Auth.le a.lits b.lits &&
    a.vars.all (fun k => b.vars.contains k ||
      (match B[k]? with
       | some bd => Auth.le bd b.lits
       | none => false))

theorem ATm.le_sound {B : List Auth} {a b : ATm} (h : ATm.le B a b = true)
    {δ : Nat → Auth} (hδ : Bounded B δ) (t : Str) (ha : (a.eval δ).den t) : (b.eval δ).den t := by
  simp only [ATm.le, Bool.and_eq_true] at h
  obtain ⟨hl, hv⟩ := h
  rw [ATm.eval_den] at ha ⊢
  rcases ha with ha | ⟨k, hk, hkd⟩
  · exact Or.inl (Auth.le_sound hl t ha)
  · have := List.all_eq_true.mp hv k hk
    simp only [Bool.or_eq_true] at this
    rcases this with hc | hb
    · exact Or.inr ⟨k, by simpa using hc, hkd⟩
    · cases hB : B[k]? with
      | none => simp [hB] at hb
      | some bd =>
        simp only [hB] at hb
        exact Or.inl (Auth.le_sound hb t (hδ k bd hB t hkd))

/-- The authority of `e₁ ++ e₂` from those of its parts.  A variable on the left
    gives the whole domain: nothing says what it stands for is a pattern. -/
def ATm.cat : ATm → ATm → ATm
  | .lit a, .lit b => .lit (Auth.cat a b)
  | .lit a, _ => .lit a.open
  | _, _ => ATm.top

theorem ATm.cat_sound {a b : ATm} {δ : Nat → Auth} {x y : Str}
    (hx : (a.eval δ).den x) (hy : (b.eval δ).den y) : ((a.cat b).eval δ).den (x ++ y) := by
  cases a with
  | lit a =>
    cases b with
    | lit b => exact Auth.cat_sound hx hy
    | var k => exact Auth.open_sound hx y
    | join b c => exact Auth.open_sound hx y
  | var k => exact Auth.top_den _
  | join a c => exact Auth.top_den _

end EffectCore
