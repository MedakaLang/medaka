/-
  Effect Core.  The theorem: a program the checker accepts asks its
  runtime only for what its row admits, at every point of every run.
-/
import EffectCore.Sem
namespace EffectCore

theorem eval_zero (P : List FunDef) (env : List Val) (e : Tm) :
    eval P 0 env e = (.timeout, []) := by
  cases e <;> rfl

theorem E_elim {P : List FunDef} {δ : Nat → Auth} {η : Nat → CRow} {ρ : TEnv} {t : Ty} {r : Row}
    {env : List Val} {e : Tm} (h : E P δ η ρ t r env e) {n : Nat} {res : Res} {tr : List Ev}
    (heq : eval P n env e = (res, tr)) :
    (∀ ev, ev ∈ tr → (r.eval δ η).admits ev) ∧ (∀ w, res = .ok w → V P δ η ρ t w) := by
  have := h n
  rw [heq] at this
  exact this

theorem eval_app (P : List FunDef) (n : Nat) (env : List Val) (f a : Tm) :
    eval P (n + 1) env (.app f a) =
      match eval P n env f with
      | (.ok vf, t1) =>
        match eval P n env a with
        | (.ok va, t2) => ((apply P n vf va).1, t1 ++ t2 ++ (apply P n vf va).2)
        | (r, t2) => (r, t1 ++ t2)
      | (r, t1) => (r, t1) := by
  simp only [eval]
  rcases eval P n env f with ⟨rf, t1⟩
  cases rf with
  | ok vf =>
    rcases eval P n env a with ⟨ra, t2⟩
    cases ra with
    | ok va =>
      cases vf with
      | unit => simp [apply]
      | str s => simp [apply]
      | clo env' b => simp [apply]
      | fclo g =>
        simp only [apply]
        cases P[g]? <;> simp
    | timeout => rfl
    | stuck => rfl
  | timeout => rfl
  | stuck => rfl

inductive EnvOK (P : List FunDef) (δ : Nat → Auth) (η : Nat → CRow) (ρ : TEnv) : List Ty → List Val → Prop where
  | nil : EnvOK P δ η ρ [] []
  | cons {t v Γ env} : V P δ η ρ t v → EnvOK P δ η ρ Γ env → EnvOK P δ η ρ (t :: Γ) (v :: env)

theorem EnvOK.lookup {P : List FunDef} {δ : Nat → Auth} {η : Nat → CRow} {ρ : TEnv} :
    ∀ {Γ : List Ty} {env : List Val}, EnvOK P δ η ρ Γ env →
      ∀ {i : Nat} {t : Ty}, Γ[i]? = some t → ∃ v, env[i]? = some v ∧ V P δ η ρ t v := by
  intro Γ env h
  induction h with
  | nil => intro i t hi; simp at hi
  | cons hv _ ih =>
    intro i t hi
    cases i with
    | zero =>
      simp at hi
      subst hi
      exact ⟨_, by simp, hv⟩
    | succ i =>
      simp at hi
      obtain ⟨v, hv', hV⟩ := ih hi
      exact ⟨v, by simpa using hv', hV⟩

/-- The functions in `S` are in the program at the same places and mean what they declare. -/
def SigOK (P S : List FunDef) : Prop :=
  ∀ f fd, S[f]? = some fd →
    P[f]? = some fd ∧
      ∀ δ η ρ, Bounded fd.bounds δ → V P δ η ρ (.arr fd.param fd.row fd.res) (.fclo f)

theorem fundamental {P S : List FunDef} (hS : SigOK P S) {B : List Bound} {Γ : List Ty} {e : Tm}
    {t : Ty} {r : Row} (h : HasTy S B Γ e t r) :
    ∀ (δ : Nat → Auth) (η : Nat → CRow) (ρ : TEnv), Bounded B δ →
      ∀ env, EnvOK P δ η ρ Γ env → E P δ η ρ t r env e := by
  induction h with
  | var hi =>
    intro δ η ρ _ env henv n
    obtain ⟨v, hv, hV⟩ := henv.lookup hi
    cases n with
    | zero => rw [eval_zero]; exact ⟨by simp, by simp⟩
    | succ n =>
      simp only [eval, hv]
      exact ⟨by simp, fun w hw => by cases hw; exact hV⟩
  | unit =>
    intro δ η ρ _ env _ n
    cases n with
    | zero => rw [eval_zero]; exact ⟨by simp, by simp⟩
    | succ n =>
      simp only [eval]
      exact ⟨by simp, fun w hw => by cases hw; rfl⟩
  | @lit Γ s =>
    intro δ η ρ _ env _ n
    cases n with
    | zero => rw [eval_zero]; exact ⟨by simp, by simp⟩
    | succ n =>
      simp only [eval]
      refine ⟨by simp, fun w hw => ?_⟩
      cases hw
      exact ⟨s, rfl, ⟨Pat.exact s, by simp [ATm.eval], rfl⟩⟩
  | @cat Γ a b qa qb ra rb _ _ iha ihb =>
    intro δ η ρ hδ env henv n
    cases n with
    | zero => rw [eval_zero]; exact ⟨by simp, by simp⟩
    | succ n =>
      simp only [eval]
      rcases hEa : eval P n env a with ⟨resa, t1⟩
      obtain ⟨hta, hva⟩ := E_elim (iha δ η ρ hδ env henv) hEa
      have hta' : ∀ ev, ev ∈ t1 → ((ra.join rb).eval δ η).admits ev :=
        fun ev hev => (Row.join_admits δ η ra rb ev).mpr (Or.inl (hta ev hev))
      cases resa with
      | timeout => exact ⟨hta', by simp⟩
      | stuck => exact ⟨hta', by simp⟩
      | ok va =>
        obtain ⟨x, rfl, hx⟩ := hva va rfl
        dsimp only
        rcases hEb : eval P n env b with ⟨resb, t2⟩
        obtain ⟨htb, hvb⟩ := E_elim (ihb δ η ρ hδ env henv) hEb
        have htb' : ∀ ev, ev ∈ t1 ++ t2 → ((ra.join rb).eval δ η).admits ev := by
          intro ev hev
          rcases List.mem_append.mp hev with h | h
          · exact hta' ev h
          · exact (Row.join_admits δ η ra rb ev).mpr (Or.inr (htb ev h))
        cases resb with
        | timeout => exact ⟨htb', by simp⟩
        | stuck => exact ⟨htb', by simp⟩
        | ok vb =>
          obtain ⟨y, rfl, hy⟩ := hvb vb rfl
          refine ⟨htb', fun w hw => ?_⟩
          cases hw
          exact ⟨_, rfl, ATm.cat_sound hδ hx hy⟩
  | @lam Γ t0 b tb rb _ ih =>
    intro δ η ρ hδ env henv n
    cases n with
    | zero => rw [eval_zero]; exact ⟨by simp, by simp⟩
    | succ n =>
      simp only [eval]
      refine ⟨by simp, fun w hw => ?_⟩
      cases hw
      intro arg harg m
      exact ih δ η ρ hδ (arg :: env) (EnvOK.cons harg henv) m
  | @app Γ f a t1 r0 t2 r1 ta r2 _ _ hsub ihf iha =>
    intro δ η ρ hδ env henv n
    cases n with
    | zero => rw [eval_zero]; exact ⟨by simp, by simp⟩
    | succ n =>
      rw [eval_app]
      rcases hEf : eval P n env f with ⟨resf, tr1⟩
      obtain ⟨htf, hvf⟩ := E_elim (ihf δ η ρ hδ env henv) hEf
      have h1 : ∀ ev, ev ∈ tr1 → (((r1.join r2).join r0).eval δ η).admits ev := by
        intro ev hev
        exact (Row.join_admits δ η _ r0 ev).mpr
          (Or.inl ((Row.join_admits δ η r1 r2 ev).mpr (Or.inl (htf ev hev))))
      cases resf with
      | timeout => exact ⟨h1, by simp⟩
      | stuck => exact ⟨h1, by simp⟩
      | ok vf =>
        dsimp only
        rcases hEa : eval P n env a with ⟨resa, tr2⟩
        obtain ⟨hta, hva⟩ := E_elim (iha δ η ρ hδ env henv) hEa
        have h2 : ∀ ev, ev ∈ tr1 ++ tr2 → (((r1.join r2).join r0).eval δ η).admits ev := by
          intro ev hev
          rcases List.mem_append.mp hev with h | h
          · exact h1 ev h
          · exact (Row.join_admits δ η _ r0 ev).mpr
              (Or.inl ((Row.join_admits δ η r1 r2 ev).mpr (Or.inr (hta ev h))))
        cases resa with
        | timeout => exact ⟨h2, by simp⟩
        | stuck => exact ⟨h2, by simp⟩
        | ok va =>
          dsimp only
          have harg : V P δ η ρ t1 va := Ty.sub_sound P hδ η ρ hsub va (hva va rfl)
          obtain ⟨htr, hres⟩ := hvf vf rfl va harg n
          refine ⟨fun ev hev => ?_, hres⟩
          rcases List.mem_append.mp hev with h | h
          · exact h2 ev h
          · exact (Row.join_admits δ η _ r0 ev).mpr (Or.inr (htr ev h))
  | @letE Γ a b ta ra tb rb _ _ iha ihb =>
    intro δ η ρ hδ env henv n
    cases n with
    | zero => rw [eval_zero]; exact ⟨by simp, by simp⟩
    | succ n =>
      simp only [eval]
      rcases hEa : eval P n env a with ⟨resa, t1⟩
      obtain ⟨hta, hva⟩ := E_elim (iha δ η ρ hδ env henv) hEa
      have hta' : ∀ ev, ev ∈ t1 → ((ra.join rb).eval δ η).admits ev :=
        fun ev hev => (Row.join_admits δ η ra rb ev).mpr (Or.inl (hta ev hev))
      cases resa with
      | timeout => exact ⟨hta', by simp⟩
      | stuck => exact ⟨hta', by simp⟩
      | ok va =>
        dsimp only
        rcases hEb : eval P n (va :: env) b with ⟨resb, t2⟩
        obtain ⟨htb, hvb⟩ :=
          E_elim (ihb δ η ρ hδ (va :: env) (EnvOK.cons (hva va rfl) henv)) hEb
        refine ⟨fun ev hev => ?_, hvb⟩
        rcases List.mem_append.mp hev with h | h
        · exact hta' ev h
        · exact (Row.join_admits δ η ra rb ev).mpr (Or.inr (htb ev h))
  | @ite Γ c a b qc rc ta ra tb rb t _ _ _ hlub ihc iha ihb =>
    intro δ η ρ hδ env henv n
    obtain ⟨hl1, hl2⟩ := Ty.lub_sound P hδ η ρ ta tb t hlub
    cases n with
    | zero => rw [eval_zero]; exact ⟨by simp, by simp⟩
    | succ n =>
      simp only [eval]
      rcases hEc : eval P n env c with ⟨resc, t1⟩
      obtain ⟨htc, hvc⟩ := E_elim (ihc δ η ρ hδ env henv) hEc
      have htc' : ∀ ev, ev ∈ t1 → (((rc.join ra).join rb).eval δ η).admits ev := by
        intro ev hev
        exact (Row.join_admits δ η _ rb ev).mpr
          (Or.inl ((Row.join_admits δ η rc ra ev).mpr (Or.inl (htc ev hev))))
      cases resc with
      | timeout => exact ⟨htc', by simp⟩
      | stuck => exact ⟨htc', by simp⟩
      | ok vc =>
        obtain ⟨s, rfl, _⟩ := hvc vc rfl
        dsimp only
        by_cases hs : s = []
        · simp only [hs, ite_true]
          rcases hEa : eval P n env a with ⟨resa, t2⟩
          obtain ⟨hta, hva⟩ := E_elim (iha δ η ρ hδ env henv) hEa
          refine ⟨fun ev hev => ?_, fun w hw => hl1 w (hva w hw)⟩
          rcases List.mem_append.mp hev with h | h
          · exact htc' ev h
          · exact (Row.join_admits δ η _ rb ev).mpr
              (Or.inl ((Row.join_admits δ η rc ra ev).mpr (Or.inr (hta ev h))))
        · simp only [hs, ite_false]
          rcases hEb : eval P n env b with ⟨resb, t2⟩
          obtain ⟨htb, hvb⟩ := E_elim (ihb δ η ρ hδ env henv) hEb
          refine ⟨fun ev hev => ?_, fun w hw => hl2 w (hvb w hw)⟩
          rcases List.mem_append.mp hev with h | h
          · exact htc' ev h
          · exact (Row.join_admits δ η _ rb ev).mpr (Or.inr (htb ev h))
  | @fn Γ f fd as rs ts hfd hb =>
    intro δ η ρ hδ env _ n
    cases n with
    | zero => rw [eval_zero]; exact ⟨by simp, by simp⟩
    | succ n =>
      simp only [eval]
      refine ⟨by simp, fun w hw => ?_⟩
      cases hw
      exact (V_subst P as rs ts δ η ρ _ _).mpr
        ((hS f fd hfd).2 _ _ _ (boundsOk_sound hδ as fd.bounds hb))
  | @read Γ a q r _ ih =>
    intro δ η ρ hδ env henv n
    cases n with
    | zero => rw [eval_zero]; exact ⟨by simp, by simp⟩
    | succ n =>
      simp only [eval]
      rcases hEa : eval P n env a with ⟨resa, t1⟩
      obtain ⟨hta, hva⟩ := E_elim (ih δ η ρ hδ env henv) hEa
      have hta' : ∀ ev, ev ∈ t1 → ((r.join ⟨q, false, []⟩).eval δ η).admits ev :=
        fun ev hev => (Row.join_admits δ η r _ ev).mpr (Or.inl (hta ev hev))
      cases resa with
      | timeout => exact ⟨hta', by simp⟩
      | stuck => exact ⟨hta', by simp⟩
      | ok va =>
        obtain ⟨p, rfl, hp⟩ := hva va rfl
        dsimp only
        refine ⟨fun ev hev => ?_, fun w hw => ?_⟩
        · rcases List.mem_append.mp hev with h | h
          · exact hta' ev h
          · simp at h
            subst h
            exact (Row.join_admits δ η r _ _).mpr
              (Or.inr ((Row.eval_admits_read δ η _ p).mpr (Or.inl hp)))
        · cases hw
          exact ⟨[], rfl, Auth.top_den []⟩
  | @print Γ a q r _ ih =>
    intro δ η ρ hδ env henv n
    cases n with
    | zero => rw [eval_zero]; exact ⟨by simp, by simp⟩
    | succ n =>
      simp only [eval]
      rcases hEa : eval P n env a with ⟨resa, t1⟩
      obtain ⟨hta, hva⟩ := E_elim (ih δ η ρ hδ env henv) hEa
      have hta' : ∀ ev, ev ∈ t1 → ((r.join ⟨ATm.bot, true, []⟩).eval δ η).admits ev :=
        fun ev hev => (Row.join_admits δ η r _ ev).mpr (Or.inl (hta ev hev))
      cases resa with
      | timeout => exact ⟨hta', by simp⟩
      | stuck => exact ⟨hta', by simp⟩
      | ok va =>
        obtain ⟨p, rfl, _⟩ := hva va rfl
        dsimp only
        refine ⟨fun ev hev => ?_, fun w hw => ?_⟩
        · rcases List.mem_append.mp hev with h | h
          · exact hta' ev h
          · simp at h
            subst h
            exact (Row.join_admits δ η r _ _).mpr
              (Or.inr ((Row.eval_admits_print δ η _).mpr (Or.inl rfl)))
        · cases hw
          rfl

-- Whole programs.

/-- A function's body, checked against what the function declares, with the functions before it. -/
def checkFun (S : List FunDef) (fd : FunDef) : Bool :=
  match infer S fd.bounds [fd.param] fd.body with
  | some (t, r) => Ty.sub fd.bounds t fd.res && Row.le fd.bounds r fd.row
  | none => false

def checkFuns : List FunDef → List FunDef → Bool
  | _, [] => true
  | S, fd :: rest => checkFun S fd && checkFuns (S ++ [fd]) rest

def checkProg (P : List FunDef) : Bool := checkFuns [] P

theorem checkFuns_sound :
    ∀ (rest S : List FunDef), checkFuns S rest = true → SigOK (S ++ rest) S →
      SigOK (S ++ rest) (S ++ rest) := by
  intro rest
  induction rest with
  | nil => intro S _ hS; simpa using hS
  | cons fd rest ih =>
    intro S hc hS
    simp only [checkFuns, Bool.and_eq_true] at hc
    obtain ⟨hfd, hrest⟩ := hc
    have hP : S ++ fd :: rest = (S ++ [fd]) ++ rest := by simp
    rw [hP]
    apply ih (S ++ [fd]) hrest
    rw [← hP]
    intro f fd' hf
    by_cases hlt : f < S.length
    · have : S[f]? = some fd' := by
        rw [List.getElem?_append_left hlt] at hf
        exact hf
      exact hS f fd' this
    · have hfeq : f = S.length := by
        have hlen : f < (S ++ [fd]).length := by
          rcases List.getElem?_eq_some_iff.mp hf with ⟨h, _⟩
          exact h
        simp at hlen
        omega
      subst hfeq
      have hfd' : fd' = fd := by
        simp at hf
        exact hf.symm
      subst hfd'
      have hPf : (S ++ fd' :: rest)[S.length]? = some fd' := by simp
      refine ⟨hPf, ?_⟩
      intro δ η ρ hδ arg harg n
      simp only [apply, hPf]
      simp only [checkFun] at hfd
      split at hfd
      · rename_i t r hinf
        simp only [Bool.and_eq_true] at hfd
        obtain ⟨hsub, hle⟩ := hfd
        have hE := fundamental hS (infer_sound hinf) δ η ρ hδ [arg]
          (EnvOK.cons harg EnvOK.nil) n
        exact ⟨fun ev hev => Row.le_sound hle hδ η ev (hE.1 ev hev),
               fun w hw => Ty.sub_sound _ hδ η ρ hsub w (hE.2 w hw)⟩
      · cases hfd

theorem checkProg_sound {P : List FunDef} (h : checkProg P = true) : SigOK P P := by
  have := checkFuns_sound P [] h (by intro f fd hf; simp at hf)
  simpa using this

/-- The theorem.  If every function of the program checks and `main` checks at row `r`,
    then at every fuel, every request in the trace of `main` is one `r` admits. -/
theorem program_sound {P : List FunDef} {main : Tm} {t : Ty} {r : Row}
    (hP : checkProg P = true) (hm : infer P [] [] main = some (t, r))
    (δ : Nat → Auth) (η : Nat → CRow) (n : Nat) (ev : Ev)
    (hev : ev ∈ (eval P n [] main).2) : (r.eval δ η).admits ev := by
  have hB : Bounded [] δ := by intro k b hb; simp at hb
  exact (fundamental (checkProg_sound hP) (infer_sound hm) δ η (fun _ _ => False) hB [] EnvOK.nil n).1 ev hev

/-- The same for a row with no variable left: the trace is within the literal row. -/
theorem program_sound_closed {P : List FunDef} {main : Tm} {t : Ty} {a : Auth} {out : Bool}
    (hP : checkProg P = true) (hm : infer P [] [] main = some (t, ⟨.lit a, out, []⟩))
    (n : Nat) (ev : Ev) (hev : ev ∈ (eval P n [] main).2) :
    match ev with
    | .read p => a.den p
    | .print => out = true := by
  have h := program_sound hP hm (fun _ => []) (fun _ => ⟨[], false⟩) n ev hev
  cases ev with
  | read p =>
    rw [Row.eval_admits_read] at h
    simpa [ATm.eval] using h
  | print =>
    rw [Row.eval_admits_print] at h
    simpa using h

end EffectCore
