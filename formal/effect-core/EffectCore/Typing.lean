/-
  Effect Core.  The typing rules of explicit terms, a checker that
  follows them, and the proof that what the checker accepts the rules derive.
-/
import EffectCore.Syntax
namespace EffectCore

/-- Subtyping, as a check.  `pos = true` reads `t1 ≤ t2`; `false` reads `t2 ≤ t1`
    (a function's parameter is compared the other way round). -/
def Ty.subP (B : List Bound) : Bool → Ty → Ty → Bool
  | _, .unit, .unit => true
  | true, .str q1, .str q2 => ATm.le B q1 q2
  | false, .str q1, .str q2 => ATm.le B q2 q1
  | true, .arr a1 r1 b1, .arr a2 r2 b2 =>
    Ty.subP B false a1 a2 && Row.le B r1 r2 && Ty.subP B true b1 b2
  | false, .arr a1 r1 b1, .arr a2 r2 b2 =>
    Ty.subP B true a1 a2 && Row.le B r2 r1 && Ty.subP B false b1 b2
  | _, .tvar j, .tvar k => j == k
  | _, _, _ => false

def Ty.sub (B : List Bound) (t1 t2 : Ty) : Bool := Ty.subP B true t1 t2

/-- What two rows both allow, as far as their patterns say. -/
def Row.inter (r s : Row) : Row :=
  ⟨ATm.inter r.fr s.fr, r.out && s.out, r.tail.filter (s.tail.contains ·)⟩

/-- A type near two types of one shape: above both for `true` and below both for
    `false`, where the authorities and the rows in them have one that is. -/
def Ty.near : Bool → Ty → Ty → Ty
  | true, .str q1, .str q2 => .str (.join q1 q2)
  | false, .str q1, .str q2 => .str (ATm.inter q1 q2)
  | up, .arr a1 r1 b1, .arr a2 r2 b2 =>
    .arr (Ty.near (!up) a1 a2) (if up then r1.join r2 else Row.inter r1 r2) (Ty.near up b1 b2)
  | _, t, _ => t

/-- A type within both of two parameter types: the narrower, when one is within the
    other; else what both write (`Ty.near`), where that is within the two.  Two
    callbacks of different effects are both given one that does what both may. -/
def Ty.meet (B : List Bound) (a1 a2 : Ty) : Option Ty :=
  if a1 = a2 then some a1
  else if Ty.sub B a1 a2 then some a1
  else if Ty.sub B a2 a1 then some a2
  else if Ty.sub B (Ty.near false a1 a2) a1 && Ty.sub B (Ty.near false a1 a2) a2 then
    some (Ty.near false a1 a2)
  else none

/-- A type both branches of an `if` have.  Of two function types it takes the
    narrower parameter. -/
def Ty.lub (B : List Bound) : Ty → Ty → Option Ty
  | .unit, .unit => some .unit
  | .str q1, .str q2 => some (.str (.join q1 q2))
  | .arr a1 r1 b1, .arr a2 r2 b2 =>
    match Ty.meet B a1 a2, Ty.lub B b1 b2 with
    | some a, some b => some (.arr a (r1.join r2) b)
    | _, _ => none
  | .tvar j, .tvar k => if j = k then some (.tvar j) else none
  | _, _ => none

/-- Whether a term stands for patterns of a range, whatever its variables stand for. -/
def ATm.inRange (B : List Bound) (r : Range) (a : ATm) : Bool :=
  r == .any || (r.holds a.lits && a.vars.all fun k =>
    match B[k]? with
    | some b => b.range.within r
    | .none => false)

/-- Each authority a use writes for a function's variable is within that variable's bound
    and of its range. -/
def boundsOk (B : List Bound) : List ATm → List Bound → Bool
  | [], [] => true
  | a :: as, b :: bs => ATm.le B a (.lit b.auth) && a.inRange B b.range && boundsOk B as bs
  | _, _ => false

inductive HasTy (S : List FunDef) (B : List Bound) : List Ty → Tm → Ty → Row → Prop where
  | var {Γ i t} : Γ[i]? = some t → HasTy S B Γ (.var i) t Row.empty
  | unit {Γ} : HasTy S B Γ .unit .unit Row.empty
  | lit {Γ s} : HasTy S B Γ (.lit s) (.str (.lit [.exact s])) Row.empty
  | cat {Γ a b qa qb ra rb} :
      HasTy S B Γ a (.str qa) ra → HasTy S B Γ b (.str qb) rb →
      HasTy S B Γ (.cat a b) (.str (ATm.cat B qa qb)) (ra.join rb)
  | lam {Γ t b tb rb} :
      HasTy S B (t :: Γ) b tb rb → HasTy S B Γ (.lam t b) (.arr t rb tb) Row.empty
  | app {Γ f a t1 r0 t2 r1 ta r2} :
      HasTy S B Γ f (.arr t1 r0 t2) r1 → HasTy S B Γ a ta r2 → Ty.sub B ta t1 = true →
      HasTy S B Γ (.app f a) t2 ((r1.join r2).join r0)
  | letE {Γ a b ta ra tb rb} :
      HasTy S B Γ a ta ra → HasTy S B (ta :: Γ) b tb rb →
      HasTy S B Γ (.letE a b) tb (ra.join rb)
  | ite {Γ c a b qc rc ta ra tb rb t} :
      HasTy S B Γ c (.str qc) rc → HasTy S B Γ a ta ra → HasTy S B Γ b tb rb →
      Ty.lub B ta tb = some t →
      HasTy S B Γ (.ite c a b) t ((rc.join ra).join rb)
  | fn {Γ f fd as rs ts} :
      S[f]? = some fd → boundsOk B as fd.bounds = true →
      HasTy S B Γ (.fn f as rs ts) ((Ty.arr fd.param fd.row fd.res).subst as rs ts) Row.empty
  | read {Γ a q r} :
      HasTy S B Γ a (.str q) r →
      HasTy S B Γ (.read a) (.str ATm.top) (r.join ⟨q, false, []⟩)
  | print {Γ a q r} :
      HasTy S B Γ a (.str q) r →
      HasTy S B Γ (.print a) .unit (r.join ⟨ATm.bot, true, []⟩)

/-- The checker: the type and the row of an explicit term, or nothing. -/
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
  | Γ, .app f a =>
    match infer S B Γ f with
    | some (.arr t1 r0 t2, r1) =>
      match infer S B Γ a with
      | some (ta, r2) => if Ty.sub B ta t1 = true then some (t2, (r1.join r2).join r0) else none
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
  | _, .fn f as rs ts =>
    match S[f]? with
    | some fd =>
      if boundsOk B as fd.bounds = true then
        some ((Ty.arr fd.param fd.row fd.res).subst as rs ts, Row.empty)
      else none
    | none => none
  | Γ, .read a =>
    match infer S B Γ a with
    | some (.str q, r) => some (.str ATm.top, r.join ⟨q, false, []⟩)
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
  | app f a ihf iha =>
    intro Γ t r h
    simp only [infer] at h
    split at h
    · rename_i t1 r0 t2 r1 hf
      split at h
      · rename_i ta r2 ha
        split at h
        · rename_i hs
          cases h
          exact HasTy.app (ihf hf) (iha ha) hs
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
  | fn f as rs ts =>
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
  | read a ih =>
    intro Γ t r h
    simp only [infer] at h
    split at h
    · rename_i q r' ha
      cases h
      exact HasTy.read (ih ha)
    · cases h
  | print a ih =>
    intro Γ t r h
    simp only [infer] at h
    split at h
    · rename_i q r' ha
      cases h
      exact HasTy.print (ih ha)
    · cases h

end EffectCore
