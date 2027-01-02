/-
  Effect Core, the run-time file bound.  Two theorems on it.

  `program_sound`: in a program the checker accepts, every request is one the row
  admits, and its text is one every frame in force admits.  Of a path pattern
  that says how the path is spelled (`Pat.den`), not where it leads: the end of
  `"data/" ++ name` is seen by the run alone, and a frame refuses it where a `..`
  in `name` leads out.  What the run refuses of a checked program, and where what
  it carries out leads, is in `EffectCore/Frames/Refusal.lean`.

  `call_frames_in_force`: while a callee runs, at any depth, the frame of the
  call (and of its owner, where the call carries one) is among the frames of
  every request.  This one needs no typing: it is what the runtime must do.
-/
import EffectCore.Frames.Lang
namespace EffectCore.Frames
open EffectCore

/-- The frames in force are no narrower than the row: each admits every text the row admits. -/
def Wide (fs : List Auth) (c : CRow) : Prop :=
  ∀ F, F ∈ fs → ∀ p, c.admits (.read p) → F.den p

/-- Every request of the trace is one the row admits and every frame in force at it admits. -/
def Good (c : CRow) (tr : List Ev) : Prop := ∀ ev, ev ∈ tr → c.admits ev.base ∧ ev.framesOK

theorem Wide.mono {fs : List Auth} {c c' : CRow} (h : ∀ ev, c'.admits ev → c.admits ev)
    (hw : Wide fs c) : Wide fs c' := fun F hF p hp => hw F hF p (h _ hp)

theorem Good.mono {c c' : CRow} {tr : List Ev} (h : ∀ ev, c.admits ev → c'.admits ev)
    (hg : Good c tr) : Good c' tr := fun ev hev => ⟨h _ (hg ev hev).1, (hg ev hev).2⟩

theorem Good.nil (c : CRow) : Good c [] := by
  intro ev hev
  simp at hev

theorem Good.append {c : CRow} {t1 t2 : List Ev} (h1 : Good c t1) (h2 : Good c t2) :
    Good c (t1 ++ t2) := by
  intro ev hev
  rcases List.mem_append.mp hev with h | h
  · exact h1 ev h
  · exact h2 ev h

theorem joinL (δ : Nat → Auth) (η : Nat → CRow) (r s : Row) (ev : EffectCore.Ev)
    (h : (r.eval δ η).admits ev) : ((r.join s).eval δ η).admits ev :=
  (Row.join_admits δ η r s ev).mpr (Or.inl h)

theorem joinR (δ : Nat → Auth) (η : Nat → CRow) (r s : Row) (ev : EffectCore.Ev)
    (h : (s.eval δ η).admits ev) : ((r.join s).eval δ η).admits ev :=
  (Row.join_admits δ η r s ev).mpr (Or.inr h)

/-- The values of a type.  A function's values are those every call of which, under
    frames no narrower than its row, asks only for what the row admits and for texts
    every frame admits (`Ev.framesOK`), and gives a value of the result type.
    This language has no use of a function at a type, so a type variable has no
    value here: a caller can pass nothing of a concrete type where one stands, and
    nothing is proved of a generic function used at a concrete type. -/
def V (P : List FunDef) (δ : Nat → Auth) (η : Nat → CRow) : Ty → Val → Prop
  | .unit, v => v = .unit
  | .str q, v => ∃ s, v = .str s ∧ (q.eval δ).den s
  | .arr a r b, v => ∀ arg, V P δ η a arg → ∀ n fs, Wide fs (r.eval δ η) →
      Good (r.eval δ η) (apply P n fs v arg).2 ∧
      (∀ w, (apply P n fs v arg).1 = .ok w → V P δ η b w)
  | .tvar _, _ => False
  | .data .., _ => False
  | .tapp .., _ => False

theorem subP_sound (P : List FunDef) {B : List Auth} {δ : Nat → Auth} (hδ : Bounded B δ)
    (η : Nat → CRow) :
    ∀ (t1 t2 : Ty),
      (Ty.subP B true t1 t2 = true → ∀ v, V P δ η t1 v → V P δ η t2 v) ∧
      (Ty.subP B false t1 t2 = true → ∀ v, V P δ η t2 v → V P δ η t1 v) := by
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
        intro arg harg n fs hw
        have harg1 := (iha a2).2 ha arg harg
        obtain ⟨htr, hres⟩ := hv arg harg1 n fs
          (Wide.mono (fun ev => Row.le_sound hr hδ η ev) hw)
        exact ⟨Good.mono (fun ev => Row.le_sound hr hδ η ev) htr,
               fun w hw' => (ihb b2).1 hb w (hres w hw')⟩
      · intro h v hv
        simp only [Ty.subP, Bool.and_eq_true] at h
        obtain ⟨⟨ha, hr⟩, hb⟩ := h
        intro arg harg n fs hw
        have harg2 := (iha a2).1 ha arg harg
        obtain ⟨htr, hres⟩ := hv arg harg2 n fs
          (Wide.mono (fun ev => Row.le_sound hr hδ η ev) hw)
        exact ⟨Good.mono (fun ev => Row.le_sound hr hδ η ev) htr,
               fun w hw' => (ihb b2).2 hb w (hres w hw')⟩

  | tvar j =>
    intro t2
    cases t2 <;> simp [Ty.subP, V]
  | data d as rs =>
    intro t2
    cases t2 <;> simp [Ty.subP, V]
  | tapp f a _ _ =>
    intro t2
    cases t2 <;> simp [Ty.subP, V]

theorem sub_sound (P : List FunDef) {B : List Auth} {δ : Nat → Auth} (hδ : Bounded B δ)
    (η : Nat → CRow) {t1 t2 : Ty} (h : Ty.sub B t1 t2 = true) (v : Val)
    (hv : V P δ η t1 v) : V P δ η t2 v :=
  (subP_sound P hδ η t1 t2).1 h v hv

theorem meet_sound (P : List FunDef) {B : List Auth} {δ : Nat → Auth} (hδ : Bounded B δ)
    (η : Nat → CRow) {a1 a2 a : Ty} (h : Ty.meet B a1 a2 = some a) :
    (∀ v, V P δ η a v → V P δ η a1 v) ∧ (∀ v, V P δ η a v → V P δ η a2 v) := by
  unfold Ty.meet at h
  split at h
  · rename_i heq
    cases h
    subst heq
    exact ⟨fun v hv => hv, fun v hv => hv⟩
  · split at h
    · rename_i hs
      cases h
      exact ⟨fun v hv => hv, fun v hv => sub_sound P hδ η hs v hv⟩
    · split at h
      · rename_i hs
        cases h
        exact ⟨fun v hv => sub_sound P hδ η hs v hv, fun v hv => hv⟩
      · split at h
        · cases h
          exact ⟨fun v hv => by
                   obtain ⟨s, hs, hd⟩ := hv
                   exact ⟨s, hs, (ATm.inter_sound hd).1⟩,
                 fun v hv => by
                   obtain ⟨s, hs, hd⟩ := hv
                   exact ⟨s, hs, (ATm.inter_sound hd).2⟩⟩
        · cases h

theorem lub_sound (P : List FunDef) {B : List Auth} {δ : Nat → Auth} (hδ : Bounded B δ)
    (η : Nat → CRow) :
    ∀ (t1 t2 t : Ty), Ty.lub B t1 t2 = some t →
      (∀ v, V P δ η t1 v → V P δ η t v) ∧ (∀ v, V P δ η t2 v → V P δ η t v) := by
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
        obtain ⟨m1, m2⟩ := meet_sound P hδ η hm
        obtain ⟨h1, h2⟩ := ihb b2 b hb
        constructor
        · intro v hv arg harg n fs hw
          obtain ⟨htr, hres⟩ := hv arg (m1 arg harg) n fs
            (Wide.mono (fun ev => joinL δ η r1 r2 ev) hw)
          exact ⟨Good.mono (fun ev => joinL δ η r1 r2 ev) htr, fun w hw' => h1 w (hres w hw')⟩
        · intro v hv arg harg n fs hw
          obtain ⟨htr, hres⟩ := hv arg (m2 arg harg) n fs
            (Wide.mono (fun ev => joinR δ η r1 r2 ev) hw)
          exact ⟨Good.mono (fun ev => joinR δ η r1 r2 ev) htr, fun w hw' => h2 w (hres w hw')⟩
      · cases h

  | tvar j =>
    intro t2 t h
    cases t2 with
    | tvar k =>
      simp only [Ty.lub] at h
      split at h
      · cases h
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

theorem V_subst (P : List FunDef) (σa : List ATm) (σr : List Row) (δ : Nat → Auth)
    (η : Nat → CRow) :
    ∀ (t : Ty) (v : Val),
      V P δ η (t.subst σa σr []) v ↔
        V P (fun k => (σa.getD k ATm.bot).eval δ) (fun k => (σr.getD k Row.empty).eval δ η) t v := by
  intro t
  induction t with
  | unit => intro v; simp [Ty.subst, V]
  | str q => intro v; simp only [Ty.subst, V, ATm.subst_eval]
  | arr a r b iha ihb =>
    intro v
    simp only [Ty.subst, V]
    constructor
    · intro h arg harg n fs hw
      obtain ⟨htr, hres⟩ := h arg ((iha arg).mpr harg) n fs
        (Wide.mono (fun ev => (Row.subst_admits σa σr δ η r ev).mp) hw)
      exact ⟨Good.mono (fun ev => (Row.subst_admits σa σr δ η r ev).mp) htr,
             fun w hw' => (ihb w).mp (hres w hw')⟩
    · intro h arg harg n fs hw
      obtain ⟨htr, hres⟩ := h arg ((iha arg).mp harg) n fs
        (Wide.mono (fun ev => (Row.subst_admits σa σr δ η r ev).mpr) hw)
      exact ⟨Good.mono (fun ev => (Row.subst_admits σa σr δ η r ev).mpr) htr,
             fun w hw' => (ihb w).mpr (hres w hw')⟩
-- What a function value carries is what the use wrote.
  | tvar k => intro v; simp [Ty.subst, V]
  | data d as rs => intro v; simp [Ty.subst, V]
  | tapp f a _ _ => intro v; simp [Ty.subst, V]

theorem getD_map {α β : Type} (f : α → β) (d : α) :
    ∀ (l : List α) (k : Nat), (l.map f).getD k (f d) = f (l.getD k d)
  | [], k => by simp
  | x :: xs, 0 => by simp
  | x :: xs, k + 1 => by simp

theorem val_map (as : List ATm) (δ : Nat → Auth) :
    val (as.map (fun a => a.eval δ)) = fun k => (as.getD k ATm.bot).eval δ := by
  funext k
  exact getD_map (fun a => a.eval δ) ATm.bot as k

theorem valr_map (rs : List Row) (δ : Nat → Auth) (η : Nat → CRow) :
    valr (rs.map (fun r => r.eval δ η)) = fun k => (rs.getD k Row.empty).eval δ η := by
  funext k
  exact getD_map (fun r => r.eval δ η) Row.empty rs k

-- The run.

theorem eval_zero (P : List FunDef) (dl : List Auth) (el : List CRow) (fs : List Auth)
    (env : List Val) (e : Tm) : eval P 0 dl el fs env e = (.timeout, []) := by
  cases e <;> rfl

theorem elim {c : CRow} {Q : Val → Prop} {x : Res × List Ev} {res : Res} {tr : List Ev}
    (h : Good c x.2 ∧ ∀ w, x.1 = .ok w → Q w) (heq : x = (res, tr)) :
    Good c tr ∧ ∀ w, res = .ok w → Q w := by
  subst heq
  exact h

theorem eval_app (P : List FunDef) (n : Nat) (dl : List Auth) (el : List CRow) (fs : List Auth)
    (env : List Val) (r : Row) (own : Option ATm) (f a : Tm) :
    eval P (n + 1) dl el fs env (.app r own f a) =
      match eval P n dl el fs env f with
      | (.ok vf, t1) =>
        match eval P n dl el fs env a with
        | (.ok va, t2) =>
          ((apply P n (push (val dl) own (r.eval (val dl) (valr el)).fr fs) vf va).1,
           t1 ++ t2 ++ (apply P n (push (val dl) own (r.eval (val dl) (valr el)).fr fs) vf va).2)
        | (res, t2) => (res, t1 ++ t2)
      | (res, t1) => (res, t1) := by
  simp only [eval]
  rcases eval P n dl el fs env f with ⟨rf, t1⟩
  cases rf with
  | ok vf =>
    rcases eval P n dl el fs env a with ⟨ra, t2⟩
    cases ra with
    | ok va =>
      cases vf with
      | unit => simp [apply]
      | str s => simp [apply]
      | clo dl' el' env' b => simp [apply]
      | fclo g dl' el' =>
        simp only [apply]
        cases P[g]? <;> simp
    | timeout => rfl
    | stuck => rfl
  | timeout => rfl
  | stuck => rfl

/-- Every frame a site adds admits each text the site's row admits. -/
theorem push_den {B : List Auth} {δ : Nat → Auth} (hδ : Bounded B δ) {own : Option ATm} {r : Row}
    (hown : ownOk B own r = true) (η : Nat → CRow) {F : Auth} {fs : List Auth} {p : Str}
    (hp : (r.eval δ η).admits (.read p)) (hF : F.den p) (hfs : ∀ G, G ∈ fs → G.den p) :
    ∀ G, G ∈ push δ own F fs → G.den p := by
  intro G hG
  cases own with
  | none =>
    simp only [push, List.mem_cons] at hG
    rcases hG with rfl | hG
    · exact hF
    · exact hfs G hG
  | some o =>
    simp only [push, List.mem_cons] at hG
    simp only [ownOk, Bool.and_eq_true, List.isEmpty_iff] at hown
    obtain ⟨htail, hle⟩ := hown
    rcases hG with rfl | rfl | hG
    · exact hF
    · rw [Row.eval_admits_read] at hp
      rcases hp with h | ⟨k, hk, _⟩
      · exact ATm.le_sound hle hδ p h
      · rw [htail] at hk
        simp at hk
    · exact hfs G hG

inductive EnvOK (P : List FunDef) (δ : Nat → Auth) (η : Nat → CRow) : List Ty → List Val → Prop where
  | nil : EnvOK P δ η [] []
  | cons {t v Γ env} : V P δ η t v → EnvOK P δ η Γ env → EnvOK P δ η (t :: Γ) (v :: env)

theorem EnvOK.lookup {P : List FunDef} {δ : Nat → Auth} {η : Nat → CRow} :
    ∀ {Γ : List Ty} {env : List Val}, EnvOK P δ η Γ env →
      ∀ {i : Nat} {t : Ty}, Γ[i]? = some t → ∃ v, env[i]? = some v ∧ V P δ η t v := by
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

/-- The functions in `S` are in the program at the same places and mean what they declare,
    whatever their variables are given. -/
def SigOK (P S : List FunDef) : Prop :=
  ∀ f fd, S[f]? = some fd →
    P[f]? = some fd ∧
      ∀ (dl : List Auth) (el : List CRow), Bounded fd.bounds (val dl) →
        V P (val dl) (valr el) (.arr fd.param fd.row fd.res) (.fclo f dl el)

theorem fundamental {P S : List FunDef} (hS : SigOK P S) {B : List Auth} {Γ : List Ty} {e : Tm}
    {t : Ty} {r : Row} (h : HasTy S B Γ e t r) :
    ∀ (dl : List Auth) (el : List CRow), Bounded B (val dl) →
      ∀ env, EnvOK P (val dl) (valr el) Γ env →
        ∀ n fs, Wide fs (r.eval (val dl) (valr el)) →
          Good (r.eval (val dl) (valr el)) (eval P n dl el fs env e).2 ∧
          (∀ w, (eval P n dl el fs env e).1 = .ok w → V P (val dl) (valr el) t w) := by
  induction h with
  | var hi =>
    intro dl el _ env henv n fs _
    obtain ⟨v, hv, hV⟩ := henv.lookup hi
    cases n with
    | zero => rw [eval_zero]; exact ⟨Good.nil _, by simp⟩
    | succ n =>
      simp only [eval, hv]
      exact ⟨Good.nil _, fun w hw => by cases hw; exact hV⟩
  | unit =>
    intro dl el _ env _ n fs _
    cases n with
    | zero => rw [eval_zero]; exact ⟨Good.nil _, by simp⟩
    | succ n =>
      simp only [eval]
      exact ⟨Good.nil _, fun w hw => by cases hw; rfl⟩
  | @lit Γ s =>
    intro dl el _ env _ n fs _
    cases n with
    | zero => rw [eval_zero]; exact ⟨Good.nil _, by simp⟩
    | succ n =>
      simp only [eval]
      refine ⟨Good.nil _, fun w hw => ?_⟩
      cases hw
      exact ⟨s, rfl, ⟨Pat.exact s, by simp [ATm.eval], rfl⟩⟩
  | @cat Γ a b qa qb ra rb _ _ iha ihb =>
    intro dl el hδ env henv n fs hw
    have hwa : Wide fs (ra.eval (val dl) (valr el)) :=
      Wide.mono (fun ev => joinL (val dl) (valr el) ra rb ev) hw
    have hwb : Wide fs (rb.eval (val dl) (valr el)) :=
      Wide.mono (fun ev => joinR (val dl) (valr el) ra rb ev) hw
    cases n with
    | zero => rw [eval_zero]; exact ⟨Good.nil _, by simp⟩
    | succ n =>
      simp only [eval]
      rcases hEa : eval P n dl el fs env a with ⟨resa, t1⟩
      obtain ⟨hta, hva⟩ := elim (iha dl el hδ env henv n fs hwa) hEa
      have hta' : Good ((ra.join rb).eval (val dl) (valr el)) t1 :=
        Good.mono (fun ev => joinL (val dl) (valr el) ra rb ev) hta
      cases resa with
      | timeout => exact ⟨hta', by simp⟩
      | stuck => exact ⟨hta', by simp⟩
      | ok va =>
        obtain ⟨x, rfl, hx⟩ := hva va rfl
        dsimp only
        rcases hEb : eval P n dl el fs env b with ⟨resb, t2⟩
        obtain ⟨htb, hvb⟩ := elim (ihb dl el hδ env henv n fs hwb) hEb
        have htb' : Good ((ra.join rb).eval (val dl) (valr el)) (t1 ++ t2) :=
          Good.append hta' (Good.mono (fun ev => joinR (val dl) (valr el) ra rb ev) htb)
        cases resb with
        | timeout => exact ⟨htb', by simp⟩
        | stuck => exact ⟨htb', by simp⟩
        | ok vb =>
          obtain ⟨y, rfl, hy⟩ := hvb vb rfl
          refine ⟨htb', fun w hw' => ?_⟩
          cases hw'
          exact ⟨_, rfl, ATm.cat_sound hδ hx hy⟩
  | @lam Γ t0 b tb rb _ ih =>
    intro dl el hδ env henv n fs _
    cases n with
    | zero => rw [eval_zero]; exact ⟨Good.nil _, by simp⟩
    | succ n =>
      simp only [eval]
      refine ⟨Good.nil _, fun w hw => ?_⟩
      cases hw
      intro arg harg m fs' hw'
      exact ih dl el hδ (arg :: env) (EnvOK.cons harg henv) m fs' hw'
  | @app Γ f a t1 r0 t2 r1 ta r2 own _ _ hsub hown ihf iha =>
    intro dl el hδ env henv n fs hw
    have hw1 : Wide fs (r1.eval (val dl) (valr el)) :=
      Wide.mono (fun ev h => joinL (val dl) (valr el) (r1.join r2) r0 ev
        (joinL (val dl) (valr el) r1 r2 ev h)) hw
    have hw2 : Wide fs (r2.eval (val dl) (valr el)) :=
      Wide.mono (fun ev h => joinL (val dl) (valr el) (r1.join r2) r0 ev
        (joinR (val dl) (valr el) r1 r2 ev h)) hw
    have hw0 : Wide fs (r0.eval (val dl) (valr el)) :=
      Wide.mono (fun ev => joinR (val dl) (valr el) (r1.join r2) r0 ev) hw
    cases n with
    | zero => rw [eval_zero]; exact ⟨Good.nil _, by simp⟩
    | succ n =>
      rw [eval_app]
      rcases hEf : eval P n dl el fs env f with ⟨resf, tr1⟩
      obtain ⟨htf, hvf⟩ := elim (ihf dl el hδ env henv n fs hw1) hEf
      have h1 : Good (((r1.join r2).join r0).eval (val dl) (valr el)) tr1 :=
        Good.mono (fun ev h => joinL (val dl) (valr el) (r1.join r2) r0 ev
          (joinL (val dl) (valr el) r1 r2 ev h)) htf
      cases resf with
      | timeout => exact ⟨h1, by simp⟩
      | stuck => exact ⟨h1, by simp⟩
      | ok vf =>
        dsimp only
        rcases hEa : eval P n dl el fs env a with ⟨resa, tr2⟩
        obtain ⟨hta, hva⟩ := elim (iha dl el hδ env henv n fs hw2) hEa
        have h2 : Good (((r1.join r2).join r0).eval (val dl) (valr el)) (tr1 ++ tr2) :=
          Good.append h1 (Good.mono (fun ev h => joinL (val dl) (valr el) (r1.join r2) r0 ev
            (joinR (val dl) (valr el) r1 r2 ev h)) hta)
        cases resa with
        | timeout => exact ⟨h2, by simp⟩
        | stuck => exact ⟨h2, by simp⟩
        | ok va =>
          dsimp only
          have harg : V P (val dl) (valr el) t1 va :=
            sub_sound P hδ (valr el) hsub va (hva va rfl)
          have hwp : Wide (push (val dl) own (r0.eval (val dl) (valr el)).fr fs)
              (r0.eval (val dl) (valr el)) := by
            intro G hG p hp
            exact push_den (F := (r0.eval (val dl) (valr el)).fr) hδ hown (valr el) hp hp
              (fun G' hG' => hw0 G' hG' p hp) G hG
          obtain ⟨htr, hres⟩ := hvf vf rfl va harg n _ hwp
          exact ⟨Good.append h2
            (Good.mono (fun ev => joinR (val dl) (valr el) (r1.join r2) r0 ev) htr), hres⟩
  | @letE Γ a b ta ra tb rb _ _ iha ihb =>
    intro dl el hδ env henv n fs hw
    have hwa : Wide fs (ra.eval (val dl) (valr el)) :=
      Wide.mono (fun ev => joinL (val dl) (valr el) ra rb ev) hw
    have hwb : Wide fs (rb.eval (val dl) (valr el)) :=
      Wide.mono (fun ev => joinR (val dl) (valr el) ra rb ev) hw
    cases n with
    | zero => rw [eval_zero]; exact ⟨Good.nil _, by simp⟩
    | succ n =>
      simp only [eval]
      rcases hEa : eval P n dl el fs env a with ⟨resa, t1⟩
      obtain ⟨hta, hva⟩ := elim (iha dl el hδ env henv n fs hwa) hEa
      have hta' : Good ((ra.join rb).eval (val dl) (valr el)) t1 :=
        Good.mono (fun ev => joinL (val dl) (valr el) ra rb ev) hta
      cases resa with
      | timeout => exact ⟨hta', by simp⟩
      | stuck => exact ⟨hta', by simp⟩
      | ok va =>
        dsimp only
        rcases hEb : eval P n dl el fs (va :: env) b with ⟨resb, t2⟩
        obtain ⟨htb, hvb⟩ :=
          elim (ihb dl el hδ (va :: env) (EnvOK.cons (hva va rfl) henv) n fs hwb) hEb
        exact ⟨Good.append hta' (Good.mono (fun ev => joinR (val dl) (valr el) ra rb ev) htb), hvb⟩
  | @ite Γ c a b qc rc ta ra tb rb t _ _ _ hlub ihc iha ihb =>
    intro dl el hδ env henv n fs hw
    obtain ⟨hl1, hl2⟩ := lub_sound P hδ (valr el) ta tb t hlub
    have hwc : Wide fs (rc.eval (val dl) (valr el)) :=
      Wide.mono (fun ev h => joinL (val dl) (valr el) (rc.join ra) rb ev
        (joinL (val dl) (valr el) rc ra ev h)) hw
    have hwa : Wide fs (ra.eval (val dl) (valr el)) :=
      Wide.mono (fun ev h => joinL (val dl) (valr el) (rc.join ra) rb ev
        (joinR (val dl) (valr el) rc ra ev h)) hw
    have hwb : Wide fs (rb.eval (val dl) (valr el)) :=
      Wide.mono (fun ev => joinR (val dl) (valr el) (rc.join ra) rb ev) hw
    cases n with
    | zero => rw [eval_zero]; exact ⟨Good.nil _, by simp⟩
    | succ n =>
      simp only [eval]
      rcases hEc : eval P n dl el fs env c with ⟨resc, t1⟩
      obtain ⟨htc, hvc⟩ := elim (ihc dl el hδ env henv n fs hwc) hEc
      have htc' : Good (((rc.join ra).join rb).eval (val dl) (valr el)) t1 :=
        Good.mono (fun ev h => joinL (val dl) (valr el) (rc.join ra) rb ev
          (joinL (val dl) (valr el) rc ra ev h)) htc
      cases resc with
      | timeout => exact ⟨htc', by simp⟩
      | stuck => exact ⟨htc', by simp⟩
      | ok vc =>
        obtain ⟨s, rfl, _⟩ := hvc vc rfl
        dsimp only
        by_cases hs : s = []
        · simp only [hs, ite_true]
          rcases hEa : eval P n dl el fs env a with ⟨resa, t2⟩
          obtain ⟨hta, hva⟩ := elim (iha dl el hδ env henv n fs hwa) hEa
          exact ⟨Good.append htc' (Good.mono (fun ev h => joinL (val dl) (valr el) (rc.join ra) rb ev
            (joinR (val dl) (valr el) rc ra ev h)) hta), fun w hw' => hl1 w (hva w hw')⟩
        · simp only [hs, ite_false]
          rcases hEb : eval P n dl el fs env b with ⟨resb, t2⟩
          obtain ⟨htb, hvb⟩ := elim (ihb dl el hδ env henv n fs hwb) hEb
          exact ⟨Good.append htc'
            (Good.mono (fun ev => joinR (val dl) (valr el) (rc.join ra) rb ev) htb),
            fun w hw' => hl2 w (hvb w hw')⟩
  | @fn Γ f fd as rs hfd hb =>
    intro dl el hδ env _ n fs _
    cases n with
    | zero => rw [eval_zero]; exact ⟨Good.nil _, by simp⟩
    | succ n =>
      simp only [eval]
      refine ⟨Good.nil _, fun w hw => ?_⟩
      cases hw
      have hB : Bounded fd.bounds (val (as.map (fun a => a.eval (val dl)))) := by
        rw [val_map]
        exact boundsOk_sound hδ as fd.bounds hb
      have hV := (hS f fd hfd).2 (as.map (fun a => a.eval (val dl)))
        (rs.map (fun r => r.eval (val dl) (valr el))) hB
      rw [val_map, valr_map] at hV
      exact (V_subst P as rs (val dl) (valr el) _ _).mpr hV
  | @read Γ a q r own _ hown ih =>
    intro dl el hδ env henv n fs hw
    have hwa : Wide fs (r.eval (val dl) (valr el)) :=
      Wide.mono (fun ev => joinL (val dl) (valr el) r ⟨q, false, []⟩ ev) hw
    cases n with
    | zero => rw [eval_zero]; exact ⟨Good.nil _, by simp⟩
    | succ n =>
      simp only [eval]
      rcases hEa : eval P n dl el fs env a with ⟨resa, t1⟩
      obtain ⟨hta, hva⟩ := elim (ih dl el hδ env henv n fs hwa) hEa
      have hta' : Good ((r.join ⟨q, false, []⟩).eval (val dl) (valr el)) t1 :=
        Good.mono (fun ev => joinL (val dl) (valr el) r ⟨q, false, []⟩ ev) hta
      cases resa with
      | timeout => exact ⟨hta', by simp⟩
      | stuck => exact ⟨hta', by simp⟩
      | ok va =>
        obtain ⟨p, rfl, hp⟩ := hva va rfl
        dsimp only
        have hq : ((⟨q, false, []⟩ : Row).eval (val dl) (valr el)).admits (.read p) :=
          (Row.eval_admits_read (val dl) (valr el) _ p).mpr (Or.inl hp)
        have hadm : ((r.join ⟨q, false, []⟩).eval (val dl) (valr el)).admits (.read p) :=
          joinR (val dl) (valr el) r ⟨q, false, []⟩ _ hq
        refine ⟨Good.append hta' ?_, fun w hw' => ?_⟩
        · intro ev hev
          simp only [List.mem_singleton] at hev
          subst hev
          exact ⟨hadm, push_den (F := q.eval (val dl)) hδ hown (valr el) hq hp
            (fun G hG => hw G hG p hadm)⟩
        · cases hw'
          exact ⟨[], rfl, Auth.top_den []⟩
  | @print Γ a q r _ ih =>
    intro dl el hδ env henv n fs hw
    have hwa : Wide fs (r.eval (val dl) (valr el)) :=
      Wide.mono (fun ev => joinL (val dl) (valr el) r ⟨ATm.bot, true, []⟩ ev) hw
    cases n with
    | zero => rw [eval_zero]; exact ⟨Good.nil _, by simp⟩
    | succ n =>
      simp only [eval]
      rcases hEa : eval P n dl el fs env a with ⟨resa, t1⟩
      obtain ⟨hta, hva⟩ := elim (ih dl el hδ env henv n fs hwa) hEa
      have hta' : Good ((r.join ⟨ATm.bot, true, []⟩).eval (val dl) (valr el)) t1 :=
        Good.mono (fun ev => joinL (val dl) (valr el) r ⟨ATm.bot, true, []⟩ ev) hta
      cases resa with
      | timeout => exact ⟨hta', by simp⟩
      | stuck => exact ⟨hta', by simp⟩
      | ok va =>
        obtain ⟨p, rfl, _⟩ := hva va rfl
        dsimp only
        refine ⟨Good.append hta' ?_, fun w hw' => ?_⟩
        · intro ev hev
          simp only [List.mem_singleton] at hev
          subst hev
          exact ⟨joinR (val dl) (valr el) r ⟨ATm.bot, true, []⟩ _
            ((Row.eval_admits_print (val dl) (valr el) _).mpr (Or.inl rfl)), trivial⟩
        · cases hw'
          rfl

-- Whole programs.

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
      intro dl el hδ arg harg n fs hw
      simp only [apply, hPf]
      simp only [checkFun] at hfd
      split at hfd
      · rename_i t r hinf
        simp only [Bool.and_eq_true] at hfd
        obtain ⟨hsub, hle⟩ := hfd
        have hE := fundamental hS (infer_sound hinf) dl el hδ [arg]
          (EnvOK.cons harg EnvOK.nil) n fs
          (Wide.mono (fun ev => Row.le_sound hle hδ (valr el) ev) hw)
        exact ⟨Good.mono (fun ev => Row.le_sound hle hδ (valr el) ev) hE.1,
               fun w hw' => sub_sound _ hδ (valr el) hsub w (hE.2 w hw')⟩
      · cases hfd

theorem checkProg_sound {P : List FunDef} (h : checkProg P = true) : SigOK P P := by
  have := checkFuns_sound P [] h (by intro f fd hf; simp at hf)
  simpa using this

/-- If every function of the program checks and `main` checks at row `r`, then at every
    fuel every request in the trace of `main` is one `r` admits, and its text is one
    every frame in force at it admits. -/
theorem program_sound {P : List FunDef} {main : Tm} {t : Ty} {r : Row}
    (hP : checkProg P = true) (hm : infer P [] [] main = some (t, r))
    (n : Nat) (ev : Ev) (hev : ev ∈ (eval P n [] [] [] [] main).2) :
    (r.eval (val []) (valr [])).admits ev.base ∧ ev.framesOK := by
  have hB : Bounded [] (val []) := by intro k b hb; simp at hb
  have hW : Wide [] (r.eval (val []) (valr [])) := by intro F hF; simp at hF
  exact (fundamental (checkProg_sound hP) (infer_sound hm) [] [] hB [] EnvOK.nil n [] hW).1 ev hev

-- The frames in force only grow inward.  No typing is involved.

/-- Every request of the trace was made with `fs` still in force. -/
def Under (fs : List Auth) (tr : List Ev) : Prop := ∀ p fs', Ev.read p fs' ∈ tr → fs <:+ fs'

theorem Under.nil (fs : List Auth) : Under fs [] := by
  intro p fs' h
  simp at h

theorem Under.append {fs : List Auth} {t1 t2 : List Ev} (h1 : Under fs t1) (h2 : Under fs t2) :
    Under fs (t1 ++ t2) := by
  intro p fs' h
  rcases List.mem_append.mp h with h | h
  · exact h1 p fs' h
  · exact h2 p fs' h

theorem Under.weaken {fs fs1 : List Auth} {tr : List Ev} (hs : fs <:+ fs1) (h : Under fs1 tr) :
    Under fs tr := fun p fs' hm => hs.trans (h p fs' hm)

theorem Under.of_eq {fs : List Auth} {x : Res × List Ev} {res : Res} {tr : List Ev}
    (h : Under fs x.2) (heq : x = (res, tr)) : Under fs tr := by
  subst heq
  exact h

theorem suffix_push (δ : Nat → Auth) (own : Option ATm) (F : Auth) (fs : List Auth) :
    fs <:+ push δ own F fs := by
  cases own with
  | none => exact List.suffix_cons F fs
  | some o => exact (List.suffix_cons _ fs).trans (List.suffix_cons F _)

theorem under_apply {P : List FunDef} {n : Nat}
    (ih : ∀ dl el fs env e, Under fs (eval P n dl el fs env e).2) (fs : List Auth) (vf va : Val) :
    Under fs (apply P n fs vf va).2 := by
  cases vf with
  | unit => exact Under.nil _
  | str s => exact Under.nil _
  | clo dl' el' env' b => exact ih dl' el' fs (va :: env') b
  | fclo g dl' el' =>
    simp only [apply]
    cases P[g]? with
    | none => exact Under.nil _
    | some fd => exact ih dl' el' fs [va] fd.body

theorem under_eval (P : List FunDef) :
    ∀ (n : Nat) (dl : List Auth) (el : List CRow) (fs : List Auth) (env : List Val) (e : Tm),
      Under fs (eval P n dl el fs env e).2 := by
  intro n
  induction n with
  | zero =>
    intro dl el fs env e
    rw [eval_zero]
    exact Under.nil _
  | succ n ih =>
    intro dl el fs env e
    cases e with
    | var i =>
      simp only [eval]
      cases env[i]? <;> exact Under.nil _
    | unit => exact Under.nil _
    | lit s => exact Under.nil _
    | lam t b => exact Under.nil _
    | fn f as rs => exact Under.nil _
    | cat a b =>
      simp only [eval]
      rcases hEa : eval P n dl el fs env a with ⟨resa, t1⟩
      have h1 := Under.of_eq (ih dl el fs env a) hEa
      rcases hEb : eval P n dl el fs env b with ⟨resb, t2⟩
      have h2 := Under.of_eq (ih dl el fs env b) hEb
      cases resa with
      | timeout => exact h1
      | stuck => exact h1
      | ok va =>
        cases va with
        | unit => exact h1
        | clo _ _ _ _ => exact h1
        | fclo _ _ _ => exact h1
        | str x =>
          cases resb with
          | timeout => exact h1.append h2
          | stuck => exact h1.append h2
          | ok vb => cases vb <;> exact h1.append h2
    | app r own f a =>
      rw [eval_app]
      rcases hEf : eval P n dl el fs env f with ⟨resf, t1⟩
      have h1 := Under.of_eq (ih dl el fs env f) hEf
      rcases hEa : eval P n dl el fs env a with ⟨resa, t2⟩
      have h2 := Under.of_eq (ih dl el fs env a) hEa
      cases resf with
      | timeout => exact h1
      | stuck => exact h1
      | ok vf =>
        cases resa with
        | timeout => exact h1.append h2
        | stuck => exact h1.append h2
        | ok va =>
          exact (h1.append h2).append
            (Under.weaken (suffix_push _ _ _ _) (under_apply ih _ vf va))
    | letE a b =>
      simp only [eval]
      rcases hEa : eval P n dl el fs env a with ⟨resa, t1⟩
      have h1 := Under.of_eq (ih dl el fs env a) hEa
      cases resa with
      | timeout => exact h1
      | stuck => exact h1
      | ok va =>
        dsimp only
        rcases hEb : eval P n dl el fs (va :: env) b with ⟨resb, t2⟩
        exact h1.append (Under.of_eq (ih dl el fs (va :: env) b) hEb)
    | ite c a b =>
      simp only [eval]
      rcases hEc : eval P n dl el fs env c with ⟨resc, t1⟩
      have h1 := Under.of_eq (ih dl el fs env c) hEc
      cases resc with
      | timeout => exact h1
      | stuck => exact h1
      | ok vc =>
        cases vc with
        | unit => exact h1
        | clo _ _ _ _ => exact h1
        | fclo _ _ _ => exact h1
        | str s =>
          dsimp only
          by_cases hs : s = []
          · simp only [hs, ite_true]
            rcases hEa : eval P n dl el fs env a with ⟨resa, t2⟩
            exact h1.append (Under.of_eq (ih dl el fs env a) hEa)
          · simp only [hs, ite_false]
            rcases hEb : eval P n dl el fs env b with ⟨resb, t2⟩
            exact h1.append (Under.of_eq (ih dl el fs env b) hEb)
    | read q own a =>
      simp only [eval]
      rcases hEa : eval P n dl el fs env a with ⟨resa, t1⟩
      have h1 := Under.of_eq (ih dl el fs env a) hEa
      cases resa with
      | timeout => exact h1
      | stuck => exact h1
      | ok va =>
        cases va with
        | unit => exact h1
        | clo _ _ _ _ => exact h1
        | fclo _ _ _ => exact h1
        | str p =>
          dsimp only
          refine h1.append ?_
          intro p' fs' hmem
          simp only [List.mem_singleton, Ev.read.injEq] at hmem
          obtain ⟨_, rfl⟩ := hmem
          exact suffix_push _ _ _ _
    | print a =>
      simp only [eval]
      rcases hEa : eval P n dl el fs env a with ⟨resa, t1⟩
      have h1 := Under.of_eq (ih dl el fs env a) hEa
      cases resa with
      | timeout => exact h1
      | stuck => exact h1
      | ok va =>
        cases va with
        | unit => exact h1
        | clo _ _ _ _ => exact h1
        | fclo _ _ _ => exact h1
        | str p =>
          dsimp only
          refine h1.append ?_
          intro p' fs' hmem
          simp at hmem

/-- While a callee runs, at any depth, the frame of the call, the frame of its owner where
    the call carries one, and every frame that was already in force are among the frames
    of each request. -/
theorem call_frames_in_force (P : List FunDef) (n : Nat) (δ : Nat → Auth) (own : Option ATm)
    (F : Auth) (fs : List Auth) (vf va : Val) (p : Str) (fs' : List Auth)
    (h : Ev.read p fs' ∈ (apply P n (push δ own F fs) vf va).2) :
    F ∈ fs' ∧ (∀ o, own = some o → o.eval δ ∈ fs') ∧ ∀ G, G ∈ fs → G ∈ fs' := by
  have hs := under_apply (fun dl el fs env e => under_eval P n dl el fs env e)
    (push δ own F fs) vf va p fs' h
  have hsub : ∀ G, G ∈ push δ own F fs → G ∈ fs' := fun G hG => hs.subset hG
  refine ⟨hsub F (by cases own <;> simp [push]), ?_,
    fun G hG => hsub G (by cases own <;> simp [push, hG])⟩
  intro o ho
  subst ho
  exact hsub _ (by simp [push])

end EffectCore.Frames
