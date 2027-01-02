/-
  Effect Core.  Which goals an instance serves.

  The evidence for `K t` is the record of the interface's methods at `t`, and of
  its superinterfaces' (`IfaceSig.flat`).  An impl builds it at the heads it
  writes.  A goal may want it at other types: `impl Display String` where the goal
  is `Display (String @"cfg/*")`.  The evidence at the heads is evidence at the
  goal when each method at the heads is a method at the goal, and that is a
  question of how the methods use the parameter.

  - Where every method only takes the parameter in, the goal's type may be
    narrower than the head's: a method that takes any text takes a bounded one.
  - Where every method only gives it out, the head's type may be the narrower.
  - Where they do both, the two must be the same type.
  - Where no method names it, the two may be any types.

  `evidence_serves` is that rule proved, for any number of parameters, each judged
  by itself.  The sign of an occurrence is the product of the signs on the way to
  it (`Ty.only`), and the head and the goal are compared by the order on types, so
  a head `List String` or `String -> Unit` needs no rule of its own.  A method's
  own context is a parameter of the method (`EffectCore/Interfaces.lean`), so an
  interface named there is read at the sign of an argument.

  A parameter that stands for a type constructor (`f` in `f a`) is not here: the
  model has no interface over one.  The compiler holds such a parameter to the
  head's own type.
-/
import EffectCore.Data
namespace EffectCore

/-- Whether every occurrence of the type variable `k` in a type has one sign: with
    `pos` true, each is where the type gives a value out; with false, each is where
    it takes one in.  The name of a data type has no values until it is elaborated,
    so nothing is said of a variable beneath one. -/
def Ty.only (k : Nat) (pos : Bool) : Ty → Bool
  | .unit => true
  | .str _ => true
  | .tvar j => j != k || pos
  | .arr a _ b => Ty.only k (!pos) a && Ty.only k pos b
  | .data .. => false
  | .tapp .. => false

/-- What the values of two environments of a type must be to each other for a value
    of the type at the first to be one at the second. -/
def Carries (ρ₁ ρ₂ : TEnv) (t : Ty) : Prop :=
  ∀ k, (∀ v, ρ₁ k v ↔ ρ₂ k v) ∨
    (Ty.only k false t = true ∧ ∀ v, ρ₂ k v → ρ₁ k v) ∨
    (Ty.only k true t = true ∧ ∀ v, ρ₁ k v → ρ₂ k v) ∨
    (Ty.only k false t = true ∧ Ty.only k true t = true)

theorem Carries.param {ρ₁ ρ₂ : TEnv} {a b : Ty} {r : Row} (h : Carries ρ₁ ρ₂ (.arr a r b)) :
    Carries ρ₂ ρ₁ a := by
  intro k
  rcases h k with h | ⟨ho, hs⟩ | ⟨ho, hs⟩ | ⟨hi, ho⟩
  · exact Or.inl fun v => (h v).symm
  · simp only [Ty.only, Bool.and_eq_true] at ho
    exact Or.inr (Or.inr (Or.inl ⟨ho.1, hs⟩))
  · simp only [Ty.only, Bool.and_eq_true] at ho
    exact Or.inr (Or.inl ⟨ho.1, hs⟩)
  · simp only [Ty.only, Bool.and_eq_true] at hi ho
    exact Or.inr (Or.inr (Or.inr ⟨ho.1, hi.1⟩))

theorem Carries.result {ρ₁ ρ₂ : TEnv} {a b : Ty} {r : Row} (h : Carries ρ₁ ρ₂ (.arr a r b)) :
    Carries ρ₁ ρ₂ b := by
  intro k
  rcases h k with h | ⟨ho, hs⟩ | ⟨ho, hs⟩ | ⟨hi, ho⟩
  · exact Or.inl h
  · simp only [Ty.only, Bool.and_eq_true] at ho
    exact Or.inr (Or.inl ⟨ho.2, hs⟩)
  · simp only [Ty.only, Bool.and_eq_true] at ho
    exact Or.inr (Or.inr (Or.inl ⟨ho.2, hs⟩))
  · simp only [Ty.only, Bool.and_eq_true] at hi ho
    exact Or.inr (Or.inr (Or.inr ⟨hi.2, ho.2⟩))

theorem Carries.sound (P : List FunDef) (δ : Nat → Auth) (η : Nat → CRow) :
    ∀ (t : Ty) (ρ₁ ρ₂ : TEnv), Carries ρ₁ ρ₂ t → ∀ v, V P δ η ρ₁ t v → V P δ η ρ₂ t v := by
  intro t
  induction t with
  | unit => intro _ _ _ v hv; exact hv
  | str q => intro _ _ _ v hv; exact hv
  | arr a r b iha ihb =>
    intro ρ₁ ρ₂ h v hv arg harg n
    obtain ⟨htr, hres⟩ := hv arg (iha ρ₂ ρ₁ h.param arg harg) n
    exact ⟨htr, fun w hw => ihb ρ₁ ρ₂ h.result w (hres w hw)⟩
  | tvar k =>
    intro ρ₁ ρ₂ h v hv
    rcases h k with h | ⟨ho, _⟩ | ⟨_, hs⟩ | ⟨ho, _⟩
    · exact (h v).mp hv
    · simp [Ty.only] at ho
    · exact hs v hv
    · simp [Ty.only] at ho
  | data d as rs => intro _ _ _ v hv; exact hv.elim
  | tapp f a _ _ => intro _ _ _ v hv; exact hv.elim

/-- Whether evidence built at the type `h` of a parameter serves a goal at `g`, the
    parameter being the variable `k` of the methods' types. -/
def servesAt (B : List Bound) (methods : List Ty) (k : Nat) (h g : Ty) : Bool :=
  h == g || (methods.all (Ty.only k false) && Ty.sub B g h) ||
    (methods.all (Ty.only k true) && Ty.sub B h g) ||
    (methods.all (Ty.only k false) && methods.all (Ty.only k true))

/-- The rule, every parameter judged by itself. -/
def serves (B : List Bound) (methods heads goals : List Ty) : Bool :=
  heads.length == goals.length &&
    (List.range heads.length).all fun k =>
      servesAt B methods k (heads.getD k .unit) (goals.getD k .unit)

/-- Evidence at the heads is evidence at the goal: where the rule holds, a value
    that is a method at the heads is that method at the goal. -/
theorem evidence_serves (P : List FunDef) {B : List Bound} {methods heads goals : List Ty}
    (hs : serves B methods heads goals = true) {δ : Nat → Auth} (hδ : Bounded B δ)
    (η : Nat → CRow) (ρ : TEnv) (σa : List ATm) (σr : List Row) {m : Ty} (hm : m ∈ methods)
    (v : Val) (hv : V P δ η ρ (m.subst σa σr heads) v) : V P δ η ρ (m.subst σa σr goals) v := by
  rw [V_subst] at hv ⊢
  refine Carries.sound P _ _ m _ _ ?_ v hv
  simp only [serves, Bool.and_eq_true, beq_iff_eq, List.all_eq_true, List.mem_range] at hs
  obtain ⟨hlen, hall⟩ := hs
  intro k
  by_cases hk : k < heads.length
  · have hk' : k < goals.length := hlen ▸ hk
    have h := hall k hk
    simp only [servesAt, List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hk,
      List.getElem?_eq_getElem hk', Option.getD_some, Bool.or_eq_true, Bool.and_eq_true,
      beq_iff_eq, List.all_eq_true] at h ⊢
    rcases h with ((h | ⟨ho, h⟩) | ⟨ho, h⟩) | ⟨hi, ho⟩
    · exact Or.inl fun w => by rw [h]
    · exact Or.inr (Or.inl ⟨ho m hm, fun w hw => Ty.sub_sound P hδ η ρ h w hw⟩)
    · exact Or.inr (Or.inr (Or.inl ⟨ho m hm, fun w hw => Ty.sub_sound P hδ η ρ h w hw⟩))
    · exact Or.inr (Or.inr (Or.inr ⟨hi m hm, ho m hm⟩))
  · have hk' : ¬ k < goals.length := hlen ▸ hk
    refine Or.inl fun w => ?_
    show V P δ η ρ _ w ↔ V P δ η ρ _ w
    rw [List.getElem?_eq_none (Nat.le_of_not_lt hk), List.getElem?_eq_none (Nat.le_of_not_lt hk')]

/-- The rule without the sign is not sound: an instance at `String` of an interface
    whose method gives its parameter back does not serve a goal at a narrower text
    (MedakaLang/medaka#5318). -/
theorem returned_not_served :
    ∃ (m h g : Ty) (v : Val), Ty.sub [] g h = true ∧
      (∀ δ η ρ, V [] δ η ρ (m.subst [] [] [h]) v) ∧
      ∀ δ η ρ, ¬ V [] δ η ρ (m.subst [] [] [g]) v := by
  refine ⟨.arr (.tvar 0) Row.empty (.tvar 0), .str ATm.top, .str (.lit [.exact ['a']]),
    .clo [] (.lit ['b']), by decide, ?_, ?_⟩
  · intro δ η ρ arg _ n
    cases n with
    | zero => simp [apply, eval]
    | succ n =>
      refine ⟨by simp [apply, eval], fun w hw => ?_⟩
      simp only [apply, eval, Res.ok.injEq] at hw
      subst hw
      exact ⟨['b'], rfl, Auth.top_den ['b']⟩
  · intro δ η ρ hv
    have harg : V [] δ η ρ ((Ty.tvar 0).subst [] [] [.str (.lit [.exact ['a']])]) (.str ['a']) :=
      ⟨['a'], rfl, .exact ['a'], by simp [ATm.eval], by simp [Pat.den]⟩
    obtain ⟨s, hs, hd⟩ := (hv (.str ['a']) harg 1).2 (.str ['b']) rfl
    cases hs
    simp [ATm.eval, Auth.den, Pat.den] at hd

/-- An interface as its evidence has it: the types of its methods, over its
    parameters first and then variables of their own, and its superinterfaces, each
    by its place among the interfaces declared before and the parameters it is at. -/
structure IfaceSig where
  arity : Nat
  methods : List Ty
  supers : List (Nat × List Nat) := []

/-- A type with its type variables renamed. -/
def Ty.rename (f : Nat → Nat) : Ty → Ty
  | .arr a r b => .arr (a.rename f) r (b.rename f)
  | .tvar k => .tvar (f k)
  | .tapp g a => .tapp (g.rename f) (a.rename f)
  | t => t

/-- The methods in the evidence of each interface: its own, and those in the evidence
    of its superinterfaces, at the parameters it gives them. -/
def IfaceSig.flat (is : List IfaceSig) : List (List Ty) :=
  is.foldl (fun done i =>
    done ++ [i.methods ++ i.supers.flatMap fun (s, ps) =>
      (done.getD s []).map (Ty.rename fun k => (ps[k]?).getD (k + i.arity))]) []

end EffectCore
