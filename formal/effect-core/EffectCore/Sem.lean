/-
  Effect Core.  What a type means: the values it holds, and for a
  function what a call of it may ask the runtime for.  Lemmas on rows,
  subtyping and substitution.
-/
import EffectCore.Typing
namespace EffectCore

-- Rows.

theorem Row.eval_admits_read (δ : Nat → Auth) (η : Nat → CRow) (r : Row) (p : Str) :
    (r.eval δ η).admits (.read p) ↔ (r.fr.eval δ).den p ∨ ∃ k, k ∈ r.tail ∧ (η k).fr.den p := by
  simp only [Row.eval, CRow.admits, Auth.den_append]
  constructor
  · rintro (h | ⟨q, hq, hd⟩)
    · exact Or.inl h
    · obtain ⟨k, hk, hqk⟩ := List.mem_flatMap.mp hq
      exact Or.inr ⟨k, hk, q, hqk, hd⟩
  · rintro (h | ⟨k, hk, q, hqk, hd⟩)
    · exact Or.inl h
    · exact Or.inr ⟨q, List.mem_flatMap.mpr ⟨k, hk, hqk⟩, hd⟩

theorem Row.eval_admits_print (δ : Nat → Auth) (η : Nat → CRow) (r : Row) :
    (r.eval δ η).admits .print ↔ r.out = true ∨ ∃ k, k ∈ r.tail ∧ (η k).out = true := by
  simp only [Row.eval, CRow.admits, Bool.or_eq_true, List.any_eq_true]

theorem Row.join_admits (δ : Nat → Auth) (η : Nat → CRow) (r s : Row) (ev : Ev) :
    ((r.join s).eval δ η).admits ev ↔ (r.eval δ η).admits ev ∨ (s.eval δ η).admits ev := by
  cases ev with
  | read p =>
    simp only [Row.eval_admits_read, Row.join, ATm.eval, Auth.den_append, List.mem_append]
    constructor
    · rintro ((h | h) | ⟨k, hk | hk, h⟩)
      · exact Or.inl (Or.inl h)
      · exact Or.inr (Or.inl h)
      · exact Or.inl (Or.inr ⟨k, hk, h⟩)
      · exact Or.inr (Or.inr ⟨k, hk, h⟩)
    · rintro ((h | ⟨k, hk, h⟩) | (h | ⟨k, hk, h⟩))
      · exact Or.inl (Or.inl h)
      · exact Or.inr ⟨k, Or.inl hk, h⟩
      · exact Or.inl (Or.inr h)
      · exact Or.inr ⟨k, Or.inr hk, h⟩
  | print =>
    simp only [Row.eval_admits_print, Row.join, Bool.or_eq_true, List.mem_append]
    constructor
    · rintro ((h | h) | ⟨k, hk | hk, h⟩)
      · exact Or.inl (Or.inl h)
      · exact Or.inr (Or.inl h)
      · exact Or.inl (Or.inr ⟨k, hk, h⟩)
      · exact Or.inr (Or.inr ⟨k, hk, h⟩)
    · rintro ((h | ⟨k, hk, h⟩) | (h | ⟨k, hk, h⟩))
      · exact Or.inl (Or.inl h)
      · exact Or.inr ⟨k, Or.inl hk, h⟩
      · exact Or.inl (Or.inr h)
      · exact Or.inr ⟨k, Or.inr hk, h⟩

theorem Row.empty_admits (δ : Nat → Auth) (η : Nat → CRow) (ev : Ev) :
    ¬ (Row.empty.eval δ η).admits ev := by
  cases ev with
  | read p =>
    rw [Row.eval_admits_read]
    simp [Row.empty, ATm.bot, ATm.eval, Auth.den]
  | print =>
    rw [Row.eval_admits_print]
    simp [Row.empty]

theorem Row.le_sound {B : List Bound} {r s : Row} (h : Row.le B r s = true)
    {δ : Nat → Auth} (hδ : Bounded B δ) (η : Nat → CRow) (ev : Ev)
    (hr : (r.eval δ η).admits ev) : (s.eval δ η).admits ev := by
  simp only [Row.le, Bool.and_eq_true] at h
  obtain ⟨⟨hfr, hout⟩, htail⟩ := h
  have ht : ∀ k, k ∈ r.tail → k ∈ s.tail := by
    intro k hk
    have := List.all_eq_true.mp htail k hk
    simpa using this
  cases ev with
  | read p =>
    rw [Row.eval_admits_read] at hr ⊢
    rcases hr with h | ⟨k, hk, h⟩
    · exact Or.inl (ATm.le_sound hfr hδ p h)
    · exact Or.inr ⟨k, ht k hk, h⟩
  | print =>
    rw [Row.eval_admits_print] at hr ⊢
    rcases hr with h | ⟨k, hk, h⟩
    · simp [h] at hout
      exact Or.inl hout
    · exact Or.inr ⟨k, ht k hk, h⟩

-- What a type means.

/-- What each type variable stands for: any set of values. -/
abbrev TEnv := Nat → Val → Prop

/-- The values of a type.  A function's values are those every call of which, at any
    fuel, asks only for what the row admits and gives a value of the result type.
    A type variable has the values its environment gives it. -/
def V (P : List FunDef) (δ : Nat → Auth) (η : Nat → CRow) (ρ : TEnv) : Ty → Val → Prop
  | .unit, v => v = .unit
  | .str q, v => ∃ s, v = .str s ∧ (q.eval δ).den s
  | .arr a r b, v => ∀ arg, V P δ η ρ a arg → ∀ n,
      (∀ ev, ev ∈ (apply P n v arg).2 → (r.eval δ η).admits ev) ∧
      (∀ w, (apply P n v arg).1 = .ok w → V P δ η ρ b w)
  | .tvar k, v => ρ k v
  | .data .., _ => False
  | .tapp .., _ => False

/-- A term run in an environment: at any fuel its trace is within the row and its
    value, if it gives one, is of the type. -/
def E (P : List FunDef) (δ : Nat → Auth) (η : Nat → CRow) (ρ : TEnv) (t : Ty) (r : Row)
    (env : List Val) (e : Tm) : Prop :=
  ∀ n, (∀ ev, ev ∈ (eval P n env e).2 → (r.eval δ η).admits ev) ∧
    (∀ w, (eval P n env e).1 = .ok w → V P δ η ρ t w)

-- Subtyping.

theorem Ty.subP_sound (P : List FunDef) {B : List Bound} {δ : Nat → Auth} (hδ : Bounded B δ)
    (η : Nat → CRow) (ρ : TEnv) :
    ∀ (t1 t2 : Ty),
      (Ty.subP B true t1 t2 = true → ∀ v, V P δ η ρ t1 v → V P δ η ρ t2 v) ∧
      (Ty.subP B false t1 t2 = true → ∀ v, V P δ η ρ t2 v → V P δ η ρ t1 v) := by
  intro t1
  induction t1 with
  | unit =>
    intro t2
    cases t2 <;> simp [Ty.subP, V]
  | str q1 =>
    intro t2
    cases t2 with
    | unit => simp [Ty.subP]
    | arr a r b => simp [Ty.subP]
    | tvar k => simp [Ty.subP]
    | data d as rs => simp [Ty.subP]
    | tapp f a => simp [Ty.subP]
    | str q2 =>
      constructor
      · intro h v hv
        simp only [Ty.subP] at h
        obtain ⟨s, rfl, hs⟩ := hv
        exact ⟨s, rfl, ATm.le_sound h hδ s hs⟩
      · intro h v hv
        simp only [Ty.subP] at h
        obtain ⟨s, rfl, hs⟩ := hv
        exact ⟨s, rfl, ATm.le_sound h hδ s hs⟩
  | arr a1 r1 b1 iha ihb =>
    intro t2
    cases t2 with
    | unit => simp [Ty.subP]
    | str q => simp [Ty.subP]
    | tvar k => simp [Ty.subP]
    | data d as rs => simp [Ty.subP]
    | tapp f a => simp [Ty.subP]
    | arr a2 r2 b2 =>
      constructor
      · intro h v hv
        simp only [Ty.subP, Bool.and_eq_true] at h
        obtain ⟨⟨ha, hr⟩, hb⟩ := h
        intro arg harg n
        have harg1 := (iha a2).2 ha arg harg
        obtain ⟨htr, hres⟩ := hv arg harg1 n
        exact ⟨fun ev hev => Row.le_sound hr hδ η ev (htr ev hev),
               fun w hw => (ihb b2).1 hb w (hres w hw)⟩
      · intro h v hv
        simp only [Ty.subP, Bool.and_eq_true] at h
        obtain ⟨⟨ha, hr⟩, hb⟩ := h
        intro arg harg n
        have harg2 := (iha a2).1 ha arg harg
        obtain ⟨htr, hres⟩ := hv arg harg2 n
        exact ⟨fun ev hev => Row.le_sound hr hδ η ev (htr ev hev),
               fun w hw => (ihb b2).2 hb w (hres w hw)⟩

  | tvar j =>
    intro t2
    cases t2 with
    | tvar k =>
      simp only [Ty.subP, beq_iff_eq]
      exact ⟨fun h v hv => by subst h; exact hv, fun h v hv => by subst h; exact hv⟩
    | unit => simp [Ty.subP]
    | str q => simp [Ty.subP]
    | arr a r b => simp [Ty.subP]
    | data d as rs => simp [Ty.subP]
    | tapp f a => simp [Ty.subP]
  | data d as rs =>
    intro t2
    cases t2 <;> simp [Ty.subP, V]
  | tapp f a _ _ =>
    intro t2
    cases t2 <;> simp [Ty.subP, V]

theorem Ty.sub_sound (P : List FunDef) {B : List Bound} {δ : Nat → Auth} (hδ : Bounded B δ)
    (η : Nat → CRow) (ρ : TEnv) {t1 t2 : Ty} (h : Ty.sub B t1 t2 = true) (v : Val)
    (hv : V P δ η ρ t1 v) : V P δ η ρ t2 v :=
  (Ty.subP_sound P hδ η ρ t1 t2).1 h v hv

theorem Ty.meet_sound (P : List FunDef) {B : List Bound} {δ : Nat → Auth} (hδ : Bounded B δ)
    (η : Nat → CRow) (ρ : TEnv) {a1 a2 a : Ty} (h : Ty.meet B a1 a2 = some a) :
    (∀ v, V P δ η ρ a v → V P δ η ρ a1 v) ∧ (∀ v, V P δ η ρ a v → V P δ η ρ a2 v) := by
  unfold Ty.meet at h
  split at h
  · rename_i heq
    cases h
    subst heq
    exact ⟨fun v hv => hv, fun v hv => hv⟩
  · split at h
    · rename_i hs
      cases h
      exact ⟨fun v hv => hv, fun v hv => Ty.sub_sound P hδ η ρ hs v hv⟩
    · split at h
      · rename_i hs
        cases h
        exact ⟨fun v hv => Ty.sub_sound P hδ η ρ hs v hv, fun v hv => hv⟩
      · split at h
        · rename_i hs
          cases h
          simp only [Bool.and_eq_true] at hs
          exact ⟨fun v hv => Ty.sub_sound P hδ η ρ hs.1 v hv, fun v hv => Ty.sub_sound P hδ η ρ hs.2 v hv⟩
        · cases h

theorem Ty.lub_sound (P : List FunDef) {B : List Bound} {δ : Nat → Auth} (hδ : Bounded B δ)
    (η : Nat → CRow) (ρ : TEnv) :
    ∀ (t1 t2 t : Ty), Ty.lub B t1 t2 = some t →
      (∀ v, V P δ η ρ t1 v → V P δ η ρ t v) ∧ (∀ v, V P δ η ρ t2 v → V P δ η ρ t v) := by
  intro t1
  induction t1 with
  | unit =>
    intro t2 t h
    cases t2 <;> simp [Ty.lub] at h
    subst h
    exact ⟨fun v hv => hv, fun v hv => hv⟩
  | str q1 =>
    intro t2 t h
    cases t2 <;> simp [Ty.lub] at h
    subst h
    rename_i q2
    constructor
    · rintro v ⟨s, rfl, hs⟩
      exact ⟨s, rfl, (Auth.den_append _ _ _).mpr (Or.inl hs)⟩
    · rintro v ⟨s, rfl, hs⟩
      exact ⟨s, rfl, (Auth.den_append _ _ _).mpr (Or.inr hs)⟩
  | arr a1 r1 b1 _ ihb =>
    intro t2 t h
    cases t2 with
    | unit => simp [Ty.lub] at h
    | str q => simp [Ty.lub] at h
    | tvar k => simp [Ty.lub] at h
    | data d as rs => simp [Ty.lub] at h
    | tapp f a => simp [Ty.lub] at h
    | arr a2 r2 b2 =>
      simp only [Ty.lub] at h
      split at h
      · rename_i a b hm hb
        cases h
        obtain ⟨m1, m2⟩ := Ty.meet_sound P hδ η ρ hm
        obtain ⟨h1, h2⟩ := ihb b2 b hb
        constructor
        · intro v hv arg harg n
          obtain ⟨htr, hres⟩ := hv arg (m1 arg harg) n
          exact ⟨fun ev hev => (Row.join_admits δ η r1 r2 ev).mpr (Or.inl (htr ev hev)),
                 fun w hw => h1 w (hres w hw)⟩
        · intro v hv arg harg n
          obtain ⟨htr, hres⟩ := hv arg (m2 arg harg) n
          exact ⟨fun ev hev => (Row.join_admits δ η r1 r2 ev).mpr (Or.inr (htr ev hev)),
                 fun w hw => h2 w (hres w hw)⟩
      · cases h

  | tvar j =>
    intro t2 t h
    cases t2 with
    | tvar k =>
      simp only [Ty.lub] at h
      split at h
      · rename_i hjk
        cases h
        subst hjk
        exact ⟨fun v hv => hv, fun v hv => hv⟩
      · cases h
    | unit => simp [Ty.lub] at h
    | str q => simp [Ty.lub] at h
    | arr a r b => simp [Ty.lub] at h
    | data d as rs => simp [Ty.lub] at h
    | tapp f a => simp [Ty.lub] at h
  | data d as rs =>
    intro t2 t h
    cases t2 <;> simp [Ty.lub] at h
  | tapp f a _ _ =>
    intro t2 t h
    cases t2 <;> simp [Ty.lub] at h

-- Substitution: a use of a function reads its type with the use's authorities, rows
-- and types.

theorem ATm.subst_eval (σ : List ATm) (δ : Nat → Auth) (q : ATm) :
    (q.subst σ).eval δ = q.eval (fun k => (σ.getD k ATm.bot).eval δ) := by
  induction q with
  | lit a => rfl
  | var k => rfl
  | join a b iha ihb => simp only [ATm.subst, ATm.eval, iha, ihb]

theorem foldr_join_den (g : Nat → ATm) (base : ATm) (δ : Nat → Auth) (l : List Nat) (t : Str) :
    ((l.foldr (fun k acc => ATm.join (g k) acc) base).eval δ).den t ↔
      (base.eval δ).den t ∨ ∃ k, k ∈ l ∧ ((g k).eval δ).den t := by
  induction l with
  | nil => simp
  | cons x xs ih =>
    simp only [List.foldr, ATm.eval, Auth.den_append, ih, List.mem_cons]
    constructor
    · rintro (h | h | ⟨k, hk, h⟩)
      · exact Or.inr ⟨x, Or.inl rfl, h⟩
      · exact Or.inl h
      · exact Or.inr ⟨k, Or.inr hk, h⟩
    · rintro (h | ⟨k, rfl | hk, h⟩)
      · exact Or.inr (Or.inl h)
      · exact Or.inl h
      · exact Or.inr (Or.inr ⟨k, hk, h⟩)

theorem Row.subst_admits (σa : List ATm) (σr : List Row) (δ : Nat → Auth) (η : Nat → CRow)
    (r : Row) (ev : Ev) :
    ((r.subst σa σr).eval δ η).admits ev ↔
      (r.eval (fun k => (σa.getD k ATm.bot).eval δ)
              (fun k => (σr.getD k Row.empty).eval δ η)).admits ev := by
  cases ev with
  | read p =>
    rw [Row.eval_admits_read, Row.eval_admits_read]
    simp only [Row.subst, foldr_join_den, ATm.subst_eval, List.mem_flatMap]
    constructor
    · rintro ((h | ⟨k, hk, h⟩) | ⟨j, ⟨k, hk, hj⟩, h⟩)
      · exact Or.inl h
      · exact Or.inr ⟨k, hk, (Row.eval_admits_read δ η _ p).mpr (Or.inl h)⟩
      · exact Or.inr ⟨k, hk, (Row.eval_admits_read δ η _ p).mpr (Or.inr ⟨j, hj, h⟩)⟩
    · rintro (h | ⟨k, hk, h⟩)
      · exact Or.inl (Or.inl h)
      · rcases (Row.eval_admits_read δ η _ p).mp h with h' | ⟨j, hj, h'⟩
        · exact Or.inl (Or.inr ⟨k, hk, h'⟩)
        · exact Or.inr ⟨j, ⟨k, hk, hj⟩, h'⟩
  | print =>
    rw [Row.eval_admits_print, Row.eval_admits_print]
    simp only [Row.subst, Bool.or_eq_true, List.any_eq_true, List.mem_flatMap]
    constructor
    · rintro ((h | ⟨k, hk, h⟩) | ⟨j, ⟨k, hk, hj⟩, h⟩)
      · exact Or.inl h
      · exact Or.inr ⟨k, hk, (Row.eval_admits_print δ η _).mpr (Or.inl h)⟩
      · exact Or.inr ⟨k, hk, (Row.eval_admits_print δ η _).mpr (Or.inr ⟨j, hj, h⟩)⟩
    · rintro (h | ⟨k, hk, h⟩)
      · exact Or.inl (Or.inl h)
      · rcases (Row.eval_admits_print δ η _).mp h with h' | ⟨j, hj, h'⟩
        · exact Or.inl (Or.inr ⟨k, hk, h'⟩)
        · exact Or.inr ⟨j, ⟨k, hk, hj⟩, h'⟩

theorem V_subst (P : List FunDef) (σa : List ATm) (σr : List Row) (σt : List Ty) (δ : Nat → Auth)
    (η : Nat → CRow) (ρ : TEnv) :
    ∀ (t : Ty) (v : Val),
      V P δ η ρ (t.subst σa σr σt) v ↔
        V P (fun k => (σa.getD k ATm.bot).eval δ) (fun k => (σr.getD k Row.empty).eval δ η)
          (fun k => V P δ η ρ ((σt[k]?).getD (.tvar k))) t v := by
  intro t
  induction t with
  | unit => intro v; simp [Ty.subst, V]
  | str q => intro v; simp only [Ty.subst, V, ATm.subst_eval]
  | arr a r b iha ihb =>
    intro v
    simp only [Ty.subst, V]
    constructor
    · intro h arg harg n
      obtain ⟨htr, hres⟩ := h arg ((iha arg).mpr harg) n
      exact ⟨fun ev hev => (Row.subst_admits σa σr δ η r ev).mp (htr ev hev),
             fun w hw => (ihb w).mp (hres w hw)⟩
    · intro h arg harg n
      obtain ⟨htr, hres⟩ := h arg ((iha arg).mp harg) n
      exact ⟨fun ev hev => (Row.subst_admits σa σr δ η r ev).mpr (htr ev hev),
             fun w hw => (ihb w).mpr (hres w hw)⟩
  | tvar k => intro v; exact Iff.rfl
  | data d as rs => intro v; simp [Ty.subst, V]
  | tapp f a _ _ => intro v; simp [Ty.subst, V]

theorem ATm.eval_holds {B : List Bound} {δ : Nat → Auth} (hδ : Bounded B δ) {r : Range} {a : ATm}
    (h : a.inRange B r = true) : r.holds (a.eval δ) = true := by
  simp only [ATm.inRange, Bool.or_eq_true, Bool.and_eq_true, beq_iff_eq] at h
  rcases h with h | ⟨hl, hv⟩
  · subst h
    simp [Range.holds, Range.has]
  induction a with
  | lit _ => exact hl
  | var k =>
    have := List.all_eq_true.mp hv k (by simp [ATm.vars])
    cases hB : B[k]? with
    | none => simp [hB] at this
    | some b =>
      simp only [hB] at this
      exact Range.within_holds this (hδ k b hB).2
  | join a b iha ihb =>
    simp only [Range.holds, ATm.lits, ATm.vars, List.all_append, Bool.and_eq_true] at hl hv
    simp only [ATm.eval, Range.holds, List.all_append, Bool.and_eq_true]
    exact ⟨iha hl.1 hv.1, ihb hl.2 hv.2⟩

theorem boundsOk_sound {B : List Bound} {δ : Nat → Auth} (hδ : Bounded B δ) :
    ∀ (as : List ATm) (bs : List Bound), boundsOk B as bs = true →
      Bounded bs (fun k => (as.getD k ATm.bot).eval δ) := by
  intro as
  induction as with
  | nil =>
    intro bs h k b hb
    cases bs with
    | nil => simp at hb
    | cons _ _ => simp [boundsOk] at h
  | cons a as ih =>
    intro bs h k b hb
    cases bs with
    | nil => simp [boundsOk] at h
    | cons b0 bs =>
      simp only [boundsOk, Bool.and_eq_true] at h
      obtain ⟨⟨h0, hr⟩, hrest⟩ := h
      cases k with
      | zero =>
        simp at hb
        subst hb
        refine ⟨fun t ht => ?_, by simpa using ATm.eval_holds hδ hr⟩
        have := ATm.le_sound h0 hδ t (by simpa using ht)
        simpa [ATm.eval] using this
      | succ k =>
        simp at hb
        simpa using ih bs hrest k b hb

end EffectCore
