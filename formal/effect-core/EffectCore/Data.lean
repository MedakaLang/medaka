/-
  Effect Core.  Data types with one constructor of one field.

  `data D κ̄ μ̄ ᾱ = MkD field` gives a name to the type of its field.  A program
  with data types is elaborated before it is checked (`DProg.elab`): each use of
  the name, at its authority, row and type arguments, is replaced by the field at
  those arguments.  Constructing a value and taking one apart are then the
  identity, and ask the runtime for nothing.

  So a data type means what it holds, and it varies in a parameter as its field
  does: a row on an arrow of the field may widen, a row on a callback the field
  takes may narrow, and one in both places may do neither.  The model keeps no
  table of variances that could be wrong; the compiler's rule for an argument of a
  data type is measured against this meaning (`test/formal_agreement.sh`).

  `dprogram_sound` is `program_sound` of the elaborated program, and nothing more
  is proved here.  That the elaboration replaces a name as the surface means it is
  read from its definition.

  Not here: several constructors, several fields, a data type that names itself,
  and a type variable applied to arguments (`f a`).
-/
import EffectCore.Interfaces
namespace EffectCore

/-- A data type `data D κ̄ μ̄ ᾱ = MkD field`: how many authority, row and type
    parameters it has, and the type of its field over them.  The field may name the
    data types declared before this one. -/
structure DataDef where
  auths : Nat
  rows : Nat
  types : Nat
  field : Ty

/-- A type with the field of each data type in place of its name.  `D` holds the
    data types declared so far, their fields already so written; `args` are the
    type arguments met on the way down an application.  None for a name that is not
    declared, or one given other than its parameters. -/
def Ty.erase (D : List DataDef) : Ty → List Ty → Option Ty
  | .data d as rs, args =>
    match D[d]? with
    | some dd =>
      if as.length = dd.auths && rs.length = dd.rows && args.length = dd.types then
        some (dd.field.subst as rs args)
      else none
    | none => none
  | .tapp f a, args =>
    match a.erase D [] with
    | some a' => f.erase D (a' :: args)
    | none => none
  | .arr a r b, [] =>
    match a.erase D [], b.erase D [] with
    | some a', some b' => some (.arr a' r b')
    | _, _ => none
  | .unit, [] => some .unit
  | .str q, [] => some (.str q)
  | .tvar k, [] => some (.tvar k)
  | _, _ => none

/-- The data types with their fields elaborated, each against the ones before it.
    None when a field names a variable that is no parameter of its data type, or a
    data type that is not declared before it. -/
def eraseDefs (ds : List DataDef) : Option (List DataDef) :=
  go [] ds
where
  go (acc : List DataDef) : List DataDef → Option (List DataDef)
    | [] => some acc
    | dd :: rest =>
      match dd.field.erase acc [] with
      | some f =>
        if f.aspan ≤ dd.auths && f.rspan ≤ dd.rows && f.tspan ≤ dd.types then
          go (acc ++ [{ dd with field := f }]) rest
        else none
      | none => none

/-- A term with each type it writes elaborated. -/
def Tm.erase (D : List DataDef) : Tm → Option Tm
  | .var i => some (.var i)
  | .unit => some .unit
  | .lit t => some (.lit t)
  | .cat a b =>
    match a.erase D, b.erase D with
    | some a', some b' => some (.cat a' b')
    | _, _ => none
  | .lam t b =>
    match t.erase D [], b.erase D with
    | some t', some b' => some (.lam t' b')
    | _, _ => none
  | .app f a =>
    match f.erase D, a.erase D with
    | some f', some a' => some (.app f' a')
    | _, _ => none
  | .letE a b =>
    match a.erase D, b.erase D with
    | some a', some b' => some (.letE a' b')
    | _, _ => none
  | .ite c a b =>
    match c.erase D, a.erase D, b.erase D with
    | some c', some a', some b' => some (.ite c' a' b')
    | _, _, _ => none
  | .fn f as rs ts => (ts.mapM fun (t : Ty) => t.erase D []).map (.fn f as rs ·)
  | .read a => (a.erase D).map .read
  | .print a => (a.erase D).map .print

def FunDef.erase (D : List DataDef) (fd : FunDef) : Option FunDef :=
  match fd.param.erase D [], fd.res.erase D [], fd.body.erase D with
  | some param, some res, some body => some { fd with param, res, body }
  | _, _, _ => none

def Iface.erase (D : List DataDef) (I : Iface) : Option Iface :=
  match I.param.erase D [], I.res.erase D [] with
  | some param, some res => some { I with param, res }
  | _, _ => none

def Item.erase (D : List DataDef) : Item → Option Item
  | .fn fd => (fd.erase D).map .fn
  | .impl im =>
    match im.heads.mapM (fun (t : Ty) => t.erase D []), im.body.erase D with
    | some heads, some body => some (.impl { im with heads, body })
    | _, _ => none

/-- A program with data types: the data types, then a program that names them. -/
structure DProg where
  datas : List DataDef
  prog : IProg

/-- The same program with no data type named in it. -/
def DProg.erase (dp : DProg) : Option IProg :=
  match eraseDefs dp.datas with
  | some D =>
    match dp.prog.ifaces.mapM (·.erase D), dp.prog.items.mapM (·.erase D) with
    | some ifaces, some items => some { ifaces, items }
    | _, _ => none
  | none => none

/-- The program of functions a program with data types is. -/
def DProg.elab (dp : DProg) : Option (List FunDef) := dp.erase.bind IProg.elab

def checkDProg (dp : DProg) : Bool :=
  match dp.elab with
  | some P => checkProg P
  | none => false

/-- A checked program with data types asks only for what the row of its entry admits. -/
theorem dprogram_sound {dp : DProg} {P : List FunDef} {main : Tm} {t : Ty} {r : Row}
    (he : dp.elab = some P) (hc : checkDProg dp = true) (hm : infer P [] [] main = some (t, r))
    (δ : Nat → Auth) (η : Nat → CRow) (n : Nat) (ev : Ev)
    (hev : ev ∈ (eval P n [] main).2) : (r.eval δ η).admits ev := by
  have hP : checkProg P = true := by
    simpa [checkDProg, he] using hc
  exact program_sound hP hm δ η n ev hev

/-- The data type a type is, with its authority, row and type arguments. -/
def Ty.dataArgs : Ty → Option (Nat × List ATm × List Row × List Ty)
  | .data d as rs => some (d, as, rs, [])
  | .tapp f a => (Ty.dataArgs f).map fun (d, as, rs, ts) => (d, as, rs, ts ++ [a])
  | _ => none

/-- The type of the field of a data type at arguments, as the declaration writes
    it: a data type the field names is still named. -/
def fieldAt (D : List DataDef) (t : Ty) : Option Ty :=
  match t.dataArgs with
  | some (d, as, rs, ts) => (D[d]?).map fun dd => dd.field.subst as rs ts
  | none => none

-- The constructor and its inverse, as the functions they are.

/-- A data type at its own parameters, `D κ̄ μ̄ ᾱ`. -/
def DataDef.self (d : Nat) (dd : DataDef) : Ty :=
  (List.range dd.types).foldl (fun t k => .tapp t (.tvar k))
    (.data d ((List.range dd.auths).map ATm.var)
      ((List.range dd.rows).map fun k => (⟨ATm.bot, false, [k]⟩ : Row)))

/-- The constructor `MkD : field -> D κ̄ μ̄ ᾱ`.  Elaborated, it is the identity at the
    field's type. -/
def DataDef.con (d : Nat) (dd : DataDef) : FunDef :=
  { bounds := List.replicate dd.auths Auth.top, param := dd.field, row := Row.empty,
    res := dd.self d, body := .var 0 }

/-- Taking a value apart, `unD : D κ̄ μ̄ ᾱ -> field`. -/
def DataDef.des (d : Nat) (dd : DataDef) : FunDef :=
  { bounds := List.replicate dd.auths Auth.top, param := dd.self d, row := Row.empty,
    res := dd.field, body := .var 0 }

end EffectCore
