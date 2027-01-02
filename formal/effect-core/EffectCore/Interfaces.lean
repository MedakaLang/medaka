/-
  Effect Core.  Interfaces, by dictionary passing.

  An interface has one method: a function type over the interface's type
  parameters, with variables of its own.  An impl gives the method a body at head
  types.  What an impl defines is a top-level function, `Impl.fundef`.  Its
  signature is the method's type with the heads in place of the parameters; its
  variables are the ones the heads name and then the method's own, so the body is
  checked with every one of them rigid.  A program with interfaces is the program
  of those functions (`IProg.elab`), and a use of a method is a use of the
  function of the impl it names (`Tm.fn`), at an instance of that signature.

  So the checker takes no part in choosing an impl and trusts no choice: a use is
  typed at the signature of the impl that runs, whatever goal it was chosen for.
  A function with a context (`K a => ...`) takes the method as a parameter, at one
  instance of the method's own variables.

  `iprogram_sound` is `program_sound` of the elaborated program, and nothing more
  is proved here.  That `Impl.fundef` numbers the variables as the surface means
  them is read from its definition and measured against the compiler.

  Not here: an interface with several methods, a default body, a method that is
  not a function or has a context of its own, an interface or an impl that
  requires another, an interface over a type constructor (`f a`), and a context
  whose method one body uses at two instances.  Nor is the choice of an impl: a
  term names the impl it uses, so how a goal is matched against heads, which of
  two overlapping impls wins and whether a context or an impl answers are the
  compiler's, and the model says only what follows once the choice is made.
-/
import EffectCore.Soundness
namespace EffectCore

/-- One more than the largest type variable a type names. -/
def Ty.tspan : Ty → Nat
  | .tvar k => k + 1
  | .arr a _ b => max a.tspan b.tspan
  | .tapp f a => max f.tspan a.tspan
  | _ => 0

/-- One more than the largest row variable a row names. -/
def Row.rspan (r : Row) : Nat := r.tail.foldl (fun n k => max n (k + 1)) 0

/-- One more than the largest row variable a type names. -/
def Ty.rspan : Ty → Nat
  | .arr a r b => max (max a.rspan r.rspan) b.rspan
  | .data _ _ rs => rs.foldl (fun n r => max n r.rspan) 0
  | .tapp f a => max f.rspan a.rspan
  | _ => 0

/-- One more than the largest authority variable an authority term names. -/
def ATm.span (q : ATm) : Nat := q.vars.foldl (fun n k => max n (k + 1)) 0

/-- One more than the largest authority variable a type names. -/
def Ty.aspan : Ty → Nat
  | .str q => q.span
  | .arr a r b => max (max a.aspan r.fr.span) b.aspan
  | .data _ as rs => max (as.foldl (fun n q => max n q.span) 0) (rs.foldl (fun n r => max n r.fr.span) 0)
  | .tapp f a => max f.aspan a.aspan
  | _ => 0

/-- An interface `interface K a₀ … where m : [κ̄ ≤ bounds] param -> <row> res`.
    The type variables below `arity` are the interface's parameters.  The other
    type variables of the method's type, its row variables and its authority
    variables are the method's own. -/
structure Iface where
  arity : Nat
  bounds : List Bound
  param : Ty
  row : Row
  res : Ty

def Iface.ty (I : Iface) : Ty := .arr I.param I.row I.res

/-- An impl `impl K heads where m = body`.  `bounds` has a bound for each authority
    variable the heads name. -/
structure Impl where
  iface : Nat
  bounds : List Bound
  heads : List Ty
  body : Tm

/-- The function an impl defines: the method's type with the heads for the
    interface's parameters.  The variables of the heads keep their numbers and
    the method's own follow them, so neither is taken for the other. -/
def Impl.fundef (I : Iface) (im : Impl) : FunDef :=
  let hr := im.heads.foldl (fun n h => max n h.rspan) 0
  let ht := im.heads.foldl (fun n h => max n h.tspan) 0
  let σa := (List.range I.bounds.length).map fun k => ATm.var (im.bounds.length + k)
  let σr := (List.range I.ty.rspan).map fun k => (⟨ATm.bot, false, [hr + k]⟩ : Row)
  let σt := im.heads ++ (List.range (I.ty.tspan - I.arity)).map fun k => Ty.tvar (ht + k)
  { bounds := im.bounds ++ I.bounds,
    param := I.param.subst σa σr σt, row := I.row.subst σa σr, res := I.res.subst σa σr σt,
    body := im.body }

inductive Item where
  | fn (fd : FunDef)
  | impl (im : Impl)

/-- A program with interfaces.  An item is named by its place in `items`, as a
    function is in a program without them. -/
structure IProg where
  ifaces : List Iface
  items : List Item

/-- The function an item is.  None for an impl of no interface, one whose heads are
    not as many as its interface's parameters, and one where an authority variable
    has no bound: `Impl.fundef` keeps the heads' variables and the method's own apart
    by the number of bounds, so a variable past them would be taken for another. -/
def IProg.item (ip : IProg) : Item → Option FunDef
  | .fn fd => some fd
  | .impl im =>
    match ip.ifaces[im.iface]? with
    | some I =>
      if im.heads.length = I.arity && im.heads.all (fun h => h.aspan ≤ im.bounds.length) &&
          I.ty.aspan ≤ I.bounds.length then some (im.fundef I) else none
    | none => none

/-- The program of functions a program with interfaces is. -/
def IProg.elab (ip : IProg) : Option (List FunDef) := ip.items.mapM ip.item

def checkIProg (ip : IProg) : Bool :=
  match ip.elab with
  | some P => checkProg P
  | none => false

/-- A checked program with interfaces asks only for what the row of its entry admits. -/
theorem iprogram_sound {ip : IProg} {P : List FunDef} {main : Tm} {t : Ty} {r : Row}
    (he : ip.elab = some P) (hc : checkIProg ip = true) (hm : infer P [] [] main = some (t, r))
    (δ : Nat → Auth) (η : Nat → CRow) (n : Nat) (ev : Ev)
    (hev : ev ∈ (eval P n [] main).2) : (r.eval δ η).admits ev := by
  have hP : checkProg P = true := by
    simpa [checkIProg, he] using hc
  exact program_sound hP hm δ η n ev hev

end EffectCore
