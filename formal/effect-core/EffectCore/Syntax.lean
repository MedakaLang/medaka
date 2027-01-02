/-
  Effect Core.  Rows, types, explicit terms, top-level functions, and
  the run of a program with the trace of what it asks its runtime for.
-/
import EffectCore.Basic
namespace EffectCore

/-- What a program asks its runtime for. -/
inductive Ev where
  | read (p : Str)
  | print
  deriving DecidableEq, Repr

/-- A row as a type writes it: the `FileRead` authority, whether `Stdout` is in it,
    and its row variables (by index). -/
structure Row where
  fr : ATm
  out : Bool
  tail : List Nat
  deriving DecidableEq, Repr

def Row.empty : Row := ⟨ATm.bot, false, []⟩
def Row.join (r s : Row) : Row := ⟨.join r.fr s.fr, r.out || s.out, r.tail ++ s.tail⟩

/-- A row with nothing left open. -/
structure CRow where
  fr : Auth
  out : Bool
  deriving Repr

def CRow.admits (c : CRow) : Ev → Prop
  | .read p => c.fr.den p
  | .print => c.out = true

def Row.eval (δ : Nat → Auth) (η : Nat → CRow) (r : Row) : CRow :=
  ⟨r.fr.eval δ ++ r.tail.flatMap (fun k => (η k).fr), r.out || r.tail.any (fun k => (η k).out)⟩

def Row.le (B : List Bound) (r s : Row) : Bool :=
  ATm.le B r.fr s.fr && (!r.out || s.out) && r.tail.all (fun k => s.tail.contains k)

inductive Ty where
  | unit
  | str (q : ATm)
  | arr (a : Ty) (r : Row) (b : Ty)
  | tvar (k : Nat)
  /-- The name of a data type with its authority and row arguments.  The core gives
      it no values: a program with data types is elaborated first
      (`EffectCore/Data.lean`), which puts in its place what the data type holds. -/
  | data (d : Nat) (as : List ATm) (rs : List Row)
  /-- A data type applied to a type argument. -/
  | tapp (f a : Ty)
  deriving DecidableEq, Repr

/-- Explicit terms.  Variables are de Bruijn indices; every binder is annotated and
    every use of a top-level function writes what its variables stand for: the
    authorities, the rows and the types. -/
inductive Tm where
  | var (i : Nat)
  | unit
  | lit (s : Str)
  | cat (a b : Tm)
  | lam (t : Ty) (b : Tm)
  | app (f a : Tm)
  | letE (a b : Tm)
  | ite (c a b : Tm)
  | fn (f : Nat) (as : List ATm) (rs : List Row) (ts : List Ty)
  | read (a : Tm)
  | print (a : Tm)
  deriving Repr

/-- A top-level function `f [κ̄ ≤ bounds] [μ̄] [ᾱ] (x : param) : ⟨row⟩ res = body`.
    Its type variables are the ones its signature names. -/
structure FunDef where
  bounds : List Bound
  param : Ty
  row : Row
  res : Ty
  body : Tm
  deriving Repr

-- Substitution of a function's variables at a use.

def ATm.subst (σ : List ATm) : ATm → ATm
  | .lit a => .lit a
  | .var k => σ.getD k ATm.bot
  | .join a b => .join (a.subst σ) (b.subst σ)

def Row.subst (σa : List ATm) (σr : List Row) (r : Row) : Row :=
  ⟨r.tail.foldr (fun k acc => ATm.join (σr.getD k Row.empty).fr acc) (r.fr.subst σa),
   r.out || r.tail.any (fun k => (σr.getD k Row.empty).out),
   r.tail.flatMap (fun k => (σr.getD k Row.empty).tail)⟩

/-- A type variable a use gives no type for stays as it is. -/
def Ty.subst (σa : List ATm) (σr : List Row) (σt : List Ty) : Ty → Ty
  | .unit => .unit
  | .str q => .str (q.subst σa)
  | .arr a r b => .arr (a.subst σa σr σt) (r.subst σa σr) (b.subst σa σr σt)
  | .tvar k => (σt[k]?).getD (.tvar k)
  | .data d as rs => .data d (as.map (·.subst σa)) (rs.map (·.subst σa σr))
  | .tapp f a => .tapp (f.subst σa σr σt) (a.subst σa σr σt)

-- Values and the run.

inductive Val where
  | unit
  | str (s : Str)
  | clo (env : List Val) (b : Tm)
  | fclo (f : Nat)

inductive Res where
  | ok (v : Val)
  | timeout
  | stuck

/-- Run with fuel.  The trace is returned whatever the outcome, so a run that is cut
    short or goes wrong still answers for what it asked before. -/
def eval (P : List FunDef) : Nat → List Val → Tm → Res × List Ev
  | 0, _, _ => (.timeout, [])
  | _ + 1, env, .var i =>
    match env[i]? with
    | some v => (.ok v, [])
    | none => (.stuck, [])
  | _ + 1, _, .unit => (.ok .unit, [])
  | _ + 1, _, .lit s => (.ok (.str s), [])
  | n + 1, env, .cat a b =>
    match eval P n env a with
    | (.ok (.str x), t1) =>
      match eval P n env b with
      | (.ok (.str y), t2) => (.ok (.str (x ++ y)), t1 ++ t2)
      | (.ok _, t2) => (.stuck, t1 ++ t2)
      | (r, t2) => (r, t1 ++ t2)
    | (.ok _, t1) => (.stuck, t1)
    | (r, t1) => (r, t1)
  | _ + 1, env, .lam _ b => (.ok (.clo env b), [])
  | n + 1, env, .app f a =>
    match eval P n env f with
    | (.ok vf, t1) =>
      match eval P n env a with
      | (.ok va, t2) =>
        match vf with
        | .clo env' b =>
          let (r, t3) := eval P n (va :: env') b
          (r, t1 ++ t2 ++ t3)
        | .fclo g =>
          match P[g]? with
          | some fd =>
            let (r, t3) := eval P n [va] fd.body
            (r, t1 ++ t2 ++ t3)
          | none => (.stuck, t1 ++ t2)
        | _ => (.stuck, t1 ++ t2)
      | (r, t2) => (r, t1 ++ t2)
    | (r, t1) => (r, t1)
  | n + 1, env, .letE a b =>
    match eval P n env a with
    | (.ok va, t1) =>
      let (r, t2) := eval P n (va :: env) b
      (r, t1 ++ t2)
    | (r, t1) => (r, t1)
  | n + 1, env, .ite c a b =>
    match eval P n env c with
    | (.ok (.str s), t1) =>
      let (r, t2) := if s = [] then eval P n env a else eval P n env b
      (r, t1 ++ t2)
    | (.ok _, t1) => (.stuck, t1)
    | (r, t1) => (r, t1)
  | _ + 1, _, .fn f _ _ _ => (.ok (.fclo f), [])
  | n + 1, env, .read a =>
    match eval P n env a with
    | (.ok (.str p), t1) => (.ok (.str []), t1 ++ [.read p])
    | (.ok _, t1) => (.stuck, t1)
    | (r, t1) => (r, t1)
  | n + 1, env, .print a =>
    match eval P n env a with
    | (.ok (.str _), t1) => (.ok .unit, t1 ++ [.print])
    | (.ok _, t1) => (.stuck, t1)
    | (r, t1) => (r, t1)

/-- Apply a function value to an argument. -/
def apply (P : List FunDef) (n : Nat) (vf va : Val) : Res × List Ev :=
  match vf with
  | .clo env' b => eval P n (va :: env') b
  | .fclo g =>
    match P[g]? with
    | some fd => eval P n [va] fd.body
    | none => (.stuck, [])
  | _ => (.stuck, [])

end EffectCore
