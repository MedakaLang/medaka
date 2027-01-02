/-
  Effect Core, the run-time file bound.

  A call runs inside the file elements of its callee's row (a "frame"); the
  runtime admits a request only if every frame in force admits it.  Rows with
  variables take what the variables stand for from the function value, which
  carries what its own variables were given at its use (the hidden grants).
  A site may also carry the enclosing function's written elements (`own`).
-/
import EffectCore.Sem
namespace EffectCore.Frames
open EffectCore

/-- A request, with the frames in force when it was made, innermost first. -/
inductive Ev where
  | read (p : Str) (fs : List Auth)
  | print
  deriving Repr

def Ev.base : Ev → EffectCore.Ev
  | .read p _ => .read p
  | .print => .print

/-- Every frame in force admits the request's text, by how it is spelled.  Whether the run
    carries the request out is `Ev.granted` (`EffectCore/Frames/Refusal.lean`). -/
def Ev.framesOK : Ev → Prop
  | .read p fs => ∀ F, F ∈ fs → Auth.den F p
  | .print => True

inductive Tm where
  | var (i : Nat)
  | unit
  | lit (s : Str)
  | cat (a b : Tm)
  | lam (t : Ty) (b : Tm)
  /-- `r`: the callee's row, as elaboration recorded it.  `own`: the enclosing
      function's written elements, where elaboration holds this call to them. -/
  | app (r : Row) (own : Option ATm) (f a : Tm)
  | letE (a b : Tm)
  | ite (c a b : Tm)
  | fn (f : Nat) (as : List ATm) (rs : List Row)
  /-- `q`: the authority of the path, the call's own element. -/
  | read (q : ATm) (own : Option ATm) (a : Tm)
  | print (a : Tm)
  deriving Repr

structure FunDef where
  bounds : List Bound
  param : Ty
  row : Row
  res : Ty
  body : Tm
  deriving Repr

/-- A function value carries what its variables stand for. -/
inductive Val where
  | unit
  | str (s : Str)
  | clo (dl : List Auth) (el : List CRow) (env : List Val) (b : Tm)
  | fclo (f : Nat) (dl : List Auth) (el : List CRow)

inductive Res where
  | ok (v : Val)
  | timeout
  | stuck

def val (dl : List Auth) : Nat → Auth := fun k => dl.getD k []
def valr (el : List CRow) : Nat → CRow := fun k => el.getD k ⟨[], false⟩

/-- The frames a site adds: its row's file elements, and the owner's when it carries them. -/
def push (δ : Nat → Auth) (own : Option ATm) (F : Auth) (fs : List Auth) : List Auth :=
  match own with
  | some o => F :: o.eval δ :: fs
  | none => F :: fs

def eval (P : List FunDef) : Nat → List Auth → List CRow → List Auth → List Val → Tm → Res × List Ev
  | 0, _, _, _, _, _ => (.timeout, [])
  | _ + 1, _, _, _, env, .var i =>
    match env[i]? with
    | some v => (.ok v, [])
    | none => (.stuck, [])
  | _ + 1, _, _, _, _, .unit => (.ok .unit, [])
  | _ + 1, _, _, _, _, .lit s => (.ok (.str s), [])
  | n + 1, dl, el, fs, env, .cat a b =>
    match eval P n dl el fs env a with
    | (.ok (.str x), t1) =>
      match eval P n dl el fs env b with
      | (.ok (.str y), t2) => (.ok (.str (x ++ y)), t1 ++ t2)
      | (.ok _, t2) => (.stuck, t1 ++ t2)
      | (r, t2) => (r, t1 ++ t2)
    | (.ok _, t1) => (.stuck, t1)
    | (r, t1) => (r, t1)
  | _ + 1, dl, el, _, env, .lam _ b => (.ok (.clo dl el env b), [])
  | n + 1, dl, el, fs, env, .app r own f a =>
    match eval P n dl el fs env f with
    | (.ok vf, t1) =>
      match eval P n dl el fs env a with
      | (.ok va, t2) =>
        let fs' := push (val dl) own (r.eval (val dl) (valr el)).fr fs
        match vf with
        | .clo dl' el' env' b =>
          let (res, t3) := eval P n dl' el' fs' (va :: env') b
          (res, t1 ++ t2 ++ t3)
        | .fclo g dl' el' =>
          match P[g]? with
          | some fd =>
            let (res, t3) := eval P n dl' el' fs' [va] fd.body
            (res, t1 ++ t2 ++ t3)
          | none => (.stuck, t1 ++ t2)
        | _ => (.stuck, t1 ++ t2)
      | (res, t2) => (res, t1 ++ t2)
    | (res, t1) => (res, t1)
  | n + 1, dl, el, fs, env, .letE a b =>
    match eval P n dl el fs env a with
    | (.ok va, t1) =>
      let (res, t2) := eval P n dl el fs (va :: env) b
      (res, t1 ++ t2)
    | (res, t1) => (res, t1)
  | n + 1, dl, el, fs, env, .ite c a b =>
    match eval P n dl el fs env c with
    | (.ok (.str s), t1) =>
      let (res, t2) := if s = [] then eval P n dl el fs env a else eval P n dl el fs env b
      (res, t1 ++ t2)
    | (.ok _, t1) => (.stuck, t1)
    | (res, t1) => (res, t1)
  | _ + 1, dl, el, _, _, .fn f as rs =>
    (.ok (.fclo f (as.map (fun a => a.eval (val dl))) (rs.map (fun r => r.eval (val dl) (valr el)))), [])
  | n + 1, dl, el, fs, env, .read q own a =>
    match eval P n dl el fs env a with
    | (.ok (.str p), t1) => (.ok (.str []), t1 ++ [.read p (push (val dl) own (q.eval (val dl)) fs)])
    | (.ok _, t1) => (.stuck, t1)
    | (res, t1) => (res, t1)
  | n + 1, dl, el, fs, env, .print a =>
    match eval P n dl el fs env a with
    | (.ok (.str _), t1) => (.ok .unit, t1 ++ [.print])
    | (.ok _, t1) => (.stuck, t1)
    | (res, t1) => (res, t1)

def apply (P : List FunDef) (n : Nat) (fs : List Auth) (vf va : Val) : Res × List Ev :=
  match vf with
  | .clo dl' el' env' b => eval P n dl' el' fs (va :: env') b
  | .fclo g dl' el' =>
    match P[g]? with
    | some fd => eval P n dl' el' fs [va] fd.body
    | none => (.stuck, [])
  | _ => (.stuck, [])

-- Typing: as in the first part, plus what the annotations must satisfy.

/-- An `own` annotation may be pushed only where the site's row lies within it, and
    only on a call whose row has no variable. -/
def ownOk (B : List Bound) (own : Option ATm) (r : Row) : Bool :=
  match own with
  | none => true
  | some o => r.tail.isEmpty && ATm.le B r.fr o

inductive HasTy (S : List FunDef) (B : List Bound) : List Ty → Tm → Ty → Row → Prop where
  | var {Γ i t} : Γ[i]? = some t → HasTy S B Γ (.var i) t Row.empty
  | unit {Γ} : HasTy S B Γ .unit .unit Row.empty
  | lit {Γ s} : HasTy S B Γ (.lit s) (.str (.lit [.exact s])) Row.empty
  | cat {Γ a b qa qb ra rb} :
      HasTy S B Γ a (.str qa) ra → HasTy S B Γ b (.str qb) rb →
      HasTy S B Γ (.cat a b) (.str (ATm.cat B qa qb)) (ra.join rb)
  | lam {Γ t b tb rb} :
      HasTy S B (t :: Γ) b tb rb → HasTy S B Γ (.lam t b) (.arr t rb tb) Row.empty
  | app {Γ f a t1 r0 t2 r1 ta r2 own} :
      HasTy S B Γ f (.arr t1 r0 t2) r1 → HasTy S B Γ a ta r2 → Ty.sub B ta t1 = true →
      ownOk B own r0 = true →
      HasTy S B Γ (.app r0 own f a) t2 ((r1.join r2).join r0)
  | letE {Γ a b ta ra tb rb} :
      HasTy S B Γ a ta ra → HasTy S B (ta :: Γ) b tb rb →
      HasTy S B Γ (.letE a b) tb (ra.join rb)
  | ite {Γ c a b qc rc ta ra tb rb t} :
      HasTy S B Γ c (.str qc) rc → HasTy S B Γ a ta ra → HasTy S B Γ b tb rb →
      Ty.lub B ta tb = some t →
      HasTy S B Γ (.ite c a b) t ((rc.join ra).join rb)
  | fn {Γ f fd as rs} :
      S[f]? = some fd → boundsOk B as fd.bounds = true →
      HasTy S B Γ (.fn f as rs) ((Ty.arr fd.param fd.row fd.res).subst as rs []) Row.empty
  | read {Γ a q r own} :
      HasTy S B Γ a (.str q) r → ownOk B own ⟨q, false, []⟩ = true →
      HasTy S B Γ (.read q own a) (.str ATm.top) (r.join ⟨q, false, []⟩)
  | print {Γ a q r} :
      HasTy S B Γ a (.str q) r →
      HasTy S B Γ (.print a) .unit (r.join ⟨ATm.bot, true, []⟩)

def infer (S : List FunDef) (B : List Bound) : List Ty → Tm → Option (Ty × Row)
  | Γ, .var i =>
    match Γ[i]? with
    | some t => some (t, Row.empty)
    | none => none
  | _, .unit => some (.unit, Row.empty)
  | _, .lit s => some (.str (.lit [.exact s]), Row.empty)
  | Γ, .cat a b =>
    match infer S B Γ a with
    | some (.str qa, ra) =>
      match infer S B Γ b with
      | some (.str qb, rb) => some (.str (ATm.cat B qa qb), ra.join rb)
      | _ => none
    | _ => none
  | Γ, .lam t b =>
    match infer S B (t :: Γ) b with
    | some (tb, rb) => some (.arr t rb tb, Row.empty)
    | none => none
  | Γ, .app r own f a =>
    match infer S B Γ f with
    | some (.arr t1 r0 t2, r1) =>
      match infer S B Γ a with
      | some (ta, r2) =>
        if Ty.sub B ta t1 = true ∧ r = r0 ∧ ownOk B own r0 = true then
          some (t2, (r1.join r2).join r0)
        else none
      | none => none
    | _ => none
  | Γ, .letE a b =>
    match infer S B Γ a with
    | some (ta, ra) =>
      match infer S B (ta :: Γ) b with
      | some (tb, rb) => some (tb, ra.join rb)
      | none => none
    | none => none
  | Γ, .ite c a b =>
    match infer S B Γ c with
    | some (.str _, rc) =>
      match infer S B Γ a with
      | some (ta, ra) =>
        match infer S B Γ b with
        | some (tb, rb) =>
          match Ty.lub B ta tb with
          | some t => some (t, (rc.join ra).join rb)
          | none => none
        | none => none
      | none => none
    | _ => none
  | _, .fn f as rs =>
    match S[f]? with
    | some fd =>
      if boundsOk B as fd.bounds = true then
        some ((Ty.arr fd.param fd.row fd.res).subst as rs [], Row.empty)
      else none
    | none => none
  | Γ, .read q own a =>
    match infer S B Γ a with
    | some (.str q', r) =>
      if q = q' ∧ ownOk B own ⟨q, false, []⟩ = true then
        some (.str ATm.top, r.join ⟨q, false, []⟩)
      else none
    | _ => none
  | Γ, .print a =>
    match infer S B Γ a with
    | some (.str _, r) => some (.unit, r.join ⟨ATm.bot, true, []⟩)
    | _ => none

theorem infer_sound {S : List FunDef} {B : List Bound} :
    ∀ {e : Tm} {Γ : List Ty} {t : Ty} {r : Row}, infer S B Γ e = some (t, r) → HasTy S B Γ e t r := by
  intro e
  induction e with
  | var i =>
    intro Γ t r h
    simp only [infer] at h
    split at h
    · rename_i t' ht
      cases h
      exact HasTy.var ht
    · cases h
  | unit => intro Γ t r h; simp only [infer] at h; cases h; exact HasTy.unit
  | lit s => intro Γ t r h; simp only [infer] at h; cases h; exact HasTy.lit
  | cat a b iha ihb =>
    intro Γ t r h
    simp only [infer] at h
    split at h
    · rename_i qa ra ha
      split at h
      · rename_i qb rb hb
        cases h
        exact HasTy.cat (iha ha) (ihb hb)
      · cases h
    · cases h
  | lam t0 b ih =>
    intro Γ t r h
    simp only [infer] at h
    split at h
    · rename_i tb rb hb
      cases h
      exact HasTy.lam (ih hb)
    · cases h
  | app r0 own f a ihf iha =>
    intro Γ t r h
    simp only [infer] at h
    split at h
    · rename_i t1 r0' t2 r1 hf
      split at h
      · rename_i ta r2 ha
        split at h
        · rename_i hs
          obtain ⟨hsub, hr, hown⟩ := hs
          cases h
          subst hr
          exact HasTy.app (ihf hf) (iha ha) hsub hown
        · cases h
      · cases h
    · cases h
  | letE a b iha ihb =>
    intro Γ t r h
    simp only [infer] at h
    split at h
    · rename_i ta ra ha
      split at h
      · rename_i tb rb hb
        cases h
        exact HasTy.letE (iha ha) (ihb hb)
      · cases h
    · cases h
  | ite c a b ihc iha ihb =>
    intro Γ t r h
    simp only [infer] at h
    split at h
    · rename_i qc rc hc
      split at h
      · rename_i ta ra ha
        split at h
        · rename_i tb rb hb
          split at h
          · rename_i t' hl
            cases h
            exact HasTy.ite (ihc hc) (iha ha) (ihb hb) hl
          · cases h
        · cases h
      · cases h
    · cases h
  | fn f as rs =>
    intro Γ t r h
    simp only [infer] at h
    split at h
    · rename_i fd hfd
      split at h
      · rename_i hb
        cases h
        exact HasTy.fn hfd hb
      · cases h
    · cases h
  | read q own a ih =>
    intro Γ t r h
    simp only [infer] at h
    split at h
    · rename_i q' r' ha
      split at h
      · rename_i hs
        obtain ⟨hq, hown⟩ := hs
        cases h
        subst hq
        exact HasTy.read (ih ha) hown
      · cases h
    · cases h
  | print a ih =>
    intro Γ t r h
    simp only [infer] at h
    split at h
    · rename_i q r' ha
      cases h
      exact HasTy.print (ih ha)
    · cases h

end EffectCore.Frames
